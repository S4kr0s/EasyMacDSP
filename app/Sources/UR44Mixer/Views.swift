import EasyKit
import EasyUpdater
import SwiftUI
import UR44Kit

struct ContentView: View {
    @Environment(MixerModel.self) private var model
    @Environment(SceneStore.self) private var scenes
    @Environment(\.openSettings) private var openSettings
    @AppStorage("uiScale") private var storedScale = 1.5
    @AppStorage("showEditor") private var showEditor = true
    @State private var showSaveScene = false
    @State private var newSceneName = ""
    @State private var pendingRecall: SceneStore.Entry?

    var body: some View {
        let zoom = CGFloat(storedScale / 1.5)
        ScrollView([.horizontal, .vertical]) {
            ConsoleZoom(scale: zoom) {
                VStack(alignment: .leading, spacing: EasyTokens.space3) {
                    if let state = Self.emptyState(for: model.connection) {
                        EmptyStateView(state: state) { model.connect() }
                    } else {
                        if !model.firmwareTested { firmwareNotice }
                        MixerSurface()
                        if showEditor { EditorPanel() }
                    }
                }
                .padding(EasyTokens.space3)
                .fixedSize()
                .scaleEffect(zoom, anchor: .topLeading)
            }
        }
        .defaultScrollAnchor(.topLeading)
        .frame(minWidth: 720, minHeight: 360)
        .foregroundStyle(EasyTokens.ink)
        .background(EasyTokens.surfaceWindow.ignoresSafeArea())
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar { header }
        .alert("Save Scene", isPresented: $showSaveScene) {
            TextField("Name", text: $newSceneName)
            Button("Save") { scenes.save(name: newSceneName, values: model.snapshot()); newSceneName = "" }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Stores the complete mixer, reverb and effect settings as a file on this Mac.") }
        .confirmationDialog("Recall “\(pendingRecall?.name ?? "")”?", isPresented: Binding(get: { pendingRecall != nil }, set: { if !$0 { pendingRecall = nil } })) {
            Button("Recall Scene") { if let e = pendingRecall { model.recall(e.values) }; pendingRecall = nil }
            Button("Cancel", role: .cancel) { pendingRecall = nil }
        } message: { Text("Levels, mutes, routing and effects change immediately. Phantom power is never changed by a scene.") }
    }

    @ToolbarContentBuilder private var header: some ToolbarContent {
        ToolbarItemGroup {
            Segments(options: ["MIX 1", "MIX 2"], selection: model.mix) { model.mix = $0 }
            Menu {
                if scenes.entries.isEmpty { Text("No saved scenes") }
                ForEach(scenes.entries) { e in Button(e.name) { pendingRecall = e } }
                Divider()
                Button("Save Current as Scene…") { showSaveScene = true }
                if !scenes.entries.isEmpty {
                    Menu("Delete Scene") { ForEach(scenes.entries) { e in Button(e.name, role: .destructive) { scenes.delete(e) } } }
                }
                Button("Show Scene Files in Finder") { scenes.reveal() }
            } label: { Text("Scenes") }
            status
            Button("Smaller interface", systemImage: "minus") { storedScale = max(0.75, storedScale - 0.25) }
            Button("Larger interface", systemImage: "plus") { storedScale = min(3, storedScale + 0.25) }
            Button(showEditor ? String(localized: "Hide editor") : String(localized: "Show editor")) { showEditor.toggle() }
            Button("Resync") { model.resync() }
            Button("Setup…", systemImage: "gearshape") { openSettings() }
        }
    }

    private var status: StatusChip {
        switch model.connection {
        case .ready: StatusChip(model.firmware.isEmpty ? String(localized: "Connected") : String(localized: "Connected · \(model.firmware)"), state: .live)
        case .demo: StatusChip(String(localized: "Demo"), state: .warning)
        case .idle, .connecting: StatusChip(String(localized: "Connecting"))
        case .noDevice: StatusChip(String(localized: "No UR44"), state: .warning)
        case .unsupported: StatusChip(String(localized: "Unsupported device"), state: .warning)
        case .failed: StatusChip(String(localized: "Disconnected"), state: .danger)
        }
    }

    private var firmwareNotice: some View {
        Text("This UR44 reports firmware \(model.firmware), which EasyMacDSP has not been tested with (tested: \(UR44Device.testedFirmware.sorted().joined(separator: ", "))). Controls should work, but check what you change.")
            .font(EasyTokens.body).foregroundStyle(EasyTokens.ink)
            .padding(EasyTokens.space2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mixerSurface(EasyTokens.surfaceCard)
    }

    /// What the window shows instead of the mixer while there is no ready UR44 (nil: the mixer).
    struct EmptyState: Equatable {
        let text: String
        var retry = false
        var link: (title: String, url: URL)?
        static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.retry == b.retry && a.link?.title == b.link?.title && a.link?.url == b.link?.url }
    }

    static func emptyState(for connection: MixerModel.Connection) -> EmptyState? {
        switch connection {
        case .ready, .demo: return nil
        case .idle, .connecting: return EmptyState(text: String(localized: "Connecting to the UR44…"))
        case .noDevice:
            return EmptyState(text: String(localized: "No UR44 connected. Plug in the UR44 and switch it on: EasyMacDSP connects on its own. It needs the Yamaha Steinberg USB Driver, and dspMixFx UR44 must not be running: only one editor can control the UR44 at a time."),
                              link: (String(localized: "Download the Yamaha Steinberg USB Driver"), AppInfo.usbDriver))
        case .unsupported(let name):
            return EmptyState(text: String(localized: "\(name) is not supported. EasyMacDSP works only with the original Steinberg UR44 and sends nothing to other models."))
        case .failed(let why): return EmptyState(text: why, retry: true)
        }
    }

}

/// The message shown instead of the mixer (no device, connecting, failed), with its link and Try again button.
struct EmptyStateView: View {
    let state: ContentView.EmptyState
    let retry: () -> Void

