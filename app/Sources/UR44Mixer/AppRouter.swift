import AppKit
import AudioToolbox
import CoreAudio
import Observation

/// Per-app routing: captures an app's sound via Core Audio process tap, mutes its normal output, and plays into a UR44 pair.
@MainActor @Observable final class AppRouter {
    enum Destination: Int, CaseIterable, Codable {
        case system = 0, mix1, mix2, fx
        var title: String {
            switch self {
            case .system: String(localized: "Normal")
            case .mix1: String(localized: "Mix 1")
            case .mix2: String(localized: "Mix 2")
            case .fx: String(localized: "Reverb")
            }
        }
        var channel: Int { switch self { case .system, .mix1: 0; case .mix2: 2; case .fx: 4 } }
    }

    struct AudioApp: Identifiable, Equatable { let id, name: String; let icon: NSImage?; var processObjects: [AudioObjectID]; var playing: Bool }
    struct Route: Codable, Equatable { var destination: Destination; var gainDB: Double }

    private(set) var apps: [AudioApp] = []
    private(set) var routes: [String: Route]
    private(set) var errors: [String: String] = [:]
    private(set) var levels: [String: Float] = [:]
    private(set) var paused = true

    @ObservationIgnored private var sessions: [String: any RoutedSession] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var windowVisible = true
    @ObservationIgnored private var appsPanelVisible = false
    @ObservationIgnored private var streamPanelVisible = false
    @ObservationIgnored private var panelTimer: Timer?
    @ObservationIgnored private var refreshTick = 0
    @ObservationIgnored private var processDebounce: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var processListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private let box: DefaultsBox<[String: Route]>
    private static var iconCache: [String: NSImage] = [:]

    var listApps: () -> [AudioApp] = AppRouter.audioApps
    var openSession: (AudioApp, Route) throws -> any RoutedSession = { app, r in
        try Session(processObjects: app.processObjects, name: app.name, firstChannel: r.destination.channel, gain: Float(pow(10, r.gainDB / 20)))
    }

    init(defaults: UserDefaults = .standard) { box = DefaultsBox(key: "appRoutes", default: [:], defaults: defaults); routes = box.value }

    deinit {
        if let block = processListener {
            var addr = CA.address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
        }
    }

