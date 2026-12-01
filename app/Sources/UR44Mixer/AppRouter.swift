import AppKit
import AudioToolbox
import CoreAudio
import Observation

/// Per-app routing: captures an app's sound with a Core Audio process tap, silences its normal
/// output, and plays it into the UR44 output pair of your choice (Mix 1, Mix 2 or the reverb bus)
/// at its own volume. Nothing is installed; the taps disappear when this app quits.
@MainActor
@Observable
final class AppRouter {
    enum Destination: Int, CaseIterable, Codable {
        case system = 0, mix1, mix2, fx
        var title: String { [String(localized: "Normal"), String(localized: "Mix 1"), String(localized: "Mix 2"), String(localized: "Reverb")][rawValue] }
        /// First UR44 output channel (zero-based) of the pair.
        var channel: Int { [0, 0, 2, 4][rawValue] }
    }

    struct AudioApp: Identifiable, Equatable {
        let id: String                 // bundle identifier of the owning app
        let name: String
        let icon: NSImage?
        var processObjects: [AudioObjectID]
        var playing: Bool
    }

    struct Route: Codable, Equatable { var destination: Destination; var gainDB: Double }

    private(set) var apps: [AudioApp] = []
    private(set) var routes: [String: Route] = [:]
    /// Last error per app, shown in the panel.
    private(set) var errors: [String: String] = [:]
    /// Peak level per routed app (0...1), for the small activity meters.
    private(set) var levels: [String: Float] = [:]

