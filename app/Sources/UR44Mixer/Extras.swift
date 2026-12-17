import AppKit
import Carbon.HIToolbox
import CoreAudio
import CoreMIDI
import EasyKit
import Observation
import SwiftUI
import Synchronization
import UR44Kit

@MainActor final class HotKeys {
    enum Action: UInt32, CaseIterable {
        case micMute = 1, pushToTalk, dim, loopback
        var title: String { switch self { case .micMute: String(localized: "Mute / unmute microphone"); case .pushToTalk: String(localized: "Push to talk (hold)"); case .dim: String(localized: "Dim MIX 1 by 20 dB"); case .loopback: String(localized: "Loopback on / off") } }
        var keyLabel: String { switch self { case .micMute: "⌃⌥M"; case .pushToTalk: String(localized: "⌃⌥Space", comment: "hotkey: Control-Option-Space"); case .dim: "⌃⌥D"; case .loopback: "⌃⌥L" } }
        var keyCode: UInt32 { switch self { case .micMute: UInt32(kVK_ANSI_M); case .pushToTalk: UInt32(kVK_Space); case .dim: UInt32(kVK_ANSI_D); case .loopback: UInt32(kVK_ANSI_L) } }
    }
    static let shared = HotKeys(); private var refs: [EventHotKeyRef?] = [], handler: EventHandlerRef?
    weak var model: MixerModel?; private(set) var enabled = UserDefaults.standard.bool(forKey: "hotkeysEnabled")

    func apply() {
        enabled = UserDefaults.standard.bool(forKey: "hotkeysEnabled"); refs.compactMap { $0 }.forEach { UnregisterEventHotKey($0) }; refs = []; guard enabled else { return }
        if handler == nil {
            var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)), EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID(); GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed), raw = id.id; DispatchQueue.main.async { MainActor.assumeIsolated { HotKeys.shared.fire(raw, pressed: pressed) } }; return noErr
            }, 2, &specs, nil, &handler)
        }
        for a in Action.allCases { var ref: EventHotKeyRef?; RegisterEventHotKey(a.keyCode, UInt32(controlKey | optionKey), EventHotKeyID(signature: OSType(0x55523434), id: a.rawValue), GetApplicationEventTarget(), 0, &ref); refs.append(ref) }
    }
    private func fire(_ raw: UInt32, pressed: Bool) {
        guard let model, let a = Action(rawValue: raw), model.connection == .ready else { return }
        switch a { case .micMute: if pressed { model.setMicMuted(!model.micMuted) }; case .pushToTalk: model.setMicMuted(!pressed); case .dim: if pressed { model.toggleDim() }; case .loopback: if pressed { model.toggleLoopback() } }
    }
}

@MainActor enum URLCommands {
    static func handle(_ url: URL, model: MixerModel, scenes: SceneStore, streams: StreamMixes? = nil) {
        guard let scheme = url.scheme?.lowercased(), scheme == "easymacdsp" || scheme == "ur44mixer", ["stream", "chat", "probe"].contains(url.host ?? "") || model.connection == .ready || model.connection == .demo else { return }
        let parts = ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).map { $0.removingPercentEncoding ?? $0 }; guard let cmd = parts.first else { return }; let arg = parts.count > 1 ? parts[1] : ""
        switch cmd {
        case "mic": model.setMicMuted(arg == "mute" ? true : (arg == "unmute" ? false : !model.micMuted))
        case "probe": DeviceProbe.run(uid: arg, resultFile: scenes.directory.deletingLastPathComponent().appendingPathComponent("probe.txt"))
        case "stream", "chat":
            let idx = cmd == "chat" ? 1 : 0; guard let streams, idx < streams.mixes.count else { return }; let s = streams.mixes[idx]
            if arg == "start" { s.start() } else if arg == "stop" { s.stop() }
            else { try? "\(s.title): devices=\(s.outputs.map(\.name)) running=\(s.running) level=\(s.level) error=\(s.error ?? "none") output=\(s.config.outputUID) connection=\(model.connection)\n".write(to: scenes.directory.deletingLastPathComponent().appendingPathComponent("status.txt"), atomically: true, encoding: .utf8) } // not shown
        case "dim": model.toggleDim()
        case "loopback": if arg == "on" { model.set(.patchLoopbackMode, 0, 1) } else if arg == "off" { model.set(.patchLoopbackMode, 0, 0) } else { model.toggleLoopback() }
        case "mix": if let n = Int(arg), n == 1 || n == 2 { model.mix = n - 1 }
        case "scene": if let e = scenes.entries.first(where: { $0.name.caseInsensitiveCompare(arg) == .orderedSame }) { model.recall(e.values) }
        case "set": if parts.count == 4, let idx = Int(parts[2]), let val = Int(parts[3]), let p = paramByLowerName[arg.lowercased()], p != .haP48VOnf { model.set(p, idx, val) }
        default: break
        }
    }
}