    var body: some View {
        VStack(spacing: EasyTokens.space3) {
            Text(state.text).font(EasyTokens.body).multilineTextAlignment(.center).frame(maxWidth: 500)
            if let link = state.link { Link(link.title, destination: link.url) }
            if state.retry { Button("Try again", action: retry) }
        }
        .frame(width: 680, height: 300)
        .mixerSurface(EasyTokens.surfaceCard)
    }
}

// MARK: - Mixer surface

private let stripWidth: CGFloat = 84
private let faderHeight: CGFloat = 178
/// Space the input strips use for preamp buttons, insert badge and the reverb knob, so bus strips line up.
private let busTopGap: CGFloat = 134

struct MixerSurface: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s

    var body: some View {
        HStack(alignment: .top, spacing: 8 * s) {
            ForEach(0..<3, id: \.self) { pair in
                VStack(spacing: 4 * s) {
                    PairHeader(pair: pair)
                    HStack(alignment: .top, spacing: 0) { InputStrip(ch: pair * 2); InputStrip(ch: pair * 2 + 1) }
                }
                .padding(6 * s)
                .mixerSurface(EasyTokens.console)
            }
            DAWStrip().padding(6 * s).mixerSurface(EasyTokens.console)
            MasterSection().padding(6 * s).mixerSurface(EasyTokens.console)
        }
    }
}

struct PairHeader: View {
    @Environment(MixerModel.self) private var model
    let pair: Int
    var body: some View {
        let linked = model.isLinked(pair * 2)
        EasyKit.ToggleButton(linked ? String(localized: "Stereo") : String(localized: "Mono"), isOn: Binding(
            get: { linked }, set: { model.setPairLinked(pair, $0) }))
        .help(linked ? String(localized: "Inputs \(pair * 2 + 1)/\(pair * 2 + 2) are a stereo pair. Click to unlink.") : String(localized: "Inputs \(pair * 2 + 1)/\(pair * 2 + 2) are independent. Click to link as stereo."))
    }
}

