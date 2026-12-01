import EasyKit
import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio
import Observation
import SwiftUI

/// Stream mix: a second, independent mix (UR44 inputs plus chosen apps) played into a virtual audio
/// device such as BlackHole, so OBS, Discord or Zoom can record it as their "microphone" while you keep
/// listening to your own monitor mix. Nothing here changes what you hear.
@MainActor
@Observable
final class StreamMix {
    struct Config: Codable, Equatable {
        var outputUID = ""
        var inputPairs: [Bool] = [true, false, false]          // UR44 inputs 1/2, 3/4, 5/6
        var inputGainDB: [Double] = [0, 0, 0]
        var apps: [String: Double] = [:]                        // bundle id -> gain dB
        var userChoseOutput: Bool? = nil                        // nil/false: follow the app's own virtual device when installed
    }

    struct OutputDevice: Identifiable, Equatable { let id: String; let name: String }

    private(set) var config = Config()
    var running = false
    private(set) var error: String?
    private(set) var level: Float = 0
    private(set) var outputs: [OutputDevice] = []
    weak var router: AppRouter?

    private var engine: Engine?
    private var timer: Timer?
    let title: String
    private let key: String
    private let preferredUID: String

    /// `preferredUID`: the app's own virtual device for this mix, used when it is installed and nothing else was chosen.
    private let defaults: UserDefaults

    init(title: String, key: String, preferredUID: String, defaults: UserDefaults = .standard) {
        self.title = title; self.key = key; self.preferredUID = preferredUID; self.defaults = defaults
        if let d = defaults.data(forKey: key), let c = try? JSONDecoder().decode(Config.self, from: d) { config = c }
        refreshOutputs()
    }

    /// Virtual output devices (loopback drivers) a stream mix can be sent to.
    /// Fresh choices for the menu; the chosen output stays (a start or a rescan never reroutes audio by itself).
    /// With no output saved yet there is nothing to keep: take the app's own device, else the first one listed.
    func listOutputsAgain() {
        outputs = listOutputs()
        guard config.outputUID.isEmpty, !running, recovering == nil,
              let pick = outputs.first(where: { $0.id == preferredUID }) ?? outputs.first else { return }
        config.outputUID = pick.id
    }

    func refreshOutputs() {
        outputs = listOutputs()
        guard recovering == nil else { return }         // recovery waits for the chosen output: keep it
        guard !running else { return }                  // a running mix moves only by a choice in the menu (it reopens)
        guard !resumeWhenBack, !starting else { return } // so does one waiting for the UR44 to come back or open
        let available = outputs.contains { $0.id == config.outputUID }
        if let own = outputs.first(where: { $0.id == preferredUID }), config.userChoseOutput != true || !available { config.outputUID = own.id }
        else if !available, let first = outputs.first { config.outputUID = first.id }
    }

    /// Lists the virtual output devices (a seam for tests).
    var listOutputs: () -> [OutputDevice] = {
        CA.devices().compactMap { dev in
            guard let transport: UInt32 = CA.get(dev, kAudioDevicePropertyTransportType), transport == kAudioDeviceTransportTypeVirtual,
                  let uid = CA.string(dev, kAudioDevicePropertyDeviceUID), let name = CA.string(dev, kAudioObjectPropertyName),
                  CA.channels(dev, input: false) >= 2 else { return nil }
            return OutputDevice(id: uid, name: name)
        }
    }

    /// Setup installed, updated or removed the virtual devices, which restarts the audio system and ends a running
    /// mix's stream. A running mix opens again on the same output once Core Audio lists it (other apps record from
    /// it, so it never moves to another device here); when it is still missing after `wait`, it stops and says so.
    func audioSystemRestarted(wait: Duration = .seconds(10)) async {
        let was = config.outputUID
        guard running else { refreshOutputs(); return }
        recovery += 1
        let mine = recovery
        recovering = mine
        let clock = ContinuousClock(), end = clock.now + wait
        // The UR44 can come back after the virtual output: opening before it is listed fails.
        while !listOutputs().contains(where: { $0.id == was }) || !ur44Listed(), clock.now < end { try? await Task.sleep(for: .milliseconds(250)) }
        // Stopped, started, or moved to another output meanwhile: what the user did stands.
        guard recovery == mine else { return }
        recovering = nil
        refreshOutputs()
        guard running else { return }
        if outputs.contains(where: { $0.id == was }) { config.outputUID = was; open(self); return }
        stop()
        refreshOutputs()                                // stopped: the next start goes to a device that is listed
        error = String(localized: "The virtual output device is not available. Install or enable a loopback driver such as BlackHole.")
    }