    private var sessions: [String: any RoutedSession] = [:]
    private var timer: Timer?
    private let defaults: UserDefaults
    /// The apps that use Core Audio now, and how a route is opened; tests replace both.
    var listApps: () -> [AudioApp] = AppRouter.audioApps
    var openSession: (AudioApp, Route) throws -> any RoutedSession = { app, r in
        try Session(processObjects: app.processObjects, name: app.name, firstChannel: r.destination.channel, gain: Float(pow(10, r.gainDB / 20)))
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "appRoutes"), let r = try? JSONDecoder().decode([String: Route].self, from: data) { routes = r }
    }

    /// Start watching which apps make sound. Routes saved earlier are applied when their app shows up.
    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    func stopAll() {
        for (_, s) in sessions { s.stop() }
        sessions = [:]; levels = [:]
    }

    /// No ready UR44 session (at launch, or it went away): stop every route and create none (the refresh timer
    /// keeps only the app list current) until `resume()` once a session is ready. A route mutes its app, so it
    /// must never run while the mixer could not connect.
    private(set) var paused = true
    func suspend() { paused = true; stopAll() }
    func resume() {
        guard paused else { return }
        paused = false
        if timer != nil { refresh() }
    }

    func route(for app: String) -> Route { routes[app] ?? Route(destination: .system, gainDB: 0) }

    func setDestination(_ app: String, _ d: Destination) {
        var r = route(for: app); r.destination = d
        routes[app] = d == .system && r.gainDB == 0 ? nil : r
        persist(); apply(app)
    }

    func setGain(_ app: String, dB: Double) {
        var r = route(for: app); r.gainDB = dB
        routes[app] = r; persist()
        sessions[app]?.gain.value = Float(pow(10, dB / 20))
    }

    private func persist() { if let d = try? JSONEncoder().encode(routes) { defaults.set(d, forKey: "appRoutes") } }

    // MARK: Process list

    func refresh() {
        let list = listApps()
        let grouped = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if list != apps { apps = list }
        // (Re)apply routes whose process set changed; drop sessions whose app is gone.
        for (id, s) in sessions where grouped[id] == nil { s.stop(); sessions[id] = nil; levels[id] = nil }
        for app in list {
            if let s = sessions[app.id] {
                if Set(s.processObjects) != Set(app.processObjects) { apply(app.id) } else { levels[app.id] = s.takePeak() }
            } else if let r = routes[app.id], r.destination != .system { apply(app.id) }
        }
    }

    static func audioApps() -> [AudioApp] {
        var grouped: [String: AudioApp] = [:]
        let running = NSWorkspace.shared.runningApplications
        let own = ProcessInfo.processInfo.processIdentifier
        for obj in CA.objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard let pid: pid_t = CA.get(obj, kAudioProcessPropertyPID), pid != own else { continue }
            let bundle: String = CA.string(obj, kAudioProcessPropertyBundleID) ?? ""
            let isOut: UInt32 = CA.get(obj, kAudioProcessPropertyIsRunningOutput) ?? 0
            // Browsers and chat apps play through helper processes: attribute them to the visible app.
            let owner = running.first { $0.processIdentifier == pid && $0.activationPolicy == .regular }
                ?? running.first { a in a.activationPolicy == .regular && a.bundleIdentifier.map { !bundle.isEmpty && bundle.hasPrefix($0) } == true }
            guard let owner, let id = owner.bundleIdentifier else { continue }
            var e = grouped[id] ?? AudioApp(id: id, name: owner.localizedName ?? id, icon: owner.icon, processObjects: [], playing: false)
            e.processObjects.append(obj); e.playing = e.playing || isOut != 0
            grouped[id] = e
        }
        return grouped.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func apply(_ id: String) {
        sessions[id]?.stop(); sessions[id] = nil; levels[id] = nil; errors[id] = nil
        let r = route(for: id)
        guard !paused, r.destination != .system, let app = apps.first(where: { $0.id == id }) else { return }
        do {
            sessions[id] = try openSession(app, r)
        } catch {
            errors[id] = "\(error)"
        }
    }

    // MARK: One routed app

    /// Shared between the main thread and the audio thread; single aligned words, so plain loads/stores are fine here.
    final class Shared: @unchecked Sendable { var value: Float; init(_ v: Float) { value = v } }

    struct RouteError: Error, CustomStringConvertible { let description: String }

    final class Session: RoutedSession {
        let processObjects: [AudioObjectID]
        let gain: Shared
        private let peak = Shared(0)
        private var tap = AudioObjectID(kAudioObjectUnknown)
        private var aggregate = AudioObjectID(kAudioObjectUnknown)
        private var ioProc: AudioDeviceIOProcID?

        init(processObjects: [AudioObjectID], name: String, firstChannel: Int, gain g: Float) throws {
            self.processObjects = processObjects
            gain = Shared(g)
            guard let ur44 = CA.ur44Device(),
                  let ur44UID = CA.string(ur44, kAudioDevicePropertyDeviceUID) else { throw RouteError(description: String(localized: "UR44 audio device not found")) }

            let desc = CATapDescription(stereoMixdownOfProcesses: processObjects)
            desc.name = "EasyMacDSP: \(name)"
            desc.isPrivate = true
            desc.muteBehavior = .mutedWhenTapped          // the app is only heard through our route
            var status = AudioHardwareCreateProcessTap(desc, &tap)
            guard status == noErr else { throw RouteError(description: String(localized: "Could not capture this app's audio (\(status)). Check System Settings > Privacy & Security > Screen & System Audio Recording.")) }

            let dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "EasyMacDSP route: \(name)",
                kAudioAggregateDeviceUIDKey: "local.ur44mixer.route." + UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: ur44UID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: ur44UID]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
            ]
            status = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregate)
            guard status == noErr else { stop(); throw RouteError(description: String(localized: "Could not create the routing device (\(status))")) }

            let gain = self.gain, peak = self.peak
            status = AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregate, nil) { _, inData, _, outData, _ in
                let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                let output = UnsafeMutableAudioBufferListPointer(outData)
                for b in output { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
                // Locate the tap's left/right samples: the tap is the last input stream (after the UR44's own inputs).
                guard let tapBuf = input.last, let src = tapBuf.mData?.assumingMemoryBound(to: Float32.self) else { return }
                let inCh = Int(tapBuf.mNumberChannels)
                guard inCh >= 1 else { return }
                let frames = Int(tapBuf.mDataByteSize) / (MemoryLayout<Float32>.size * inCh)
                let g = gain.value
                var pk: Float = 0
                // Write into output channel `firstChannel` and the next one, whatever the buffer layout is.
                var chanBase = 0
                for b in output {
                    let n = Int(b.mNumberChannels)
                    guard let dst = b.mData?.assumingMemoryBound(to: Float32.self), n > 0 else { chanBase += n; continue }
                    let outFrames = min(frames, Int(b.mDataByteSize) / (MemoryLayout<Float32>.size * n))
                    for side in 0..<2 {
                        let target = firstChannel + side - chanBase
                        guard target >= 0, target < n else { continue }
                        let srcCh = min(side, inCh - 1)
                        for f in 0..<outFrames {
                            let v = src[f * inCh + srcCh] * g
                            dst[f * n + target] = v
                            let a = abs(v); if a > pk { pk = a }
                        }
                    }
                    chanBase += n
                }
                if pk > peak.value { peak.value = pk }
            }
            guard status == noErr, let ioProc else { stop(); throw RouteError(description: String(localized: "Could not start routing (\(status))")) }
            status = AudioDeviceStart(aggregate, ioProc)
            guard status == noErr else { stop(); throw RouteError(description: String(localized: "Could not start routing (\(status))")) }
        }

        func takePeak() -> Float { let p = peak.value; peak.value = 0; return p }

        func stop() {
            if aggregate != kAudioObjectUnknown {
                if let ioProc { AudioDeviceStop(aggregate, ioProc); AudioDeviceDestroyIOProcID(aggregate, ioProc) }
                AudioHardwareDestroyAggregateDevice(aggregate); aggregate = AudioObjectID(kAudioObjectUnknown)
            }
            ioProc = nil
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap); tap = AudioObjectID(kAudioObjectUnknown) }
        }

        deinit { stop() }
    }
}

/// Minimal Core Audio property helpers.
enum CA {
    static func address(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> T? {
        var a = address(sel); var size = UInt32(MemoryLayout<T>.size)
        let p = UnsafeMutablePointer<T>.allocate(capacity: 1); defer { p.deallocate() }
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, p) == noErr else { return nil }
        return p.pointee
    }
    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = address(sel); var size = UInt32(MemoryLayout<CFString?>.size); var s: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &s) == noErr, let s else { return nil }
        return s.takeRetainedValue() as String
    }
    static func objectList(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = address(sel); var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
    static func devices() -> [AudioObjectID] { objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) }
    /// The UR44's own audio device ("Steinberg UR44"), never a UR44C or the "UR44 Stream Mix" / "UR44 Chat Mix"
    /// virtual devices, so routes never land on another interface after the UR44 is unplugged.
    static func ur44Device() -> AudioObjectID? { devices().first { isUR44Audio(string($0, kAudioObjectPropertyName) ?? "") } }
    static func isUR44Audio(_ name: String) -> Bool {
        name.range(of: #"\bUR44\b(?! (Stream|Chat) Mix)"#, options: .regularExpression) != nil
    }
}

/// One running route, as AppRouter uses it.
protocol RoutedSession: AnyObject {
    var processObjects: [AudioObjectID] { get }
    var gain: AppRouter.Shared { get }
    func takePeak() -> Float
    func stop()
}
