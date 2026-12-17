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
                    if let state = Self.emptyState(for: model.connection) { EmptyStateView(state: state) { model.connect() } }
                    else { if !model.firmwareTested { firmwareNotice }; MixerSurface(); if showEditor { EditorPanel() } }
                }.padding(EasyTokens.space3).fixedSize().scaleEffect(zoom, anchor: .topLeading)
            }
        }
        .defaultScrollAnchor(.topLeading).frame(minWidth: 720, minHeight: 360).foregroundStyle(EasyTokens.ink)
        .background(EasyTokens.surfaceWindow.ignoresSafeArea()).toolbarBackgroundVisibility(.hidden, for: .windowToolbar).toolbar { header }
        .alert("Save Scene", isPresented: $showSaveScene) {
            TextField("Name", text: $newSceneName)
            Button("Save") { scenes.save(name: newSceneName, values: model.snapshot()); newSceneName = "" }; Button("Cancel", role: .cancel) {}
        } message: { Text("Stores the complete mixer, reverb and effect settings as a file on this Mac.") }
        .confirmationDialog("Recall “\(pendingRecall?.name ?? "")”?", isPresented: .of({ pendingRecall != nil }, { if !$0 { pendingRecall = nil } })) {
            Button("Recall Scene") { if let e = pendingRecall { model.recall(e.values) }; pendingRecall = nil }; Button("Cancel", role: .cancel) { pendingRecall = nil }
        } message: { Text("Levels, mutes, routing and effects change immediately. Phantom power is never changed by a scene.") }
    }

    @ToolbarContentBuilder private var header: some ToolbarContent {
        ToolbarItemGroup {
            Segments(options: ["MIX 1", "MIX 2"], selection: model.mix) { model.mix = $0 }
            Menu {
                if scenes.entries.isEmpty { Text("No saved scenes") }
                ForEach(scenes.entries) { e in Button(e.name) { pendingRecall = e } }; Divider()
                Button("Save Current as Scene…") { showSaveScene = true }
                if !scenes.entries.isEmpty { Menu("Delete Scene") { ForEach(scenes.entries) { e in Button(e.name, role: .destructive) { scenes.delete(e) } } } }
                Button("Show Scene Files in Finder") { scenes.reveal() }
            } label: { Text("Scenes") }
            status
            Button("Smaller interface", systemImage: "minus") { storedScale = max(0.75, storedScale - 0.25) }
            Button("Larger interface", systemImage: "plus") { storedScale = min(3, storedScale + 0.25) }
            Button(showEditor ? String(localized: "Hide editor") : String(localized: "Show editor")) { showEditor.toggle() }
            Button("Resync") { model.resync() }; Button("Setup…", systemImage: "gearshape") { openSettings() }
        }
    }
    private var status: StatusChip {
        switch model.connection {
        case .ready: StatusChip(model.firmware.isEmpty ? String(localized: "Connected") : String(localized: "Connected · \(model.firmware)"), state: .live)
        case .demo: StatusChip(String(localized: "Demo"), state: .warning); case .idle, .connecting: StatusChip(String(localized: "Connecting"))
        case .noDevice: StatusChip(String(localized: "No UR44"), state: .warning); case .unsupported: StatusChip(String(localized: "Unsupported device"), state: .warning)
        case .failed: StatusChip(String(localized: "Disconnected"), state: .danger)
        }
    }
    private var firmwareNotice: some View {
        Text("This UR44 reports firmware \(model.firmware), which EasyMacDSP has not been tested with (tested: \(UR44Device.testedFirmware.sorted().joined(separator: ", "))). Controls should work, but check what you change.")
            .font(EasyTokens.body).foregroundStyle(EasyTokens.ink).padding(EasyTokens.space2).frame(maxWidth: .infinity, alignment: .leading).mixerSurface(EasyTokens.surfaceCard)
    }
    struct EmptyState: Equatable {
        let text: String; var retry = false; var link: (title: String, url: URL)?
        static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.retry == b.retry && a.link?.title == b.link?.title && a.link?.url == b.link?.url }
    }
    static func emptyState(for connection: MixerModel.Connection) -> EmptyState? {
        switch connection {
        case .ready, .demo: nil
        case .idle, .connecting: EmptyState(text: String(localized: "Connecting to the UR44…"))
        case .noDevice: EmptyState(text: String(localized: "No UR44 connected. Plug in the UR44 and switch it on: EasyMacDSP connects on its own. It needs the Yamaha Steinberg USB Driver, and dspMixFx UR44 must not be running: only one editor can control the UR44 at a time."), link: (String(localized: "Download the Yamaha Steinberg USB Driver"), AppInfo.usbDriver))
        case .unsupported(let name): EmptyState(text: String(localized: "\(name) is not supported. EasyMacDSP works only with the original Steinberg UR44 and sends nothing to other models."))
        case .failed(let why): EmptyState(text: why, retry: true)
        }
    }
}