struct InputStrip: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let ch: Int

    var body: some View {
        let src = Source.input(ch)
        VStack(spacing: 5 * s) {
            // preamp
            HStack(spacing: 3 * s) {
                if ch < 4 {
                    let first = ch / 2 * 2 + 1
                    EasyKit.ToggleButton("48V", isOn: Binding(
                        get: { model.value(.haP48VOnf, ch / 2) == 1 },
                        set: { model.set(.haP48VOnf, ch / 2, $0 ? 1 : 0) }),
                        hazardConfirmation: String(localized: "Enable phantom power for inputs \(first) and \(first + 1)? This can damage incompatible equipment."))
                        .help("Phantom power for inputs \(first) and \(first + 1)")
                } else {
                    Color.clear.frame(height: EasyTokens.controlHeight)
                }
            }
            HStack(spacing: 3 * s) {
                if ch < 4 {
                    LEDButton(label: "HPF", isOn: model.value(.chHpfOnf, ch) == 1, help: String(localized: "High-pass filter (\(model.text(.chHpfFreq, ch)))")) {
                        model.setLinked(.chHpfOnf, ch, 1 - model.value(.chHpfOnf, ch))
                    }
                }
                LEDButton(label: "Ø", isOn: model.value(.chPhaseOnf, ch) == 1, help: String(localized: "Invert polarity")) {
                    model.set(.chPhaseOnf, ch, 1 - model.value(.chPhaseOnf, ch))
                }
            }
            insertBadge
            ParameterKnob(value: model.value(.chSendFxBusLevel, ch), range: 0...127, resetTo: 0,
                 title: "REVERB", text: gainLabel(model.value(.chSendFxBusLevel, ch))) { model.setLinked(.chSendFxBusLevel, ch, $0) }
            ParameterKnob(value: model.value(model.panParam(src), ch), range: -16...16, bipolar: true, resetTo: 0,
                 title: "PAN", text: panLabel(model.value(model.panParam(src), ch))) { model.set(model.panParam(src), ch, $0) }
            HStack(spacing: 3 * s) {
                LEDButton(label: "S", isOn: model.isSoloed(src), help: String(localized: "Solo in this mix")) { model.toggleSolo(src) }
                LEDButton(label: "M", isOn: model.isMuted(src), help: model.isSilencedBySolo(src) ? String(localized: "Silent because another source is soloed") : String(localized: "Mute in this mix"),
                          dimmed: model.isSilencedBySolo(src)) { model.toggleMute(src) }
            }
            HStack(alignment: .bottom, spacing: 3 * s) {
                let m = model.meter(ch)
                ChannelMeter(reading: m)
                HardwareFader(value: model.value(model.levelParam(src), ch)) { model.setLinked(model.levelParam(src), ch, $0) }
            }
            .frame(height: faderHeight * s)
            .opacity(model.isSilencedBySolo(src) || model.isMuted(src) ? 0.55 : 1)

            Button { model.selectedChannel = ch } label: {
                Text("IN \(ch + 1)").font(.system(size: 10 * s, weight: .bold, design: .rounded))
                    .foregroundStyle(model.selectedChannel == ch ? EasyTokens.ink : EasyTokens.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: 17 * s)
                    .background(RoundedRectangle(cornerRadius: 4 * s, style: .continuous).fill(model.selectedChannel == ch ? AnyShapeStyle(EasyTokens.surfaceTile) : AnyShapeStyle(Color.clear)))
            }
            .buttonStyle(.plain).help("Show this input's effects in the editor")
        }
        .padding(.horizontal, 3 * s)
        .frame(width: stripWidth * s)
        .padding(.vertical, EasyTokens.space1)
        .overlay(RoundedRectangle(cornerRadius: EasyTokens.radiusSm)
            .strokeBorder(model.selectedChannel == ch ? EasyTokens.accent : .clear, lineWidth: 1.5)
            .allowsHitTesting(false))
    }

    private var insertBadge: some View {
        let strip = model.strip(for: ch), amp = model.hasGuitarAmp(ch)
        let label = amp ? "AMP" : (strip.number > 0 ? "STRIP \(strip.number)" : "NO FX")
        return Text(label).font(.system(size: 8 * s, weight: .bold, design: .rounded))
            .foregroundStyle(strip.number > 0 || amp ? EasyTokens.ink : EasyTokens.inkSecondary)
            .frame(maxWidth: .infinity, minHeight: 13 * s)
            .background(RoundedRectangle(cornerRadius: 3 * s).fill(EasyTokens.groove))
            .help(strip.number == 0 ? String(localized: "No insert effect") : strip.post ? String(localized: "Channel strip \(strip.number) inserted (monitor and recording)") : String(localized: "Channel strip \(strip.number) inserted (monitor only)"))
    }
}