    /// The pending recovery; start, stop and an output chosen in the menu end it. refreshOutputs and other
    /// settings (gains, apps) do not: they are saved and used when recovery reopens the stream.
    private var recovery = 0
    private var recovering: Int?

    private func endRecovery() { recovery += 1; recovering = nil }

    func update(_ change: (inout Config) -> Void) {
        let output = config.outputUID
        change(&config)
        if let d = try? JSONEncoder().encode(config) { defaults.set(d, forKey: key) }
        if recovering != nil, config.outputUID == output { return }
        endRecovery()
        if running { open(self) }
    }

    /// Asked to start but not open yet: waiting for microphone access, for Core Audio or for the UR44 to be back.
    var pending: Bool { !running && (starting || resumeWhenBack) }

    /// The button: a running or pending mix stops (a press while waiting cancels the start instead of starting again).
    func toggle() { running || pending ? stop() : start() }

    /// Asked to start and waiting for microphone access; stop() cancels it.
    private(set) var starting = false
    /// Asks for microphone access (a seam for tests, which must not trigger the system prompt).
    var requestAccess: (@escaping @Sendable (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) }

    private var startRequest = 0

    /// Stopped because the UR44 went away: starts again when it is back, unless stopped meanwhile.
    var resumeWhenBack = false
    /// No ready session (not yet connected, UR44 gone or the session failed): a start only queues the restart for
    /// `StreamMixes.resume`, which runs when a session is ready.
    var paused = true

