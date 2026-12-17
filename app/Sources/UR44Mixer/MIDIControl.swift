import CoreMIDI
import EasyKit
import Observation
import SwiftUI
import UR44Kit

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
            list.forEachPacketBytes { bytes in
                var i = 0, n = bytes.count
                while i + 2 < n {
                    let b = bytes[i]
                    if b & 0xF0 == 0xB0 { events.append((Int(b & 0x0F), Int(bytes[i + 1]), Int(bytes[i + 2]))); i += 3 }
                    else if b & 0x80 != 0 { i += (b & 0xF0 == 0xC0 || b & 0xF0 == 0xD0) ? 2 : 3 } else { i += 1 }
                }
            }
            guard !events.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { for e in events { self?.handle(channel: e.0, cc: e.1, value: e.2) } } }
        }
        connectSources()
    }

    func stop() {
        if port != 0 { connectedSources.forEach { MIDIPortDisconnectSource(port, $0) }; connectedSources.removeAll() }
        if client != 0 { MIDIClientDispose(client); client = 0; port = 0 }
    }

    private func connectSources() {
        let current = Set((0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) })
        connectedSources.subtracting(current).forEach { MIDIPortDisconnectSource(port, $0) }
        current.subtracting(connectedSources).forEach { MIDIPortConnectSource(port, $0, nil) }
        connectedSources = current
    }

    private func handle(channel: Int, cc: Int, value: Int) {
        lastSeen = String(localized: "channel \(channel + 1), controller \(cc)")
        guard let model else { return }
        if learning, let t = model.lastTouched, let name = paramInfo[t.param.rawValue]?.name {
            bindings.removeAll { $0.channel == channel && $0.cc == cc }
            bindings.append(Binding(channel: channel, cc: cc, index: t.index, param: name))
            box.set(bindings, immediate: true); learning = false; return
        }
        guard model.connection == .ready else { return }
        for b in bindings where b.channel == channel && b.cc == cc { if let p = paramByName[b.param] { model.setFromController(p, b.index, cc: value) } }
    }

    func remove(_ b: Binding) { bindings.removeAll { $0 == b }; box.set(bindings, immediate: true) }
    func flush() { box.flush() }
}

struct MIDISettings: View {
    @Environment(MIDIControl.self) private var midi
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s

    private func describe(_ name: String, _ index: Int) -> String {
        name.hasPrefix("Ch") || name.hasPrefix("Ha") ? String(localized: "\(name) · input \(index + 1)") : (index > 0 ? "\(name) · \(index + 1)" : name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6 * s) {
            Text("MIDI controller").font(.system(size: 12 * s, weight: .medium)).foregroundStyle(EasyTokens.ink)
            HStack {
                Button(midi.learning ? String(localized: "Waiting for your controller…") : String(localized: "Learn")) { midi.learning.toggle() }.controlSize(.small)
                if let t = model.lastTouched, let name = paramInfo[t.param.rawValue]?.name {
                    Text("Will bind: \(describe(name, t.index))").font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary)
                } else {
                    Text("First move the control you want in the mixer window, then press Learn and move the knob, fader or button on your controller.").font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary)
                }
            }
            if !midi.lastSeen.isEmpty { Text("Last received: \(midi.lastSeen)").font(.system(size: 9.5 * s)).foregroundStyle(EasyTokens.inkSecondary) }
            ForEach(midi.bindings) { b in
                HStack { Text("Ch \(b.channel + 1) · CC \(b.cc)  →  \(describe(b.param, b.index))").font(.system(size: 10.5 * s)).foregroundStyle(EasyTokens.ink); Spacer(); Button("Remove") { midi.remove(b) }.controlSize(.small) }
            }
        }
    }
}