struct EmptyStateView: View {
    let state: ContentView.EmptyState; let retry: () -> Void
    var body: some View {
        VStack(spacing: EasyTokens.space3) {
            Text(state.text).font(EasyTokens.body).multilineTextAlignment(.center).frame(maxWidth: 500)
            if let link = state.link { Link(link.title, destination: link.url) }
            if state.retry { Button("Try again", action: retry) }
        }.frame(width: 680, height: 300).mixerSurface(EasyTokens.surfaceCard)
    }
}

private let stripWidth: CGFloat = 84, faderHeight: CGFloat = 178, busTopGap: CGFloat = 134

struct MixerSurface: View {
    @Environment(\.uiScale) private var s
    var body: some View {
        HStack(alignment: .top, spacing: 8 * s) {
            ForEach(0..<3, id: \.self) { pair in
                VStack(spacing: 4 * s) {
                    PairHeader(pair: pair); HStack(alignment: .top, spacing: 0) { InputStrip(ch: pair * 2); InputStrip(ch: pair * 2 + 1) }
                }.padding(6 * s).mixerSurface(EasyTokens.console)
            }
            DAWStrip().padding(6 * s).mixerSurface(EasyTokens.console); MasterSection().padding(6 * s).mixerSurface(EasyTokens.console)
        }
    }
}

struct PairHeader: View {
    @Environment(MixerModel.self) private var model
    let pair: Int
    var body: some View {
        let linked = model.isLinked(pair * 2)
        EasyKit.ToggleButton(linked ? String(localized: "Stereo") : String(localized: "Mono"), isOn: .of({ linked }, { model.setPairLinked(pair, $0) }))
            .help(linked ? String(localized: "Inputs \(pair * 2 + 1)/\(pair * 2 + 2) are a stereo pair. Click to unlink.") : String(localized: "Inputs \(pair * 2 + 1)/\(pair * 2 + 2) are independent. Click to link as stereo."))
    }
}

private struct SoloMuteRow: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let src: Source; var showSilencedHelp = false
    var body: some View {
        HStack(spacing: 3 * s) {
            LEDButton(label: "S", isOn: model.isSoloed(src), help: String(localized: "Solo in this mix")) { model.toggleSolo(src) }
            LEDButton(label: "M", isOn: model.isMuted(src), help: showSilencedHelp && model.isSilencedBySolo(src) ? String(localized: "Silent because another source is soloed") : String(localized: "Mute in this mix"), dimmed: model.isSilencedBySolo(src)) { model.toggleMute(src) }
        }
    }
}

private struct MeteredFader: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let meters: [Int]; let param: Param; var index = 0; var linked = false
    var body: some View {
        HStack(alignment: .bottom, spacing: 3 * s) {
            ForEach(meters, id: \.self) { ChannelMeter(index: $0) }
            HardwareFader(value: model.value(param, index)) { linked ? model.setLinked(param, index, $0) : model.set(param, index, $0) }
        }.frame(height: faderHeight * s)
    }
}