    func start() {
        endRecovery()
        listOutputsAgain()
        error = nil
        guard !paused else { resumeWhenBack = true; return }
        starting = true
        startRequest += 1
        let request = startRequest
        requestAccess { granted in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                // Stopped (or suspended) while the prompt was open, or a newer start owns the answer.
                guard self.starting, request == self.startRequest else { return }
                guard granted else { self.starting = false; self.error = String(localized: "Microphone access was not allowed (System Settings > Privacy & Security > Microphone)."); return }
                self.openWhenListed(request, tries: 0)
            } }
        }
    }

    /// Whether Core Audio lists the UR44, and opening the stream (seams for tests).
    var ur44Listed: () -> Bool = { CA.ur44Device() != nil }
    var open: (StreamMix) -> Void = { $0.restart() }

    /// After a replug the MIDI session can be ready before Core Audio lists the UR44's audio device: wait for it (up
    /// to 20 s, still `starting`, so stop and suspend cancel the wait), then open.
    private func openWhenListed(_ request: Int, tries: Int) {
        guard starting, request == startRequest else { return }
        if ur44Listed() || tries >= 40 { starting = false; listOutputsAgain(); open(self); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { self?.openWhenListed(request, tries: tries + 1) }
        }
    }

    func stop() {
        endRecovery()
        resumeWhenBack = false
        halt()
    }

    /// The UR44 went away: stop, and start again when it is back (a mix waiting for microphone access counts too).
    func suspend() {
        paused = true
        if running || starting { resumeWhenBack = true }
        halt()
    }

    private func halt() {
        starting = false
        engine?.stop(); engine = nil; running = false; level = 0
        timer?.invalidate(); timer = nil
    }

    private func restart() {
        engine?.stop(); engine = nil
        do {
            var appSources: [([AudioObjectID], String, Float)] = []
            for (bundle, db) in config.apps { if let a = router?.apps.first(where: { $0.id == bundle }) { appSources.append((a.processObjects, a.name, Float(pow(10, db / 20)))) } }
            let inputs = (0..<3).filter { config.inputPairs[$0] }.map { ($0 * 2, Float(pow(10, config.inputGainDB[$0] / 20))) }
            engine = try Engine(outputUID: config.outputUID, inputs: inputs, apps: appSources)
            running = true
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.level = self?.engine?.takePeak() ?? 0 } }
            }
        } catch {
            self.error = "\(error)"; running = false
        }
    }

    /// One aggregate device: [virtual output, UR44] plus one unmuted tap per chosen app.
    final class Engine {
        private var taps: [AudioObjectID] = []
        private var aggregate = AudioObjectID(kAudioObjectUnknown)
        private var ioProc: AudioDeviceIOProcID?
        private let peak = AppRouter.Shared(0)

        init(outputUID: String, inputs: [(firstChannel: Int, gain: Float)], apps: [([AudioObjectID], String, Float)]) throws {
            guard let out = CA.devices().first(where: { CA.string($0, kAudioDevicePropertyDeviceUID) == outputUID }) else { throw AppRouter.RouteError(description: String(localized: "The virtual output device is not available. Install or enable a loopback driver such as BlackHole.")) }
            guard let ur44 = CA.ur44Device(),
                  let ur44UID = CA.string(ur44, kAudioDevicePropertyDeviceUID) else { throw AppRouter.RouteError(description: String(localized: "UR44 audio device not found")) }
            let outIn = CA.channels(out, input: true), urIn = CA.channels(ur44, input: true), outOut = CA.channels(out, input: false)

            var tapList: [[String: Any]] = []
            // Global input channel layout of the aggregate: virtual device inputs, UR44 inputs, then taps (stereo each).
            var sources: [(first: Int, gain: Float)] = inputs.map { (outIn + $0.firstChannel, $0.gain) }
            var next = outIn + urIn
            for (objs, name, gain) in apps where !objs.isEmpty {
                let desc = CATapDescription(stereoMixdownOfProcesses: objs)
                desc.name = "EasyMacDSP stream: \(name)"; desc.isPrivate = true; desc.muteBehavior = .unmuted
                var tap = AudioObjectID(kAudioObjectUnknown)
                let st = AudioHardwareCreateProcessTap(desc, &tap)
                guard st == noErr else { stop(); throw AppRouter.RouteError(description: String(localized: "Could not capture \(name) (\(st))")) }
                taps.append(tap)
                tapList.append([kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString])
                sources.append((next, gain)); next += 2
            }
            let dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "EasyMacDSP stream mix",
                kAudioAggregateDeviceUIDKey: "local.ur44mixer.stream." + UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID], [kAudioSubDeviceUIDKey: ur44UID, kAudioSubDeviceDriftCompensationKey: true]],
                kAudioAggregateDeviceTapListKey: tapList,
            ]
            var st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregate)
            guard st == noErr else { stop(); throw AppRouter.RouteError(description: String(localized: "Could not create the stream device (\(st))")) }

            let peak = self.peak, srcs = sources
            let scratch = UnsafeMutablePointer<Float32>.allocate(capacity: 2 * 16384); scratch.initialize(repeating: 0, count: 2 * 16384)
            st = AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregate, nil) { _, inData, _, outData, _ in
                let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                let output = UnsafeMutableAudioBufferListPointer(outData)
                for b in output { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
                guard let first = output.first, let dst = first.mData?.assumingMemoryBound(to: Float32.self), first.mNumberChannels >= 1 else { return }
                let outCh = Int(first.mNumberChannels), frames = min(16384, Int(first.mDataByteSize) / (4 * outCh))
                memset(scratch, 0, frames * 2 * 4)
                var base = 0
                for b in input {
                    let n = Int(b.mNumberChannels)
                    guard n > 0, let src = b.mData?.assumingMemoryBound(to: Float32.self) else { base += n; continue }
                    let f = min(frames, Int(b.mDataByteSize) / (4 * n))
                    for s in srcs {
                        for side in 0..<2 {
                            let c = s.first + side - base
                            guard c >= 0, c < n else { continue }
                            for i in 0..<f { scratch[i * 2 + side] += src[i * n + c] * s.gain }
                        }
                    }
                    base += n
                }
                var pk: Float = 0
                for i in 0..<frames {
                    let l = max(-1, min(1, scratch[i * 2])), r = max(-1, min(1, scratch[i * 2 + 1]))
                    dst[i * outCh] = l; if outCh > 1 { dst[i * outCh + 1] = r }
                    pk = max(pk, abs(l), abs(r))
                }
                if pk > peak.value { peak.value = pk }
            }
            _ = outOut
            guard st == noErr, let ioProc else { stop(); throw AppRouter.RouteError(description: String(localized: "Could not start the stream mix (\(st))")) }
            st = AudioDeviceStart(aggregate, ioProc)
            guard st == noErr else { stop(); throw AppRouter.RouteError(description: String(localized: "Could not start the stream mix (\(st))")) }
        }

        func takePeak() -> Float { let p = peak.value; peak.value = 0; return p }

        func stop() {
            if aggregate != kAudioObjectUnknown {
                if let ioProc { AudioDeviceStop(aggregate, ioProc); AudioDeviceDestroyIOProcID(aggregate, ioProc) }
                AudioHardwareDestroyAggregateDevice(aggregate); aggregate = AudioObjectID(kAudioObjectUnknown)
            }
            ioProc = nil
            for t in taps { AudioHardwareDestroyProcessTap(t) }
            taps = []
        }
        deinit { stop() }
    }
}