@MainActor @Observable final class AutoRules {
    struct Rule: Codable, Identifiable, Equatable { var id = UUID(); var bundleID, appName, sceneName: String; var onLaunch: Bool }
    private(set) var rules: [Rule]
    private let box: DefaultsBox<[Rule]>
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    weak var model: MixerModel?; weak var scenes: SceneStore?

    init(defaults: UserDefaults = .standard) {
        box = DefaultsBox(key: "autoRules", default: [], defaults: defaults); rules = box.value; let nc = NSWorkspace.shared.notificationCenter
        for (name, launch) in [(NSWorkspace.didLaunchApplicationNotification, true), (NSWorkspace.didTerminateApplicationNotification, false)] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier; MainActor.assumeIsolated { self?.appEvent(id, launched: launch) } })
        }
    }
    deinit { let nc = NSWorkspace.shared.notificationCenter; observers.forEach { nc.removeObserver($0) } }
    private func appEvent(_ id: String?, launched: Bool) {
        guard let id, let model, let scenes, model.connection == .ready else { return }
        for r in rules where r.bundleID == id && r.onLaunch == launched { if let e = scenes.entries.first(where: { $0.name == r.sceneName }) { model.recall(e.values) } }
    }
    func add(_ r: Rule) { rules.append(r); box.set(rules, immediate: true) }; func remove(_ r: Rule) { rules.removeAll { $0.id == r.id }; box.set(rules, immediate: true) }; func flush() { box.flush() }
}

struct MiniMixer: View {
    @Environment(MixerModel.self) private var model
    @Environment(SceneStore.self) private var scenes
    let open: () -> Void; let settings: () -> Void; let maxBodyHeight: CGFloat
    var body: some View {
        Panel("EasyMacDSP", open: open, settings: settings, quit: { NSApp.terminate(nil) }, hostBacked: true, maxBodyHeight: maxBodyHeight) {
            if model.connection == .ready || model.connection == .demo {
                VStack(alignment: .leading, spacing: EasyTokens.space2) {
                    HStack(spacing: 14) { FaderKnob(title: "MIX 1 MASTER", param: .masterMixBus1Level, resetTo: 103); FaderKnob(title: "COMPUTER", param: .dawSendMixBus1Level, resetTo: 103); HStack(alignment: .bottom, spacing: 3) { ChannelMeter(index: 8); ChannelMeter(index: 9) }.frame(height: 70) }
                    HStack(spacing: 6) {
                        LEDButton(label: model.micMuted ? String(localized: "MIC MUTED") : String(localized: "MIC LIVE"), isOn: model.micMuted, help: String(localized: "Mute the microphone inputs in both mixes")) { model.setMicMuted(!model.micMuted) }
                        LEDButton(label: "DIM", isOn: model.isDimmed, help: String(localized: "Lower MIX 1 by 20 dB")) { model.toggleDim() }
                        LEDButton(label: "LOOPBACK", isOn: model.value(.patchLoopbackMode) == 1, help: String(localized: "Loopback on/off")) { model.toggleLoopback() }
                    }
                }.padding(EasyTokens.space3).frame(maxWidth: .infinity).mixerSurface(EasyTokens.console)
                if !scenes.entries.isEmpty { Divider(); SectionLabel(String(localized: "Scenes")); ForEach(scenes.entries.prefix(8)) { e in Button(e.name) { model.recall(e.values) }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(EasyTokens.ink) } }
            } else { Text("UR44 not connected").font(.system(size: 12)).foregroundStyle(EasyTokens.inkSecondary); Button("Connect") { model.connect() } }
        }.onAppear { model.setMiniVisible(true) }.onDisappear { model.setMiniVisible(false) }
    }
}