struct InputStrip: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let ch: Int
    var body: some View {
        let src = Source.input(ch), first = ch / 2 * 2 + 1, sel = model.selectedChannel == ch, strip = model.strip(for: ch), amp = model.hasGuitarAmp(ch)
        let badge = amp ? "AMP" : (strip.number > 0 ? "STRIP \(strip.number)" : "NO FX")
        VStack(spacing: 5 * s) {
            HStack(spacing: 3 * s) {
                if ch < 4 {
                    EasyKit.ToggleButton("48V", isOn: .of({ model.value(.haP48VOnf, ch / 2) == 1 }, { model.set(.haP48VOnf, ch / 2, $0 ? 1 : 0) }),
                                         hazardConfirmation: String(localized: "Enable phantom power for inputs \(first) and \(first + 1)? This can damage incompatible equipment.")).help("Phantom power for inputs \(first) and \(first + 1)")
                } else { Color.clear.frame(height: EasyTokens.controlHeight) }
            }
            HStack(spacing: 3 * s) {
                if ch < 4 { ParamToggle(label: "HPF", param: .chHpfOnf, index: ch, linked: true, help: String(localized: "High-pass filter (\(model.text(.chHpfFreq, ch)))")) }
                ParamToggle(label: "Ø", param: .chPhaseOnf, index: ch, help: String(localized: "Invert polarity"))
            }
            Text(badge).scaledFont(8, s, weight: .bold, rounded: true, color: strip.number > 0 || amp ? EasyTokens.ink : EasyTokens.inkSecondary)
                .frame(maxWidth: .infinity, minHeight: 13 * s).background(RoundedRectangle(cornerRadius: 3 * s).fill(EasyTokens.groove))
                .help(strip.number == 0 ? String(localized: "No insert effect") : strip.post ? String(localized: "Channel strip \(strip.number) inserted (monitor and recording)") : String(localized: "Channel strip \(strip.number) inserted (monitor only)"))
            FaderKnob(title: "REVERB", param: .chSendFxBusLevel, index: ch, linked: true)
            PanKnob(title: "PAN", param: model.panParam(src), index: ch)
            SoloMuteRow(src: src, showSilencedHelp: true)
            MeteredFader(meters: [ch], param: model.levelParam(src), index: ch, linked: true).opacity(model.isSilencedBySolo(src) || model.isMuted(src) ? 0.55 : 1)
            Button { model.selectedChannel = ch } label: {
                Text("IN \(ch + 1)").scaledFont(10, s, weight: .bold, rounded: true, color: sel ? EasyTokens.ink : EasyTokens.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: 17 * s).background(RoundedRectangle(cornerRadius: 4 * s, style: .continuous).fill(sel ? AnyShapeStyle(EasyTokens.surfaceTile) : AnyShapeStyle(Color.clear)))
            }.buttonStyle(.plain).help("Show this input's effects in the editor")
        }
        .padding(.horizontal, 3 * s).frame(width: stripWidth * s).padding(.vertical, EasyTokens.space1)
        .overlay(RoundedRectangle(cornerRadius: EasyTokens.radiusSm).strokeBorder(sel ? EasyTokens.accent : .clear, lineWidth: 1.5).allowsHitTesting(false))
    }
}

struct DAWStrip: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    var body: some View {
        VStack(spacing: 5 * s) {
            Text(model.mix == 0 ? "MIX 1 OUT" : "MIX 2 OUT").scaledFont(8, s, weight: .bold, rounded: true, color: EasyTokens.inkSecondary).frame(height: 15 * s)
                .help(model.mix == 0 ? "What apps play to the UR44's “Mix 1 L/R” output channels arrives here" as LocalizedStringKey : "What apps play to the UR44's “Mix 2 L/R” output channels arrives here")
            Color.clear.frame(height: busTopGap * s); PanKnob(title: "BALANCE", param: model.panParam(.daw)); SoloMuteRow(src: .daw)
            MeteredFader(meters: [6, 7], param: model.levelParam(.daw))
            Text("DAW").scaledFont(10, s, weight: .bold, rounded: true).frame(minHeight: 17 * s)
        }.frame(width: 72 * s)
    }
}