extension CA {
    /// Total channel count of a device in one direction.
    static func channels(_ dev: AudioObjectID, input: Bool) -> Int {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// The two independent stream mixes ("Stream" and "Chat"), each going to its own virtual device.
@MainActor
@Observable
final class StreamMixes {
    let mixes: [StreamMix]
    init(defaults: UserDefaults = .standard) {
        mixes = [StreamMix(title: String(localized: "Stream Mix"), key: "streamMix", preferredUID: "local.ur44mixer.virtual.stream", defaults: defaults),
                 StreamMix(title: String(localized: "Chat Mix"), key: "streamMix2", preferredUID: "local.ur44mixer.virtual.chat", defaults: defaults)]
    }
    func stopAll() { mixes.forEach { $0.stop() } }

    /// After Core Audio restarted (Setup's Install, Update or Remove): each mix waits for its own output at the
    /// same time, so one whose device is gone never delays another.
    func audioSystemRestarted(wait: Duration = .seconds(10)) async {
        await withTaskGroup(of: Void.self) { group in
            for mix in mixes { group.addTask { await mix.audioSystemRestarted(wait: wait) } }
        }
    }

    /// The UR44 went away: running mixes stop and start again when it is back, unless someone stops them meanwhile
    /// (the Stop button or easymacdsp://stream/stop).
    func suspend() { mixes.forEach { $0.suspend() } }
    /// A start while suspended (easymacdsp://stream/start included) opens nothing and waits for this.
    func resume() {
        mixes.forEach { $0.paused = false }
        mixes.filter(\.resumeWhenBack).forEach { $0.resumeWhenBack = false; $0.start() }
    }
}

struct StreamPanel: View {
    @Environment(StreamMixes.self) private var all
    @Environment(\.uiScale) private var s
    @AppStorage("streamPanelSelection") private var selection = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8 * s) {
            Segments(options: all.mixes.map { $0.title + ($0.running ? " ●" : "") }, selection: min(selection, all.mixes.count - 1)) { selection = $0 }
            StreamMixEditor(stream: all.mixes[min(selection, all.mixes.count - 1)])
        }
    }
}

struct StreamMixEditor: View {
    let stream: StreamMix
    @Environment(AppRouter.self) private var router
    @Environment(\.uiScale) private var s

