import EasyKit
import SwiftUI
import UR44Kit

struct EditorPanel: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    @AppStorage("editorTab") private var tab = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 8 * s) {
            HStack(spacing: 10 * s) {
                Segments(options: [String(localized: "Channel Strip"), String(localized: "Guitar Amp"), String(localized: "Reverb"), String(localized: "Apps"), String(localized: "Stream"), String(localized: "Routing")], selection: tab) { tab = $0 }
                if tab < 2 { Text("Input \(model.selectedChannel + 1)").scaledFont(11, s, weight: .semibold, rounded: true); Text("click an input's name to edit it").scaledFont(9.5, s, color: EasyTokens.inkSecondary) }
                Spacer()
            }
            Group {
                switch tab {
                case 0: ChannelStripEditor(ch: model.selectedChannel); case 1: GuitarAmpEditor(ch: model.selectedChannel)
                case 2: ReverbEditor(); case 3: AppsPanel(); case 4: StreamPanel(); default: RoutingOverview()
                }
            }.frame(maxWidth: .infinity, minHeight: 150 * s, alignment: .topLeading)
        }.padding(10 * s).frame(maxWidth: .infinity).mixerSurface(tab <= 2 || tab == 4 ? EasyTokens.console : EasyTokens.surfaceCard)
    }
}

struct ChannelStripEditor: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let ch: Int
    private static let comp: [(String, Param)] = [("ATTACK", .fxCompAttack), ("RELEASE", .fxCompRelease), ("RATIO", .fxCompRatio)]
    private static let sc: [(String, Param)] = [("SC FREQ", .fxCompScFreq), ("SC GAIN", .fxCompScGain), ("SC Q", .fxCompScQual)]
    private static let eqF: [(String, Param)] = [("LOW F", .fxEqLsvFreq), ("MID F", .fxEqMidFreq), ("HIGH F", .fxEqHsvFreq), ("MID Q", .fxEqMidQual)]
    private static let eqG: [(String, Param)] = [("LOW G", .fxEqLsvGain), ("MID G", .fxEqMidGain), ("HIGH G", .fxEqHsvGain)]

    var body: some View {
        let ins = model.strip(for: ch), n = ins.number
        HStack(alignment: .top, spacing: 14 * s) {
            EditorGroup(String(localized: "Insert")) {
                LEDButton(label: n > 0 ? String(localized: "STRIP \(n) ON") : String(localized: "OFF"), isOn: n > 0, help: String(localized: "Insert a channel strip on this input (the UR44 has four)")) { model.setStrip(ch, inserted: n == 0, post: ins.post) }
                if n > 0 {
                    Segments(options: ["MON", "MON+REC"], selection: ins.post ? 1 : 0) { model.setStrip(ch, inserted: true, post: $0 == 1) }.help("Insert position. The labels are this app's reading of the two positions the device offers; check with a test recording.")
                    ParamToggle(label: "COMP", param: .fxCompBypass, strip: n, activeWhen: 0, help: String(localized: "Compressor on/off"))
                    ParamToggle(label: "EQ", param: .fxEqBypass, strip: n, activeWhen: 0, help: String(localized: "Equalizer on/off"))
                }
            }.frame(width: 124 * s)
            if n > 0 {
                EditorGroup(String(localized: "Sweet spot")) {
                    HStack(spacing: 6 * s) {
                        ParameterKnob(value: model.value(.fxMorphValue, n - 1), range: model.range(.fxMorphValue), resetTo: 0, title: "MORPH", text: (Double(model.value(.fxMorphValue, n - 1)) / 120 * 8 + 1).formatted(.number.locale(MetricFormat.appLocale).precision(.fractionLength(1)))) { model.setMorph(strip: n, $0) }
                        ParamKnob(title: "DRIVE", param: .fxCompDrive, strip: n); ParamKnob(title: "TOTAL GAIN", param: .fxEqPeqGain, strip: n, bipolar: true)
                    }
                }
                EditorGroup(String(localized: "Compressor")) {
                    HStack(spacing: 4 * s) {
                        KnobRow(items: Self.comp, strip: n)
                        VStack(spacing: 3 * s) { Segments(options: [String(localized: "Soft"), String(localized: "Mid"), String(localized: "Hard")], selection: model.value(.fxCompKnee, n - 1)) { model.setFx(.fxCompKnee, strip: n, $0) }; Text("KNEE").scaledFont(8, s, weight: .semibold, rounded: true, color: EasyTokens.inkSecondary) }
                    }
                    KnobRow(items: Self.sc, strip: n, bipolar: [.fxCompScGain])
                }
                EditorGroup(String(localized: "Equalizer")) {
                    HStack(alignment: .top, spacing: 8 * s) {
                        EQCurve(strip: n).frame(width: 190 * s, height: 118 * s)
                        VStack(spacing: 4 * s) { KnobRow(items: Self.eqF, strip: n); HStack(spacing: 4 * s) { KnobRow(items: Self.eqG, strip: n, bipolar: [.fxEqLsvGain, .fxEqMidGain, .fxEqHsvGain]); Color.clear.frame(width: 42 * s, height: 1) } }
                    }
                }
            } else { Text("No channel strip on input \(ch + 1). Switch it on to get a compressor and a 3-band EQ for this input.").scaledFont(11, s, color: EasyTokens.inkSecondary).frame(maxWidth: 320 * s, alignment: .leading) }
        }
    }
}