struct ExtrasSettings: View {
    private struct RunningApp: Identifiable { let id, name: String }
    @Environment(SceneStore.self) private var scenes; @Environment(AutoRules.self) private var rules; @Environment(\.uiScale) private var s
    @AppStorage("hotkeysEnabled") private var hotkeys = false
    @State private var pickApp = ""; @State private var pickScene = ""; @State private var pickLaunch = true; @State private var runningApps: [RunningApp] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10 * s) {
            Toggle("Global hotkeys", isOn: $hotkeys).onChange(of: hotkeys) { HotKeys.shared.apply() }.font(.system(size: 12 * s, weight: .medium))
            if hotkeys { ForEach(HotKeys.Action.allCases, id: \.rawValue) { a in HStack { Text(a.keyLabel).font(.system(size: 10.5 * s, weight: .semibold).monospaced()).frame(width: 70 * s, alignment: .leading); Text(a.title).font(.system(size: 10.5 * s)) }.foregroundStyle(EasyTokens.inkSecondary) } }
            Divider(); Text("Automatic scenes").scaledFont(12, s, weight: .medium)
            if rules.rules.isEmpty { Text("No rules yet. Example: recall “Call” when Zoom opens.").scaledFont(10, s, color: EasyTokens.inkSecondary) }
            ForEach(rules.rules) { r in HStack { Text(r.onLaunch ? "When \(r.appName) opens → \(r.sceneName)" as LocalizedStringKey : "When \(r.appName) quits → \(r.sceneName)").scaledFont(10.5, s); Spacer(); Button("Remove") { rules.remove(r) }.controlSize(.small) } }
            if scenes.entries.isEmpty { Text("Save a scene first to create rules.").scaledFont(10, s, color: EasyTokens.inkSecondary) }
            else {
                HStack {
                    Picker("App", selection: $pickApp) { Text("Choose a running app").tag(""); ForEach(runningApps) { Text($0.name).tag($0.id) } }.labelsHidden()
                    Picker("When", selection: $pickLaunch) { Text("opens").tag(true); Text("quits").tag(false) }.labelsHidden().fixedSize()
                    Picker("Scene", selection: $pickScene) { Text("Scene").tag(""); ForEach(scenes.entries) { Text($0.name).tag($0.name) } }.labelsHidden()
                    Button("Add") { rules.add(.init(bundleID: pickApp, appName: runningApps.first { $0.id == pickApp }?.name ?? pickApp, sceneName: pickScene, onLaunch: pickLaunch)); pickApp = ""; pickScene = "" }.disabled(pickApp.isEmpty || pickScene.isEmpty)
                }.controlSize(.small)
            }
        }.onAppear {
            var seen: Set<String> = []
            runningApps = NSWorkspace.shared.runningApplications.compactMap { a in guard a.activationPolicy == .regular, let id = a.bundleIdentifier, seen.insert(id).inserted else { return nil }; return RunningApp(id: id, name: a.localizedName ?? id) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }
}

enum DeviceProbe {
    final class Acc: Sendable { let sum = AtomicDouble(0), peak = AtomicFloat(0), frames = Atomic<Int>(0) }
    @MainActor static func run(uid: String, resultFile: URL) {
        guard let dev = CA.devices().first(where: { CA.string($0, kAudioDevicePropertyDeviceUID) == uid }) else { try? "device \(uid) not found\n".write(to: resultFile, atomically: true, encoding: .utf8); return } // not shown
        let acc = Acc(); var proc: AudioDeviceIOProcID?
        let st = AudioDeviceCreateIOProcIDWithBlock(&proc, dev, nil) { _, inData, _, _, _ in
            var s = 0.0, pk: Float = 0, frames = 0
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData)) { guard let p = b.mData?.assumingMemoryBound(to: Float32.self) else { continue }; let n = Int(b.mDataByteSize) / 4; for i in 0..<n { let v = p[i]; s += Double(v * v); pk = max(pk, abs(v)) }; frames += n }
            if frames > 0 { acc.sum.add(s); acc.peak.updateMax(pk); _ = acc.frames.wrappingAdd(frames, ordering: .relaxed) }
        }
        guard st == noErr, let proc else { try? "probe failed (\(st))\n".write(to: resultFile, atomically: true, encoding: .utf8); return } // not shown
        AudioDeviceStart(dev, proc)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            AudioDeviceStop(dev, proc); AudioDeviceDestroyIOProcID(dev, proc); let n = acc.frames.load(ordering: .relaxed), sum = acc.sum.value
            try? String(format: "uid=%@ samples=%d rms=%.1f dBFS peak=%.4f\n", uid, n, n > 0 && sum > 0 ? 10 * log10(sum / Double(n)) : -Double.infinity, acc.peak.value).write(to: resultFile, atomically: true, encoding: .utf8)
        }
    }
}