    func start() {
        guard !started else { return }; started = true; refresh()
        var addr = CA.address(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in MainActor.assumeIsolated { self?.scheduleProcessRefresh() } }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block) == noErr { processListener = block }
        syncPanelTimer()
    }

    private func scheduleProcessRefresh() {
        guard appsPanelVisible || streamPanelVisible || !routes.isEmpty || !sessions.isEmpty else { return }
        processDebounce?.cancel()
        processDebounce = Task { [weak self] in try? await Task.sleep(for: .milliseconds(200)); if !Task.isCancelled { self?.refresh() } }
    }

    func setWindowVisible(_ v: Bool) { guard v != windowVisible else { return }; windowVisible = v; syncPanelTimer() }
    func setAppsPanelVisible(_ v: Bool) { guard v != appsPanelVisible else { return }; appsPanelVisible = v; if v && started { refresh() }; syncPanelTimer() }
    func setStreamPanelVisible(_ v: Bool) { guard v != streamPanelVisible else { return }; streamPanelVisible = v; if v && started { refresh() }; syncPanelTimer() }

    private func syncPanelTimer() {
        let showApps = windowVisible && appsPanelVisible, needMeters = showApps && !sessions.isEmpty
        sessions.values.forEach { $0.setMeterEnabled(needMeters) }
        guard showApps else { panelTimer?.invalidate(); panelTimer = nil; if !levels.isEmpty { levels = [:] }; return }
        guard started else { return }
        let interval: TimeInterval = needMeters ? 0.15 : 1.0
        if let t = panelTimer, abs(t.timeInterval - interval) < 0.01 { return }
        panelTimer?.invalidate(); refreshTick = 0
        panelTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if needMeters { for (id, s) in self.sessions { self.levels[id] = s.takePeak() }; self.refreshTick += 1; if self.refreshTick >= 7 { self.refreshTick = 0; self.refresh() } }
                else { self.refresh() }
            }
        }
    }

    func stopAll() { sessions.values.forEach { $0.stop() }; sessions = [:]; levels = [:]; syncPanelTimer() }
    func flush() { box.flush() }
    func suspend() { paused = true; stopAll() }
    func resume() { guard paused else { return }; paused = false; if started { refresh() } }
    func route(for app: String) -> Route { routes[app] ?? Route(destination: .system, gainDB: 0) }
    func setDestination(_ app: String, _ d: Destination) { var r = route(for: app); r.destination = d; routes[app] = d == .system && r.gainDB == 0 ? nil : r; box.set(routes); apply(app) }
    func setGain(_ app: String, dB: Double) { var r = route(for: app); r.gainDB = dB; routes[app] = r; box.set(routes); sessions[app]?.gain.value = Float(pow(10, dB / 20)) }

    func refresh() {
        let list = listApps(), grouped = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if list != apps { apps = list }
        var changed = false
        for (id, s) in sessions where grouped[id] == nil { s.stop(); sessions[id] = nil; levels[id] = nil; changed = true }
        for app in list {
            if let s = sessions[app.id] {
                if Set(s.processObjects) != Set(app.processObjects) { apply(app.id); changed = true }
                else if windowVisible && appsPanelVisible { levels[app.id] = s.takePeak() }
            } else if let r = routes[app.id], r.destination != .system { apply(app.id); changed = true }
        }
        if changed { syncPanelTimer() }
    }

    static func audioApps() -> [AudioApp] {
        var grouped: [String: AudioApp] = [:]
        let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
        let byPID = Dictionary(uniqueKeysWithValues: regular.map { ($0.processIdentifier, $0) })
        let byPrefix: [(String, NSRunningApplication)] = regular.compactMap { a in a.bundleIdentifier.map { ($0, a) } }
        let own = ProcessInfo.processInfo.processIdentifier
        for obj in CA.objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard let pid: pid_t = CA.get(obj, kAudioProcessPropertyPID), pid != own else { continue }
            let bundle = CA.string(obj, kAudioProcessPropertyBundleID) ?? "", isOut: UInt32 = CA.get(obj, kAudioProcessPropertyIsRunningOutput) ?? 0
            let owner = byPID[pid] ?? (bundle.isEmpty ? nil : byPrefix.first { bundle.hasPrefix($0.0) }?.1)
            guard let owner, let id = owner.bundleIdentifier else { continue }
            if grouped[id] == nil {
                let icon = iconCache[id] ?? { let img = owner.icon; if let img { iconCache[id] = img }; return img }()
                grouped[id] = AudioApp(id: id, name: owner.localizedName ?? id, icon: icon, processObjects: [], playing: false)
            }
            grouped[id]?.processObjects.append(obj); if isOut != 0 { grouped[id]?.playing = true }
        }
        if iconCache.count > grouped.count + 32 { iconCache = iconCache.filter { grouped[$0.key] != nil } }
        return grouped.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func apply(_ id: String) {
        sessions[id]?.stop(); sessions[id] = nil; levels[id] = nil; errors[id] = nil
        let r = route(for: id)
        guard !paused, r.destination != .system, let app = apps.first(where: { $0.id == id }) else { syncPanelTimer(); return }
        do { let s = try openSession(app, r); s.setMeterEnabled(windowVisible && appsPanelVisible); sessions[id] = s } catch { errors[id] = "\(error)" }
        syncPanelTimer()
    }

    typealias Shared = AtomicFloat
    struct RouteError: Error, CustomStringConvertible { let description: String }

    final class Session: RoutedSession {
        let processObjects: [AudioObjectID], gain: AtomicFloat
        private let engine: CoreAudioTapEngine

        init(processObjects: [AudioObjectID], name: String, firstChannel: Int, gain g: Float) throws {
            self.processObjects = processObjects; let gainRef = AtomicFloat(g); self.gain = gainRef
            guard let ur44 = CA.ur44Device(), let ur44UID = CA.string(ur44, kAudioDevicePropertyDeviceUID) else { throw RouteError(description: String(localized: "UR44 audio device not found")) }
            engine = try CoreAudioTapEngine(
                name: "EasyMacDSP route: \(name)", uidPrefix: "local.ur44mixer.route.", mainSubDeviceUID: ur44UID, subDevices: [(ur44UID, false)],
                tapSpecs: [.init(processes: processObjects, name: "EasyMacDSP: \(name)", muted: true) { st in
                    String(localized: "Could not capture this app's audio (\(st)). Check System Settings > Privacy & Security > Screen & System Audio Recording.")
                }],
                aggregateError: { st in String(localized: "Could not create the routing device (\(st))") },
                startError: { st in String(localized: "Could not start routing (\(st))") }) { input, output, _, _, peak, meterOn in
                    guard let tapBuf = input.last, let src = tapBuf.mData?.assumingMemoryBound(to: Float32.self), tapBuf.mNumberChannels >= 1 else { return }
                    let inCh = Int(tapBuf.mNumberChannels), frames = Int(tapBuf.mDataByteSize) / (MemoryLayout<Float32>.size * inCh), gv = gainRef.value
                    var pk: Float = 0, chanBase = 0
                    for b in output {
                        let n = Int(b.mNumberChannels); guard let dst = b.mData?.assumingMemoryBound(to: Float32.self), n > 0 else { chanBase += n; continue }
                        let outFrames = min(frames, Int(b.mDataByteSize) / (MemoryLayout<Float32>.size * n))
                        for side in 0..<2 {
                            let target = firstChannel + side - chanBase; guard target >= 0, target < n else { continue }
                            let srcCh = min(side, inCh - 1)
                            for f in 0..<outFrames { let v = src[f * inCh + srcCh] * gv; dst[f * n + target] = v; if meterOn { pk = max(pk, abs(v)) } }
                        }
                        chanBase += n
                    }
                    if meterOn && pk > 0 { peak.updateMax(pk) }
                }
        }
        func setMeterEnabled(_ on: Bool) { engine.setMeterEnabled(on) }
        func takePeak() -> Float { engine.takePeak() }
        func stop() { engine.stop() }
    }
}

protocol RoutedSession: AnyObject { var processObjects: [AudioObjectID] { get }; var gain: AppRouter.Shared { get }; func takePeak() -> Float; func stop(); func setMeterEnabled(_ enabled: Bool) }
extension RoutedSession { func setMeterEnabled(_ enabled: Bool) {} }