struct DAWStrip: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s

    var body: some View {
        VStack(spacing: 5 * s) {
            Text(model.mix == 0 ? "MIX 1 OUT" : "MIX 2 OUT").font(.system(size: 8 * s, weight: .bold, design: .rounded)).foregroundStyle(EasyTokens.inkSecondary).frame(height: 15 * s)
                .help(model.mix == 0 ? "What apps play to the UR44's “Mix 1 L/R” output channels arrives here" as LocalizedStringKey : "What apps play to the UR44's “Mix 2 L/R” output channels arrives here")
            Color.clear.frame(height: busTopGap * s)
            ParameterKnob(value: model.value(model.panParam(.daw)), range: -16...16, bipolar: true, resetTo: 0,
                 title: "BALANCE", text: panLabel(model.value(model.panParam(.daw)))) { model.set(model.panParam(.daw), 0, $0) }
            HStack(spacing: 3 * s) {
                LEDButton(label: "S", isOn: model.isSoloed(.daw), help: String(localized: "Solo in this mix")) { model.toggleSolo(.daw) }
                LEDButton(label: "M", isOn: model.isMuted(.daw), help: String(localized: "Mute in this mix"), dimmed: model.isSilencedBySolo(.daw)) { model.toggleMute(.daw) }
            }
            HStack(alignment: .bottom, spacing: 3 * s) {
                let l = model.meter(6), r = model.meter(7)
                ChannelMeter(reading: l)
                ChannelMeter(reading: r)
                HardwareFader(value: model.value(model.levelParam(.daw))) { model.set(model.levelParam(.daw), 0, $0) }
            }
            .frame(height: faderHeight * s)

            Text("DAW").font(.system(size: 10 * s, weight: .bold, design: .rounded)).foregroundStyle(EasyTokens.ink).frame(minHeight: 17 * s)
        }
        .frame(width: 72 * s)
    }
}

struct MasterSection: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s

    var body: some View {
        HStack(alignment: .top, spacing: 8 * s) {
            // reverb return
            VStack(spacing: 5 * s) {
                Text("REV-X").font(.system(size: 8 * s, weight: .bold, design: .rounded)).foregroundStyle(EasyTokens.inkSecondary).frame(height: 15 * s)
                VStack(spacing: 2 * s) {
                    ForEach(Array(["HALL", "ROOM", "PLATE"].enumerated()), id: \.offset) { i, name in
                        LEDButton(label: name, isOn: model.value(.fxRevType) == i, help: String(localized: "Reverb type")) { model.set(.fxRevType, 0, i) }
                    }
                }
                ParameterKnob(value: model.value(.fxRevTime), range: model.range(.fxRevTime), resetTo: 23,
                     title: "TIME", text: model.text(.fxRevTime)) { model.set(.fxRevTime, 0, $0) }
                Color.clear.frame(height: 2 * s)
                ParameterKnob(value: model.value(model.revReturn), range: 0...127, resetTo: 0,
                     title: "RETURN", text: gainLabel(model.value(model.revReturn))) { model.set(model.revReturn, 0, $0) }
                LEDButton(label: "REV ON", isOn: model.value(model.revOn) == 1, help: String(localized: "Reverb return into this mix")) {
                    model.set(model.revOn, 0, 1 - model.value(model.revOn))
                }
                Spacer(minLength: 0)
            }
            .frame(width: 62 * s)
            // master
            VStack(spacing: 5 * s) {
                Text("MASTER").font(.system(size: 8 * s, weight: .bold, design: .rounded)).foregroundStyle(EasyTokens.inkSecondary).frame(height: 15 * s)
                Color.clear.frame(height: busTopGap * s)
                ParameterKnob(value: model.value(model.masterBal), range: -16...16, bipolar: true, resetTo: 0,
                     title: "BALANCE", text: panLabel(model.value(model.masterBal))) { model.set(model.masterBal, 0, $0) }
                LEDButton(label: "MUTE", isOn: model.value(model.masterOn) == 0, help: String(localized: "Mute this mix's output")) {
                    model.set(model.masterOn, 0, 1 - model.value(model.masterOn))
                }
                HStack(alignment: .bottom, spacing: 3 * s) {
                    let l = model.meter(8), r = model.meter(9)
                    ChannelMeter(reading: l)
                    ChannelMeter(reading: r)
                    HardwareFader(value: model.value(model.masterLevel)) { model.set(model.masterLevel, 0, $0) }
                }
                .frame(height: faderHeight * s)

                Text(model.mix == 0 ? "MIX 1" : "MIX 2").font(.system(size: 10 * s, weight: .bold, design: .rounded)).foregroundStyle(EasyTokens.ink).frame(minHeight: 17 * s)
            }
            .frame(width: 72 * s)
        }
    }
}

