import AppKit
import Carbon.HIToolbox
import CoreAudio
import EasyKit
import Observation
import SwiftUI
import Synchronization
import UR44Kit

// MARK: - Global hotkeys (Carbon hotkeys work system-wide without accessibility permission)

@MainActor
final class HotKeys {
    enum Action: UInt32, CaseIterable {
        case micMute = 1, pushToTalk, dim, loopback
        var title: String {
            switch self {
            case .micMute: String(localized: "Mute / unmute microphone")
            case .pushToTalk: String(localized: "Push to talk (hold)")
            case .dim: String(localized: "Dim MIX 1 by 20 dB")
            case .loopback: String(localized: "Loopback on / off")
            }
        }
        var keyLabel: String {
            switch self {
            case .micMute: "⌃⌥M"
            case .pushToTalk: String(localized: "⌃⌥Space", comment: "hotkey: Control-Option-Space")
            case .dim: "⌃⌥D"
            case .loopback: "⌃⌥L"
            }
        }
        var keyCode: UInt32 {
            switch self { case .micMute: UInt32(kVK_ANSI_M); case .pushToTalk: UInt32(kVK_Space); case .dim: UInt32(kVK_ANSI_D); case .loopback: UInt32(kVK_ANSI_L) }
        }
    }

    static let shared = HotKeys()
    private var refs: [EventHotKeyRef?] = []
    private var handler: EventHandlerRef?
    weak var model: MixerModel?
    private(set) var enabled = UserDefaults.standard.bool(forKey: "hotkeysEnabled")

    func apply() {
        enabled = UserDefaults.standard.bool(forKey: "hotkeysEnabled")
        for r in refs { if let r { UnregisterEventHotKey(r) } }
        refs = []
        guard enabled else { return }
        if handler == nil {
            var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                         EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed), raw = id.id
                DispatchQueue.main.async { MainActor.assumeIsolated { HotKeys.shared.fire(raw, pressed: pressed) } }
                return noErr
            }, 2, &specs, nil, &handler)
        }
        for a in Action.allCases {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(a.keyCode, UInt32(controlKey | optionKey), EventHotKeyID(signature: OSType(0x55523434), id: a.rawValue), GetApplicationEventTarget(), 0, &ref)
            refs.append(ref)
        }
    }

    private func fire(_ raw: UInt32, pressed: Bool) {
        guard let model, let action = Action(rawValue: raw), model.connection == .ready else { return }
        switch action {
        case .micMute: if pressed { model.setMicMuted(!model.micMuted) }
        case .pushToTalk: model.setMicMuted(!pressed)
        case .dim: if pressed { model.toggleDim() }
        case .loopback: if pressed { model.toggleLoopback() }
        }
    }
}

// MARK: - URL commands: easymacdsp://... (also legacy ur44mixer://...)

@MainActor
enum URLCommands {
    static func handle(_ url: URL, model: MixerModel, scenes: SceneStore, streams: StreamMixes? = nil) {
        guard let scheme = url.scheme?.lowercased(), scheme == "easymacdsp" || scheme == "ur44mixer" else { return }
        let isStream = url.host == "stream" || url.host == "chat" || url.host == "probe"
        guard isStream || model.connection == .ready || model.connection == .demo else { return }
        let parts = ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).map { $0.removingPercentEncoding ?? $0 }
        guard let cmd = parts.first else { return }
        let arg = parts.count > 1 ? parts[1] : ""
        switch cmd {
        case "mic":
            switch arg { case "mute": model.setMicMuted(true); case "unmute": model.setMicMuted(false); default: model.setMicMuted(!model.micMuted) }
        case "probe":
            DeviceProbe.run(uid: arg, resultFile: scenes.directory.deletingLastPathComponent().appendingPathComponent("probe.txt"))
        case "stream", "chat":
            let idx = cmd == "chat" ? 1 : 0
            guard let streams, idx < streams.mixes.count else { return }
            let stream = streams.mixes[idx]
            switch arg {
            case "start": stream.start()
            case "stop": stream.stop()
            default:
                let text = "\(stream.title): devices=\(stream.outputs.map(\.name)) running=\(stream.running) level=\(stream.level) error=\(stream.error ?? "none") output=\(stream.config.outputUID) connection=\(model.connection)\n" // not shown
                try? text.write(to: scenes.directory.deletingLastPathComponent().appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
            }
        case "dim": model.toggleDim()
        case "loopback":
            switch arg { case "on": model.set(.patchLoopbackMode, 0, 1); case "off": model.set(.patchLoopbackMode, 0, 0); default: model.toggleLoopback() }
        case "mix": if let n = Int(arg), n == 1 || n == 2 { model.mix = n - 1 }
        case "scene":
            if let e = scenes.entries.first(where: { $0.name.caseInsensitiveCompare(arg) == .orderedSame }) { model.recall(e.values) }
        case "set":
            guard parts.count == 4, let index = Int(parts[2]), let value = Int(parts[3]),
                  let p = paramByLowerName[arg.lowercased()], p != .haP48VOnf else { return }
            model.set(p, index, value)
        default: break
        }
    }
}