struct EQCurve: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let strip: Int
    private struct Biquad {
        let b0, b1, b2, a0, a1, a2: Double
        init(_ type: Int, _ f0: Double, _ gain: Double, _ q: Double) {
            let A = pow(10, gain / 40), w0 = 2 * Double.pi * f0 / 48000, cw = cos(w0), sw = sin(w0)
            if type == 1 { let a = sw / (2 * max(0.1, q)); (b0, b1, b2, a0, a1, a2) = (1 + a * A, -2 * cw, 1 - a * A, 1 + a / A, -2 * cw, 1 - a / A) }
            else {
                let k = sqrt(2 * A) * sw, sg = type == 0 ? 1.0 : -1.0
                (b0, b1, b2) = (A * ((A + 1) - sg * (A - 1) * cw + k), sg * 2 * A * ((A - 1) - sg * (A + 1) * cw), A * ((A + 1) - sg * (A - 1) * cw - k))
                (a0, a1, a2) = ((A + 1) + sg * (A - 1) * cw + k, -sg * 2 * ((A - 1) + sg * (A + 1) * cw), (A + 1) + sg * (A - 1) * cw - k)
            }
        }
        func dB(_ c1: Double, _ c2: Double, _ s1: Double, _ s2: Double) -> Double {
            let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2), dr = a0 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
            return 10 * log10(max(1e-12, (nr * nr + ni * ni) / (dr * dr + di * di)))
        }
    }
    private func num(_ p: Param) -> Double { displayNumber(p.rawValue, model.value(p, strip - 1)) ?? 0 }

    var body: some View {
        let bypass = model.value(.fxEqBypass, strip - 1) == 1
        let bands = [(0, num(.fxEqLsvFreq), num(.fxEqLsvGain), 0.7), (1, num(.fxEqMidFreq), num(.fxEqMidGain), num(.fxEqMidQual)), (2, num(.fxEqHsvFreq), num(.fxEqHsvGain), 0.7)]
        let filters = bands.compactMap { $0.1 > 0 ? Biquad($0.0, $0.1, $0.2, $0.3) : nil }
        Canvas { ctx, size in
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6 * s), with: .color(EasyTokens.readout))
            let x: (Double) -> CGFloat = { CGFloat(log10($0 / 20) / 3) * size.width }, y: (Double) -> CGFloat = { size.height / 2 - CGFloat($0 / 18) * (size.height / 2 - 4 * s) }
            for f in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] { ctx.stroke(Path { p in p.move(to: CGPoint(x: x(f), y: 0)); p.addLine(to: CGPoint(x: x(f), y: size.height)) }, with: .color(.white.opacity(f == 100 || f == 1000 || f == 10000 ? 0.16 : 0.07)), lineWidth: 0.6) }
            for db in [-12.0, -6, 0, 6, 12] { ctx.stroke(Path { p in p.move(to: CGPoint(x: 0, y: y(db))); p.addLine(to: CGPoint(x: size.width, y: y(db))) }, with: .color(.white.opacity(db == 0 ? 0.3 : 0.08)), lineWidth: 0.6) }
            var curve = Path(); let steps = max(2, Int(size.width))
            for i in 0...steps {
                let w = 2 * Double.pi * (20 * pow(1000, Double(i) / Double(steps))) / 48000, c1 = cos(w), s1 = sin(w)
                let pt = CGPoint(x: CGFloat(i) / CGFloat(steps) * size.width, y: y(max(-18, min(18, filters.reduce(0.0) { $0 + $1.dB(c1, c1 * c1 - s1 * s1, s1, 2 * s1 * c1) }))))
                if i == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
            }
            var fill = curve; fill.addLine(to: CGPoint(x: size.width, y: y(0))); fill.addLine(to: CGPoint(x: 0, y: y(0))); fill.closeSubpath()
            let color = bypass ? Color.white.opacity(0.35) : EasyTokens.series4; ctx.fill(fill, with: .color(color.opacity(0.18)))
            var glow = ctx; glow.addFilter(.shadow(color: color.opacity(0.8), radius: 3 * s)); glow.stroke(curve, with: .color(color), style: StrokeStyle(lineWidth: 1.6 * s, lineJoin: .round))
            for (i, c) in [EasyTokens.series1, EasyTokens.series2, EasyTokens.series3].enumerated() where bands[i].1 > 0 {
                let p = CGPoint(x: x(bands[i].1), y: y(bands[i].2)); ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3 * s, y: p.y - 3 * s, width: 6 * s, height: 6 * s)), with: .color(c))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6 * s)).overlay(RoundedRectangle(cornerRadius: 6 * s).strokeBorder(.white.opacity(0.15), lineWidth: 0.8))
        .help("Approximate EQ response computed by this app from the band settings").accessibilityLabel("Equalizer curve")
    }
}