// MARK: - Setup

struct SetupView: View {
    let updater: AppUpdater
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14 * s) {
                Text("Setup").font(.system(size: 15 * s, weight: .bold, design: .rounded)).foregroundStyle(EasyTokens.ink)
                row(String(localized: "Loopback"), detail: String(localized: "Mixes what the computer plays into the signal recorded from the UR44.")) {
                    Segments(options: [String(localized: "Off"), String(localized: "On")], selection: model.value(.patchLoopbackMode)) { model.set(.patchLoopbackMode, 0, $0) }
                }
                row(String(localized: "Input 5/6 level"), detail: nil) {
                    Segments(options: ["+4 dBu", "−10 dBV"], selection: model.value(.haInputGain, 2)) { model.set(.haInputGain, 2, $0) }
                }
                row(String(localized: "High-pass frequency"), detail: String(localized: "Applies to every input with HPF switched on.")) {
                    Segments(options: model.range(.chHpfFreq).map { parameterLabel(.chHpfFreq, $0) }, selection: model.value(.chHpfFreq, 0)) { model.setAllInstances(.chHpfFreq, $0) }
                }
                row(String(localized: "Phones 2 source"), detail: nil) {
                    Segments(options: ["MIX 1", "MIX 2"], selection: model.value(.patchAuxPhoneOutput)) { model.set(.patchAuxPhoneOutput, 0, $0) }
                }
                row(String(localized: "Reverb sends taken from"), detail: String(localized: "Which mix's input sends feed REV-X.")) {
                    Segments(options: ["MIX 1", "MIX 2"], selection: model.value(.patchFxSend)) { model.set(.patchFxSend, 0, $0) }
                }
                Divider()
                VirtualDevicesSettings()
                Divider()
                ExtrasSettings()
                Divider()
                MIDISettings()
                Divider()
                SectionLabel(String(localized: "Updates"))
                UpdateSettings(updater)
                HStack(spacing: 8 * s) {
                    Button("About EasyMacDSP") { AboutWindow.show(AppInfo.about(model: model)) }
                    CopyDiagnosticsButton(fields: { [model] in AppInfo.diagnostics(model: model) })
                }
                HStack {
                    Text(model.firmware.isEmpty ? "Sample rate \(model.text(.sysFsCode))" as LocalizedStringKey : "Sample rate \(model.text(.sysFsCode)) · firmware \(model.firmware)").font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary)
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20 * s)
        }
        .frame(width: 480 * s, height: 560)
        .background(EasyTokens.surfaceWindow)
    }

    private func row(_ title: String, detail: String?, @ViewBuilder control: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4 * s) {
            HStack {
                Text(title).font(.system(size: 12 * s, weight: .medium)).foregroundStyle(EasyTokens.ink)
                Spacer()
                control()
            }
            if let detail { Text(detail).font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary) }
        }
    }
}