// MARK: - Automatic scene switching when apps start or quit

@MainActor
@Observable
final class AutoRules {
    struct Rule: Codable, Identifiable, Equatable {
        var id = UUID()
        var bundleID, appName, sceneName: String
        var onLaunch: Bool
    }

    private(set) var rules: [Rule]
    private let box: DefaultsBox<[Rule]>
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    weak var model: MixerModel?
    weak var scenes: SceneStore?

    init(defaults: UserDefaults = .standard) {
        box = DefaultsBox(key: "autoRules", default: [], defaults: defaults)
        rules = box.value
        let nc = NSWorkspace.shared.notificationCenter
        for (name, launch) in [(NSWorkspace.didLaunchApplicationNotification, true), (NSWorkspace.didTerminateApplicationNotification, false)] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let id = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                MainActor.assumeIsolated { self?.appEvent(id, launched: launch) }
            })
        }
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        observers.forEach { nc.removeObserver($0) }
    }

    private func appEvent(_ bundleID: String?, launched: Bool) {
        guard let bundleID, let model, let scenes, model.connection == .ready else { return }
        for r in rules where r.bundleID == bundleID && r.onLaunch == launched {
            if let e = scenes.entries.first(where: { $0.name == r.sceneName }) { model.recall(e.values) }
        }
    }

    func add(_ rule: Rule) { rules.append(rule); box.set(rules, immediate: true) }
    func remove(_ rule: Rule) { rules.removeAll { $0.id == rule.id }; box.set(rules, immediate: true) }
    func flush() { box.flush() }
}

// MARK: - Menu bar mini mixer

struct MiniMixer: View {
    @Environment(MixerModel.self) private var model
    @Environment(SceneStore.self) private var scenes
    let open: () -> Void
    let settings: () -> Void
    let maxBodyHeight: CGFloat

    var body: some View {
        Panel("EasyMacDSP", open: open, settings: settings, quit: { NSApp.terminate(nil) },
              hostBacked: true, maxBodyHeight: maxBodyHeight) {
            if model.connection == .ready || model.connection == .demo {
                VStack(alignment: .leading, spacing: EasyTokens.space2) {
                    HStack(spacing: 14) {
                        ParameterKnob(value: model.value(.masterMixBus1Level), range: 0...127, resetTo: 103,
                                      title: "MIX 1 MASTER", text: gainLabel(model.value(.masterMixBus1Level))) { model.set(.masterMixBus1Level, 0, $0) }
                        ParameterKnob(value: model.value(.dawSendMixBus1Level), range: 0...127, resetTo: 103,
                                      title: "COMPUTER", text: gainLabel(model.value(.dawSendMixBus1Level))) { model.set(.dawSendMixBus1Level, 0, $0) }
                        HStack(alignment: .bottom, spacing: 3) { ChannelMeter(index: 8); ChannelMeter(index: 9) }.frame(height: 70)
                    }
                    HStack(spacing: 6) {
                        LEDButton(label: model.micMuted ? String(localized: "MIC MUTED") : String(localized: "MIC LIVE"), isOn: model.micMuted, help: String(localized: "Mute the microphone inputs in both mixes")) { model.setMicMuted(!model.micMuted) }
                        LEDButton(label: "DIM", isOn: model.isDimmed, help: String(localized: "Lower MIX 1 by 20 dB")) { model.toggleDim() }
                        LEDButton(label: "LOOPBACK", isOn: model.value(.patchLoopbackMode) == 1, help: String(localized: "Loopback on/off")) { model.toggleLoopback() }
                    }
                }
                .padding(EasyTokens.space3).frame(maxWidth: .infinity).mixerSurface(EasyTokens.console)
                if !scenes.entries.isEmpty {
                    Divider()
                    SectionLabel(String(localized: "Scenes"))
                    ForEach(scenes.entries.prefix(8)) { e in
                        Button(e.name) { model.recall(e.values) }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(EasyTokens.ink)
                    }
                }
            } else {
                Text("UR44 not connected").font(.system(size: 12)).foregroundStyle(EasyTokens.inkSecondary)
                Button("Connect") { model.connect() }
            }
        }
        .onAppear { model.setMiniVisible(true) }
        .onDisappear { model.setMiniVisible(false) }
    }
}

// MARK: - Settings for extras (shown inside Setup)

struct ExtrasSettings: View {
    private struct RunningApp: Identifiable { let id: String; let name: String }
    @Environment(SceneStore.self) private var scenes
    @Environment(AutoRules.self) private var rules
    @Environment(\.uiScale) private var s
    @AppStorage("hotkeysEnabled") private var hotkeys = false
    @State private var pickApp = ""
    @State private var pickScene = ""
    @State private var pickLaunch = true
    @State private var runningApps: [RunningApp] = []