struct GuitarAmpEditor: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let ch: Int
    private static let layout: [[(String, Param)]] = [
        [("VOLUME", .gtrFxCleanVolume), ("DISTORTION", .gtrFxCleanDistortion), ("BLEND", .gtrFxCleanBlend), ("BASS", .gtrFxCleanBass), ("MIDDLE", .gtrFxCleanMiddle), ("TREBLE", .gtrFxCleanTreble), ("HI TREBLE", .gtrFxCleanHiTreble), ("VIB SPEED", .gtrFxCleanVibSpeed), ("VIB DEPTH", .gtrFxCleanVibDepth), ("OUTPUT", .gtrFxCleanOutput)],
        [("GAIN", .gtrFxCrunchVolume), ("BASS", .gtrFxCrunchBass), ("MIDDLE", .gtrFxCrunchMiddle), ("TREBLE", .gtrFxCrunchTreble), ("PRESENCE", .gtrFxCrunchPresence), ("OUTPUT", .gtrFxCrunchOutput)],
        [("GAIN", .gtrFxLeadPreAmp), ("MASTER", .gtrFxLeadMaster), ("BASS", .gtrFxLeadBass), ("MIDDLE", .gtrFxLeadMiddle), ("TREBLE", .gtrFxLeadTreble), ("PRESENCE", .gtrFxLeadPresence), ("OUTPUT", .gtrFxLeadOutput)],
        [("GAIN", .gtrFxDriveGain), ("MASTER", .gtrFxDriveMaster), ("BASS", .gtrFxDriveBass), ("MIDDLE", .gtrFxDriveMiddle), ("TREBLE", .gtrFxDriveTreble), ("PRESENCE", .gtrFxDrivePresence), ("OUTPUT", .gtrFxDriveOutput)],
    ]
    private static let choiceParams: [[Param]] = [
        [.gtrFxCleanSpType, .gtrFxCleanSpAir, .gtrFxCleanMicPosition, .gtrFxCleanChorus], [.gtrFxCrunchSpType, .gtrFxCrunchSpAir, .gtrFxCrunchMicPosition, .gtrFxCrunchType],
        [.gtrFxLeadSpType, .gtrFxLeadSpAir, .gtrFxLeadMicPosition, .gtrFxLeadSensitivity], [.gtrFxDriveSpType, .gtrFxDriveSpAir, .gtrFxDriveMicPosition, .gtrFxDriveType],
    ]
    private static let fourthChoice = ["CHORUS / VIBRATO", "VOICING", "GAIN RANGE", "AMP TYPE"]

    var body: some View {
        let type = min(3, max(0, model.value(.gtrFxType))), titles = ["SPEAKER", "SPEAKER AIR", "MIC POSITION", Self.fourthChoice[type]]
        let names = [String(localized: "Clean", comment: "amp type"), String(localized: "Crunch", comment: "amp type"), String(localized: "Lead", comment: "amp type"), String(localized: "Drive", comment: "amp type")]
        HStack(alignment: .top, spacing: 14 * s) {
            EditorGroup(String(localized: "Amp")) {
                Segments(options: names, selection: type) { model.set(.gtrFxType, 0, $0) }
                ParamToggle(label: model.value(.gtrFxBypass) == 0 ? String(localized: "AMP ACTIVE") : String(localized: "BYPASSED"), param: .gtrFxBypass, activeWhen: 0, help: String(localized: "Bypass the amp model"))
                LEDButton(label: model.hasGuitarAmp(ch) ? String(localized: "ON INPUT \(ch + 1)") : String(localized: "PUT ON INPUT \(ch + 1)"), isOn: model.hasGuitarAmp(ch), help: String(localized: "The UR44 has one guitar amp; it can sit on one mono input"), dimmed: model.isLinked(ch)) { if !model.isLinked(ch) { model.setGuitarAmp(ch, inserted: !model.hasGuitarAmp(ch)) } }
                if model.isLinked(ch) { Text("Input \(ch + 1) is part of a stereo pair. Unlink the pair (click STEREO above the strips) to use the amp on it.").scaledFont(9.5, s, color: EasyTokens.inkSecondary).frame(width: 190 * s, alignment: .leading) }
            }
            EditorGroup(names[type]) {
                KnobRow(items: Self.layout[type])
                HStack(spacing: 10 * s) {
                    ForEach(0..<4, id: \.self) { i in
                        let p = Self.choiceParams[type][i]
                        VStack(alignment: .leading, spacing: 3 * s) {
                            Text(titles[i]).scaledFont(8, s, weight: .semibold, rounded: true, color: EasyTokens.inkSecondary)
                            PillMenu(label: Text(model.text(p)), minWidth: 70) { ForEach(Array(model.range(p)), id: \.self) { v in Button(parameterLabel(p, v)) { model.set(p, 0, v) } } }
                        }
                    }
                }
            }
        }
    }
}

