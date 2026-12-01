import EasyKit
import CoreMIDI
import Observation
import SwiftUI
import UR44Kit

/// Hardware controller support: any MIDI control-change (knob, fader, button) can be bound to a mixer
/// control by "learn": touch the control in the window, then move the hardware control.
@MainActor
@Observable
final class MIDIControl {
    struct Binding: Codable, Identifiable, Equatable {
        var id: String { "\(channel):\(cc)" }
        var channel: Int
        var cc: Int
        var param: String
        var index: Int
    }

    private(set) var bindings: [Binding] = []
    var learning = false
    /// Last control-change seen, for display while learning.
    private(set) var lastSeen = ""
    weak var model: MixerModel?

    @ObservationIgnored private var client = MIDIClientRef()
    @ObservationIgnored private var port = MIDIPortRef()

    init() {
        if let d = UserDefaults.standard.data(forKey: "midiBindings"), let b = try? JSONDecoder().decode([Binding].self, from: d) { bindings = b }
    }

    /// Listen on every public MIDI source (the UR44's hidden control port is not among them).
    func start() {
        guard client == 0 else { return }
        MIDIClientCreateWithBlock("EasyMacDSP controllers" as CFString, &client) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectSources() } }
        }
        MIDIInputPortCreateWithBlock(client, "controllers" as CFString, &port) { [weak self] list, _ in
            var events: [(Int, Int, Int)] = []
            for packet in list.unsafeSequence() {
                let n = Int(packet.pointee.length)
                let bytes = Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(packet).advanced(by: MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!), count: n))
                var i = 0
                while i + 2 < n {
                    if bytes[i] & 0xF0 == 0xB0 { events.append((Int(bytes[i] & 0x0F), Int(bytes[i + 1]), Int(bytes[i + 2]))); i += 3 }
                    else if bytes[i] & 0x80 != 0 { i += (bytes[i] & 0xF0 == 0xC0 || bytes[i] & 0xF0 == 0xD0) ? 2 : 3 }
                    else { i += 1 }
                }
            }
            guard !events.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { for e in events { self?.handle(channel: e.0, cc: e.1, value: e.2) } } }
        }
        connectSources()
    }

    private func connectSources() {
        for i in 0..<MIDIGetNumberOfSources() { MIDIPortConnectSource(port, MIDIGetSource(i), nil) }
    }

    private func handle(channel: Int, cc: Int, value: Int) {
        lastSeen = String(localized: "channel \(channel + 1), controller \(cc)")
        guard let model else { return }
        if learning, let t = model.lastTouched, let name = paramInfo[t.param.rawValue]?.name {
            bindings.removeAll { $0.channel == channel && $0.cc == cc }
            bindings.append(Binding(channel: channel, cc: cc, param: name, index: t.index))
            persist(); learning = false
            return
        }
        guard model.connection == .ready else { return }
        for b in bindings where b.channel == channel && b.cc == cc {
            if let p = Param.allCases.first(where: { paramInfo[$0.rawValue]?.name == b.param }) { model.setFromController(p, b.index, cc: value) }
        }
    }

    func remove(_ b: Binding) { bindings.removeAll { $0 == b }; persist() }
    private func persist() { if let d = try? JSONEncoder().encode(bindings) { UserDefaults.standard.set(d, forKey: "midiBindings") } }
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
                    Text("First move the control you want in the mixer window, then press Learn and move the knob, fader or button on your controller.")
                        .font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary)
                }
            }
            if !midi.lastSeen.isEmpty { Text("Last received: \(midi.lastSeen)").font(.system(size: 9.5 * s)).foregroundStyle(EasyTokens.inkSecondary) }
            ForEach(midi.bindings) { b in
                HStack {
                    Text("Ch \(b.channel + 1) · CC \(b.cc)  →  \(describe(b.param, b.index))").font(.system(size: 10.5 * s)).foregroundStyle(EasyTokens.ink)
                    Spacer()
                    Button("Remove") { midi.remove(b) }.controlSize(.small)
                }
            }
        }
    }
}