    private func loadRunningApps() {
        var seen: Set<String> = []
        runningApps = NSWorkspace.shared.runningApplications.compactMap { a in
            guard a.activationPolicy == .regular, let id = a.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return RunningApp(id: id, name: a.localizedName ?? id)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10 * s) {
            Toggle("Global hotkeys", isOn: $hotkeys).onChange(of: hotkeys) { HotKeys.shared.apply() }
                .font(.system(size: 12 * s, weight: .medium))
            if hotkeys {
                ForEach(HotKeys.Action.allCases, id: \.rawValue) { a in
                    HStack {
                        Text(a.keyLabel).font(.system(size: 10.5 * s, weight: .semibold).monospaced()).frame(width: 70 * s, alignment: .leading)
                        Text(a.title).font(.system(size: 10.5 * s))
                    }.foregroundStyle(EasyTokens.inkSecondary)
                }
            }
            Divider()
            Text("Automatic scenes").font(.system(size: 12 * s, weight: .medium)).foregroundStyle(EasyTokens.ink)
            if rules.rules.isEmpty { Text("No rules yet. Example: recall “Call” when Zoom opens.").font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary) }
            ForEach(rules.rules) { r in
                HStack {
                    Text(r.onLaunch ? "When \(r.appName) opens → \(r.sceneName)" as LocalizedStringKey : "When \(r.appName) quits → \(r.sceneName)").font(.system(size: 10.5 * s)).foregroundStyle(EasyTokens.ink)
                    Spacer()
                    Button("Remove") { rules.remove(r) }.controlSize(.small)
                }
            }
            if scenes.entries.isEmpty {
                Text("Save a scene first to create rules.").font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary)
            } else {
                HStack {
                    Picker("App", selection: $pickApp) {
                        Text("Choose a running app").tag("")
                        ForEach(runningApps) { a in Text(a.name).tag(a.id) }
                    }.labelsHidden()
                    Picker("When", selection: $pickLaunch) { Text("opens").tag(true); Text("quits").tag(false) }.labelsHidden().fixedSize()
                    Picker("Scene", selection: $pickScene) {
                        Text("Scene").tag("")
                        ForEach(scenes.entries) { e in Text(e.name).tag(e.name) }
                    }.labelsHidden()
                    Button("Add") {
                        let name = runningApps.first { $0.id == pickApp }?.name ?? pickApp
                        rules.add(.init(bundleID: pickApp, appName: name, sceneName: pickScene, onLaunch: pickLaunch))
                        pickApp = ""; pickScene = ""
                    }.disabled(pickApp.isEmpty || pickScene.isEmpty)
                }.controlSize(.small)
            }
        }
        .onAppear(perform: loadRunningApps)
    }
}

/// Measures the input level of an audio device (diagnostics) using lock-free atomics.
enum DeviceProbe {
    final class Acc: Sendable {
        let sum = AtomicDouble(0)
        let peak = AtomicFloat(0)
        let frames = Atomic<Int>(0)
    }

    @MainActor static func run(uid: String, resultFile: URL) {
        guard let dev = CA.devices().first(where: { CA.string($0, kAudioDevicePropertyDeviceUID) == uid }) else {
            try? "device \(uid) not found\n".write(to: resultFile, atomically: true, encoding: .utf8); return
        }
        let acc = Acc(); var proc: AudioDeviceIOProcID?
        let st = AudioDeviceCreateIOProcIDWithBlock(&proc, dev, nil) { _, inData, _, _, _ in
            var localSum = 0.0, localPeak: Float = 0, localFrames = 0
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData)) {
                guard let p = b.mData?.assumingMemoryBound(to: Float32.self) else { continue }
                let n = Int(b.mDataByteSize) / 4
                for i in 0..<n { let v = p[i]; localSum += Double(v * v); let a = abs(v); if a > localPeak { localPeak = a } }
                localFrames += n
            }
            if localFrames > 0 {
                acc.sum.add(localSum); acc.peak.updateMax(localPeak)
                _ = acc.frames.wrappingAdd(localFrames, ordering: .relaxed)
            }
        }
        guard st == noErr, let proc else { try? "probe failed (\(st))\n".write(to: resultFile, atomically: true, encoding: .utf8); return } // not shown
        AudioDeviceStart(dev, proc)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            AudioDeviceStop(dev, proc); AudioDeviceDestroyIOProcID(dev, proc)
            let n = acc.frames.load(ordering: .relaxed), sum = acc.sum.value, pk = acc.peak.value
            let rms = n > 0 && sum > 0 ? 10 * log10(sum / Double(n)) : -Double.infinity
            let text = String(format: "uid=%@ samples=%d rms=%.1f dBFS peak=%.4f\n", uid, n, rms, pk)
            try? text.write(to: resultFile, atomically: true, encoding: .utf8)
        }
    }
}