struct ReverbEditor: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    private static let space: [(String, Param)] = [("TIME", .fxRevTime), ("INIT DELAY", .fxRevIniDly), ("DECAY", .fxRevDecay), ("ROOM SIZE", .fxRevRoomSize), ("DIFFUSION", .fxRevDiff)]
    private static let tone: [(String, Param)] = [("HPF", .fxRevHpf), ("LPF", .fxRevLpf), ("HIGH RATIO", .fxRevHighRatio), ("LOW RATIO", .fxRevLowRatio), ("LOW FREQ", .fxRevLowFreq)]
    var body: some View {
        HStack(alignment: .top, spacing: 14 * s) {
            EditorGroup("REV-X") {
                Segments(options: [String(localized: "Hall", comment: "REV-X type"), String(localized: "Room", comment: "REV-X type"), String(localized: "Plate", comment: "REV-X type")], selection: model.value(.fxRevType)) { model.set(.fxRevType, 0, $0) }
                ParamToggle(label: model.value(.fxRevBypass) == 0 ? String(localized: "REVERB ACTIVE") : String(localized: "BYPASSED"), param: .fxRevBypass, activeWhen: 0, help: String(localized: "Bypass the reverb"))
            }
            EditorGroup(String(localized: "Space")) { KnobRow(items: Self.space) }
            EditorGroup(String(localized: "Tone")) { KnobRow(items: Self.tone) }
            EditorGroup(String(localized: "Returns")) { HStack(spacing: 4 * s) { FaderKnob(title: "TO MIX 1", param: .fxRevBus1Level); FaderKnob(title: "TO MIX 2", param: .fxRevBus2Level) } }
        }
    }
}

struct AppsPanel: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.uiScale) private var s
    var body: some View {
        VStack(alignment: .leading, spacing: 6 * s) {
            HStack {
                Text("Send an app to a different mix, or just give it its own volume. macOS asks once for permission to capture system audio; without it a routed app stays silent.").scaledFont(9.5, s, color: EasyTokens.inkSecondary).frame(maxWidth: 520 * s, alignment: .leading)
                Spacer(); Button("Reset app routes") { router.apps.forEach { router.setDestination($0.id, .system) }; router.stopAll() }.frame(width: 150 * s)
            }
            if router.apps.isEmpty { Text("No app is using audio right now. Apps appear here once they play something.").scaledFont(11, s, color: EasyTokens.inkSecondary) }
            ScrollView { VStack(spacing: 4 * s) { ForEach(router.apps) { app in
                let r = router.route(for: app.id), routed = r.destination != .system
                HStack(spacing: 8 * s) {
                    if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 20 * s, height: 20 * s) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(app.name).scaledFont(11, s, weight: .medium).lineLimit(1)
                        if let e = router.errors[app.id] { Text(e).scaledFont(8.5, s, color: EasyTokens.danger).lineLimit(2) }
                        else { Text(app.playing ? "playing" as LocalizedStringKey : "idle").scaledFont(8.5, s, color: app.playing ? EasyTokens.live : EasyTokens.inkSecondary) }
                    }.frame(width: 170 * s, alignment: .leading)
                    Segments(options: AppRouter.Destination.allCases.map(\.title), selection: r.destination.rawValue) { router.setDestination(app.id, AppRouter.Destination(rawValue: $0) ?? .system) }
                    MixerVolumeSlider("Volume", volume: .of({ 100 * pow(10, r.gainDB / 20) }, { router.setGain(app.id, dB: min(6, 20 * log10(max(1, $0) / 100))); if !routed { router.setDestination(app.id, .mix1) } }), levelDB: 20 * log10(Double(router.levels[app.id] ?? 0))).frame(width: 180 * s)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 6 * s).padding(.vertical, 3 * s).background(RoundedRectangle(cornerRadius: 7 * s).fill(EasyTokens.surfaceTile))
            } } }.frame(maxHeight: 130 * s)
        }.onAppear { router.setAppsPanelVisible(true) }.onDisappear { router.setAppsPanelVisible(false) }
    }
}