    var body: some View {
        HStack(alignment: .top, spacing: 16 * s) {
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(stream.title)
                LEDButton(label: stream.running ? String(localized: "ON") : stream.pending ? String(localized: "WAIT") : String(localized: "START"), isOn: stream.running || stream.pending, help: String(localized: "Send the stream mix to the virtual device")) { stream.toggle() }
                    .frame(width: 170 * s)
                if stream.outputs.isEmpty {
                    Text("No virtual audio device found. Install the virtual devices in Setup, or a loopback driver such as BlackHole.").font(.system(size: 9.5 * s)).foregroundStyle(EasyTokens.warn).frame(width: 170 * s, alignment: .leading)
                    Button("Look for devices again") { stream.listOutputsAgain() }.controlSize(.small)
                } else {
                    Menu {
                        ForEach(stream.outputs) { o in Button(o.name) { stream.update { $0.outputUID = o.id; $0.userChoseOutput = true } } }
                        Divider()
                        Button("Look for devices again") { stream.refreshOutputs() }
                    } label: {
                        Text(stream.outputs.first { $0.id == stream.config.outputUID }.map { LocalizedStringKey("to \($0.name)") } ?? "choose device").font(.system(size: 10 * s, weight: .medium)).foregroundStyle(EasyTokens.ink)
                            .padding(.horizontal, 8 * s).frame(width: 170 * s, height: 20 * s, alignment: .leading).background(RoundedRectangle(cornerRadius: 5 * s).fill(EasyTokens.groove))
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    Text("In OBS, Discord or Zoom choose that device as the microphone.").font(.system(size: 9 * s)).foregroundStyle(EasyTokens.inkSecondary).frame(width: 170 * s, alignment: .leading)
                }
                EasyKit.Meter(decibels: 20 * log10(Double(stream.level)))
                .frame(width: 170 * s, height: 5 * s).accessibilityLabel("Stream mix level")
                if let e = stream.error { Text(e).font(.system(size: 9 * s)).foregroundStyle(EasyTokens.danger).frame(width: 170 * s, alignment: .leading) }
            }
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(String(localized: "UR44 inputs"))
                HStack(spacing: 6 * s) {
                    ForEach(0..<3, id: \.self) { i in
                        VStack(spacing: 4 * s) {
                            LEDButton(label: "IN \(i * 2 + 1)/\(i * 2 + 2)", isOn: stream.config.inputPairs[i], help: String(localized: "Include these inputs (as recorded, including loopback if it is on)")) {
                                stream.update { $0.inputPairs[i].toggle() }
                            }
                            .frame(width: 58 * s)
                            ParameterKnob(value: Int(stream.config.inputGainDB[i]), range: -40...12, resetTo: 0, title: String(localized: "Gain"), text: MetricFormat.value(stream.config.inputGainDB[i], .decibels)) { v in
                                stream.update { $0.inputGainDB[i] = Double(v) }
                            }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(String(localized: "Apps in the stream"))
                if router.apps.isEmpty { Text("Apps appear here once they play audio.").font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 3 * s) {
                        ForEach(router.apps) { app in
                            let on = stream.config.apps[app.id] != nil
                            HStack(spacing: 6 * s) {
                                LEDButton(label: on ? String(localized: "IN STREAM") : String(localized: "ADD"), isOn: on, help: String(localized: "Include this app in the stream mix (you keep hearing it as before)")) {
                                    stream.update { if on { $0.apps[app.id] = nil } else { $0.apps[app.id] = 0 } }
                                }
                                .frame(width: 70 * s)
                                if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 16 * s, height: 16 * s) }
                                Text(app.name).font(.system(size: 10.5 * s)).foregroundStyle(EasyTokens.ink).lineLimit(1).frame(width: 150 * s, alignment: .leading)
                                if on {
                                    ParameterKnob(value: Int(stream.config.apps[app.id] ?? 0), range: -40...12, resetTo: 0, title: String(localized: "Gain"), text: MetricFormat.value(stream.config.apps[app.id] ?? 0, .decibels)) { v in
                                        stream.update { $0.apps[app.id] = Double(v) }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 96 * s)
            }
        }
    }
}