struct MasterSection: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    var body: some View {
        HStack(alignment: .top, spacing: 8 * s) {
            VStack(spacing: 5 * s) {
                Text("REV-X").scaledFont(8, s, weight: .bold, rounded: true, color: EasyTokens.inkSecondary).frame(height: 15 * s)
                VStack(spacing: 2 * s) { ForEach(Array(["HALL", "ROOM", "PLATE"].enumerated()), id: \.offset) { i, name in LEDButton(label: name, isOn: model.value(.fxRevType) == i, help: String(localized: "Reverb type")) { model.set(.fxRevType, 0, i) } } }
                ParamKnob(title: "TIME", param: .fxRevTime); Color.clear.frame(height: 2 * s)
                FaderKnob(title: "RETURN", param: model.revReturn); ParamToggle(label: "REV ON", param: model.revOn, help: String(localized: "Reverb return into this mix"))
                Spacer(minLength: 0)
            }.frame(width: 62 * s)
            VStack(spacing: 5 * s) {
                Text("MASTER").scaledFont(8, s, weight: .bold, rounded: true, color: EasyTokens.inkSecondary).frame(height: 15 * s)
                Color.clear.frame(height: busTopGap * s); PanKnob(title: "BALANCE", param: model.masterBal)
                ParamToggle(label: "MUTE", param: model.masterOn, activeWhen: 0, help: String(localized: "Mute this mix's output"))
                MeteredFader(meters: [8, 9], param: model.masterLevel)
                Text(model.mix == 0 ? "MIX 1" : "MIX 2").scaledFont(10, s, weight: .bold, rounded: true).frame(minHeight: 17 * s)
            }.frame(width: 72 * s)
        }
    }
}

struct SetupView: View {
    let updater: AppUpdater
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14 * s) {
                Text("Setup").scaledFont(15, s, weight: .bold, rounded: true)
                segRow(String(localized: "Loopback"), String(localized: "Mixes what the computer plays into the signal recorded from the UR44."), [String(localized: "Off"), String(localized: "On")], .patchLoopbackMode)
                segRow(String(localized: "Input 5/6 level"), nil, ["+4 dBu", "−10 dBV"], .haInputGain, index: 2)
                segRow(String(localized: "High-pass frequency"), String(localized: "Applies to every input with HPF switched on."), model.range(.chHpfFreq).map { parameterLabel(.chHpfFreq, $0) }, .chHpfFreq, all: true)
                segRow(String(localized: "Phones 2 source"), nil, ["MIX 1", "MIX 2"], .patchAuxPhoneOutput)
                segRow(String(localized: "Reverb sends taken from"), String(localized: "Which mix's input sends feed REV-X."), ["MIX 1", "MIX 2"], .patchFxSend)
                Divider(); VirtualDevicesSettings(); Divider(); ExtrasSettings(); Divider(); MIDISettings(); Divider()
                SectionLabel(String(localized: "Updates")); UpdateSettings(updater)
                HStack(spacing: 8 * s) { Button("About EasyMacDSP") { AboutWindow.show(AppInfo.about(model: model)) }; CopyDiagnosticsButton(fields: { [model] in AppInfo.diagnostics(model: model) }) }
                HStack {
                    Text(model.firmware.isEmpty ? "Sample rate \(model.text(.sysFsCode))" as LocalizedStringKey : "Sample rate \(model.text(.sysFsCode)) · firmware \(model.firmware)").scaledFont(10, s, color: EasyTokens.inkSecondary)
                    Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }.padding(20 * s)
        }.frame(width: 480 * s, height: 560).background(EasyTokens.surfaceWindow)
    }

    private func segRow(_ title: String, _ detail: String?, _ opts: [String], _ p: Param, index: Int = 0, all: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4 * s) {
            HStack { Text(title).scaledFont(12, s, weight: .medium); Spacer(); Segments(options: opts, selection: model.value(p, index)) { all ? model.setAllInstances(p, $0) : model.set(p, index, $0) } }
            if let detail { Text(detail).scaledFont(10, s, color: EasyTokens.inkSecondary) }
        }
    }
}