struct RoutingOverview: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    private typealias Node = (id: String, title: String, sub: String, col: Int, row: Double, color: Color)
    private typealias Edge = (from: String, to: String, on: Bool, color: Color)
    private static let colX: [CGFloat] = [0.0, 0.30, 0.50, 0.72], colW: [CGFloat] = [0.21, 0.13, 0.15, 0.28]
    private func stripSub(_ ch: Int) -> String { model.hasGuitarAmp(ch) ? String(localized: "guitar amp") : (model.strip(for: ch).number > 0 ? String(localized: "channel strip") : (model.isLinked(ch) ? String(localized: "stereo") : String(localized: "mono"))) }
    private func active(_ on: Param, _ lvl: Param, _ chs: Range<Int> = 0..<1) -> Bool { chs.contains { model.value(on, $0) == 1 && model.value(lvl, $0) > 0 } }
    private func rect(_ n: Node, _ size: CGSize) -> CGRect { let c = min(max(0, n.col), 3), h = size.height / 6; return CGRect(x: Self.colX[c] * size.width, y: CGFloat(n.row) * h + 2 * s, width: Self.colW[c] * size.width, height: h - 5 * s) }

    var body: some View {
        let p2 = model.value(.patchAuxPhoneOutput), lb = model.value(.patchLoopbackMode) == 1, revOn = model.value(.fxRevBypass) == 0
        let m1 = active(.masterMixBus1Onf, .masterMixBus1Level), m2 = active(.masterMixBus2Onf, .masterMixBus2Level)
        let p2Sub = p2 == 0 ? String(localized: "from MIX 1") : String(localized: "from MIX 2"), recSub = lb ? String(localized: "inputs + loopback · click") : String(localized: "inputs only · click for loopback")
        let ns: [Node] = [
            ("in12", "INPUT 1/2", stripSub(0), 0, 0, EasyTokens.series4), ("in34", "INPUT 3/4", stripSub(2), 0, 1, EasyTokens.series4), ("in56", "INPUT 5/6", stripSub(4), 0, 2, EasyTokens.series4),
            ("pc1", "COMPUTER", String(localized: "“Mix 1 L/R” output"), 0, 3, EasyTokens.inkSecondary), ("pc2", "COMPUTER", String(localized: "“Mix 2 L/R” output"), 0, 4, EasyTokens.inkSecondary), ("pcfx", "COMPUTER", String(localized: "“FX Bus L/R” output"), 0, 5, EasyTokens.inkSecondary),
            ("rev", "REV-X", model.text(.fxRevType), 1, 4.6, EasyTokens.series3), ("mix1", "MIX 1", String(localized: "master \(gainLabel(model.value(.masterMixBus1Level)))"), 2, 1, EasyTokens.series1), ("mix2", "MIX 2", String(localized: "master \(gainLabel(model.value(.masterMixBus2Level)))"), 2, 3, EasyTokens.series2),
            ("main", "MAIN · LINE 1/2 · PHONES 1", "", 3, 0.6, EasyTokens.series1), ("ph2", "PHONES 2", String(localized: "\(p2Sub) · click to switch"), 3, 2, EasyTokens.series5), ("line34", "LINE OUT 3/4", "", 3, 3.4, EasyTokens.series2), ("rec", "TO COMPUTER", recSub, 3, 5, EasyTokens.series4),
        ]
        var es: [Edge] = [("in12", 0..<2), ("in34", 2..<4), ("in56", 4..<6)].flatMap { id, chs in [
            (id, "mix1", active(.chSendMixBus1Onf, .chSendMixBus1Level, chs), EasyTokens.series1), (id, "mix2", active(.chSendMixBus2Onf, .chSendMixBus2Level, chs), EasyTokens.series2),
            (id, "rev", active(.chSendFxBusOnf, .chSendFxBusLevel, chs), EasyTokens.series3), (id, "rec", true, EasyTokens.series4)] } + [
            ("pc1", "mix1", active(.dawSendMixBus1Onf, .dawSendMixBus1Level), EasyTokens.series1), ("pc2", "mix2", active(.dawSendMixBus2Onf, .dawSendMixBus2Level), EasyTokens.series2),
            ("pcfx", "rev", true, EasyTokens.series3), ("rev", "mix1", revOn && active(.fxRevMixBus1Onf, .fxRevBus1Level), EasyTokens.series3), ("rev", "mix2", revOn && active(.fxRevMixBus2Onf, .fxRevBus2Level), EasyTokens.series3),
            ("mix1", "main", m1, EasyTokens.series1), ("mix2", "line34", m2, EasyTokens.series2), (p2 == 0 ? "mix1" : "mix2", "ph2", p2 == 0 ? m1 : m2, EasyTokens.series5),
        ]
        if lb { es.append(("mix1", "rec", true, EasyTokens.series4)) }
        return VStack(alignment: .leading, spacing: 4 * s) {
            GeometryReader { geo in
                Canvas { ctx, size in
                    let rects = Dictionary(uniqueKeysWithValues: ns.map { ($0.id, rect($0, size)) })
                    for pass in [false, true] {
                        for e in es where e.on == pass {
                            guard let a = rects[e.from], let b = rects[e.to] else { continue }
                            let p0 = CGPoint(x: a.maxX, y: a.midY), p1 = CGPoint(x: b.minX, y: b.midY), dx = (p1.x - p0.x) * 0.5
                            let path = Path { p in p.move(to: p0); p.addCurve(to: p1, control1: CGPoint(x: p0.x + dx, y: p0.y), control2: CGPoint(x: p1.x - dx, y: p1.y)) }
                            if e.on { var g = ctx; g.addFilter(.shadow(color: e.color.opacity(0.8), radius: 2.5 * s)); g.stroke(path, with: .color(e.color.opacity(0.9)), style: StrokeStyle(lineWidth: 1.5 * s, lineCap: .round)) }
                            else { ctx.stroke(path, with: .color(.white.opacity(0.10)), style: StrokeStyle(lineWidth: 1 * s, lineCap: .round, dash: [3 * s, 3 * s])) }
                        }
                    }
                    for n in ns {
                        guard let r = rects[n.id] else { continue }; let shape = Path(roundedRect: r, cornerRadius: 5 * s)
                        ctx.fill(shape, with: .color(EasyTokens.surfaceTile)); ctx.stroke(shape, with: .color(n.color.opacity(0.8)), lineWidth: 1)
                        ctx.fill(Path(roundedRect: CGRect(x: r.minX, y: r.minY, width: 3 * s, height: r.height), cornerRadius: 1.5 * s), with: .color(n.color))
                        ctx.draw(Text(n.title).scaledFont(8.5, s, weight: .bold, rounded: true), at: CGPoint(x: r.minX + 8 * s, y: r.midY - (n.sub.isEmpty ? 0 : 5 * s)), anchor: .leading)
                        if !n.sub.isEmpty { ctx.draw(Text(n.sub).scaledFont(7.5, s, color: EasyTokens.inkSecondary), at: CGPoint(x: r.minX + 8 * s, y: r.midY + 5.5 * s), anchor: .leading) }
                    }
                }.contentShape(Rectangle()).onTapGesture { pt in for n in ns where rect(n, geo.size).contains(pt) { if n.id == "ph2" { model.set(.patchAuxPhoneOutput, 0, 1 - p2) }; if n.id == "rec" { model.toggleLoopback() } } }
            }.frame(height: 168 * s)
            Text("Bright lines carry signal with the current settings; dashed lines are muted or turned down. Which physical outputs each mix feeds, and that loopback takes MIX 1, are assumptions from the UR44 manual and have not been measured.").scaledFont(8.5, s, color: EasyTokens.inkSecondary)
        }.accessibilityLabel("Routing overview")
    }
}