@MainActor @Observable final class MIDIControl {
    struct Binding: Codable, Identifiable, Equatable { var id: String { "\(channel):\(cc)" }; var channel, cc, index: Int; var param: String }
    private(set) var bindings: [Binding]
    var learning = false
    private(set) var lastSeen = ""
    weak var model: MixerModel?
    @ObservationIgnored private let box: DefaultsBox<[Binding]>
    @ObservationIgnored nonisolated(unsafe) private var client = MIDIClientRef()
    @ObservationIgnored nonisolated(unsafe) private var port = MIDIPortRef()
    @ObservationIgnored private var connectedSources: Set<MIDIEndpointRef> = []

    init(defaults: UserDefaults = .standard) { box = DefaultsBox(key: "midiBindings", default: [], defaults: defaults); bindings = box.value }
    deinit { if client != 0 { MIDIClientDispose(client) } }

    func start() {
        guard client == 0 else { return }
        MIDIClientCreateWithBlock("EasyMacDSP controllers" as CFString, &client) { [weak self] _ in DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectSources() } } }
        MIDIInputPortCreateWithBlock(client, "controllers" as CFString, &port) { [weak self] list, _ in
            var events: [(Int, Int, Int)] = []
            list.forEachPacketBytes { bytes in var i = 0; while i + 2 < bytes.count { let b = bytes[i]; if b & 0xF0 == 0xB0 { events.append((Int(b & 0x0F), Int(bytes[i + 1]), Int(bytes[i + 2]))); i += 3 } else if b & 0x80 != 0 { i += (b & 0xF0 == 0xC0 || b & 0xF0 == 0xD0) ? 2 : 3 } else { i += 1 } } }
            if !events.isEmpty { DispatchQueue.main.async { MainActor.assumeIsolated { events.forEach { self?.handle(channel: $0.0, cc: $0.1, value: $0.2) } } } }
        }
        connectSources()
    }
    func stop() { if port != 0 { connectedSources.forEach { MIDIPortDisconnectSource(port, $0) }; connectedSources.removeAll() }; if client != 0 { MIDIClientDispose(client); client = 0; port = 0 } }
    private func connectSources() {
        let cur = Set((0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) })
        connectedSources.subtracting(cur).forEach { MIDIPortDisconnectSource(port, $0) }; cur.subtracting(connectedSources).forEach { MIDIPortConnectSource(port, $0, nil) }; connectedSources = cur
    }
    private func handle(channel: Int, cc: Int, value: Int) {
        lastSeen = String(localized: "channel \(channel + 1), controller \(cc)"); guard let model else { return }
        if learning, let t = model.lastTouched, let name = paramInfo[t.param.rawValue]?.name {
            bindings.removeAll { $0.channel == channel && $0.cc == cc }; bindings.append(Binding(channel: channel, cc: cc, index: t.index, param: name)); box.set(bindings, immediate: true); learning = false; return
        }
        guard model.connection == .ready else { return }
        for b in bindings where b.channel == channel && b.cc == cc { if let p = paramByName[b.param] { model.setFromController(p, b.index, cc: value) } }
    }
    func remove(_ b: Binding) { bindings.removeAll { $0 == b }; box.set(bindings, immediate: true) }; func flush() { box.flush() }
}

struct MIDISettings: View {
    @Environment(MIDIControl.self) private var midi; @Environment(MixerModel.self) private var model; @Environment(\.uiScale) private var s
    private func describe(_ n: String, _ i: Int) -> String { n.hasPrefix("Ch") || n.hasPrefix("Ha") ? String(localized: "\(n) · input \(i + 1)") : (i > 0 ? "\(n) · \(i + 1)" : n) }
    var body: some View {
        VStack(alignment: .leading, spacing: 6 * s) {
            Text("MIDI controller").scaledFont(12, s, weight: .medium)
            HStack {
                Button(midi.learning ? String(localized: "Waiting for your controller…") : String(localized: "Learn")) { midi.learning.toggle() }.controlSize(.small)
                if let t = model.lastTouched, let n = paramInfo[t.param.rawValue]?.name { Text("Will bind: \(describe(n, t.index))").scaledFont(10, s, color: EasyTokens.inkSecondary) }
                else { Text("First move the control you want in the mixer window, then press Learn and move the knob, fader or button on your controller.").scaledFont(10, s, color: EasyTokens.inkSecondary) }
            }
            if !midi.lastSeen.isEmpty { Text("Last received: \(midi.lastSeen)").scaledFont(9.5, s, color: EasyTokens.inkSecondary) }
            ForEach(midi.bindings) { b in HStack { Text("Ch \(b.channel + 1) · CC \(b.cc)  →  \(describe(b.param, b.index))").scaledFont(10.5, s); Spacer(); Button("Remove") { midi.remove(b) }.controlSize(.small) } }
        }
    }
}
