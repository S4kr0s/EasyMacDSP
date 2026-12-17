import EasyKit
import SwiftUI
import UR44Kit

/// Bottom panel with the channel strip, guitar amp, reverb, app router, stream mix and routing tabs.
struct EditorPanel: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    @AppStorage("editorTab") private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8 * s) {
            HStack(spacing: 10 * s) {
                Segments(options: [String(localized: "Channel Strip"), String(localized: "Guitar Amp"), String(localized: "Reverb"), String(localized: "Apps"), String(localized: "Stream"), String(localized: "Routing")], selection: tab) { tab = $0 }
                if tab < 2 {
                    Text("Input \(model.selectedChannel + 1)").font(.system(size: 11 * s, weight: .semibold, design: .rounded)).foregroundStyle(EasyTokens.ink)
                    Text("click an input's name to edit it").font(.system(size: 9.5 * s)).foregroundStyle(EasyTokens.inkSecondary)
                }
                Spacer()
            }
            Group {
                switch tab {
                case 0: ChannelStripEditor(ch: model.selectedChannel)
                case 1: GuitarAmpEditor(ch: model.selectedChannel)
                case 2: ReverbEditor()
                case 3: AppsPanel()
                case 4: StreamPanel()
                default: RoutingOverview()
                }
            }.frame(maxWidth: .infinity, minHeight: 150 * s, alignment: .topLeading)
        }
        .padding(10 * s).frame(maxWidth: .infinity)
        .mixerSurface(tab <= 2 || tab == 4 ? EasyTokens.console : EasyTokens.surfaceCard)
    }
}

struct ChannelStripEditor: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let ch: Int

    var body: some View {
        let ins = model.strip(for: ch), n = ins.number
        HStack(alignment: .top, spacing: 14 * s) {
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(String(localized: "Insert"))
                LEDButton(label: n > 0 ? String(localized: "STRIP \(n) ON") : String(localized: "OFF"), isOn: n > 0, help: String(localized: "Insert a channel strip on this input (the UR44 has four)")) {
                    model.setStrip(ch, inserted: n == 0, post: ins.post)
                }
                if n > 0 {
                    Segments(options: ["MON", "MON+REC"], selection: ins.post ? 1 : 0) { model.setStrip(ch, inserted: true, post: $0 == 1) }
                        .help("Insert position. The labels are this app's reading of the two positions the device offers; check with a test recording.")
                    LEDButton(label: "COMP", isOn: model.value(.fxCompBypass, n - 1) == 0, help: String(localized: "Compressor on/off")) { model.setFx(.fxCompBypass, strip: n, 1 - model.value(.fxCompBypass, n - 1)) }
                    LEDButton(label: "EQ", isOn: model.value(.fxEqBypass, n - 1) == 0, help: String(localized: "Equalizer on/off")) { model.setFx(.fxEqBypass, strip: n, 1 - model.value(.fxEqBypass, n - 1)) }
                }
            }.frame(width: 124 * s)
            if n > 0 {
                VStack(alignment: .leading, spacing: 6 * s) {
                    SectionLabel(String(localized: "Sweet spot"))
                    HStack(spacing: 6 * s) {
                        ParameterKnob(value: model.value(.fxMorphValue, n - 1), range: model.range(.fxMorphValue), resetTo: 0, title: "MORPH",
                                      text: (Double(model.value(.fxMorphValue, n - 1)) / 120 * 8 + 1).formatted(.number.locale(MetricFormat.appLocale).precision(.fractionLength(1)))) { model.setMorph(strip: n, $0) }
                        ParamKnob(title: "DRIVE", param: .fxCompDrive, strip: n)
                        ParamKnob(title: "TOTAL GAIN", param: .fxEqPeqGain, strip: n, bipolar: true)
                    }
                }
                VStack(alignment: .leading, spacing: 6 * s) {
                    SectionLabel(String(localized: "Compressor"))
                    HStack(spacing: 4 * s) {
                        ParamKnob(title: "ATTACK", param: .fxCompAttack, strip: n)
                        ParamKnob(title: "RELEASE", param: .fxCompRelease, strip: n)
                        ParamKnob(title: "RATIO", param: .fxCompRatio, strip: n)
                        VStack(spacing: 3 * s) {
                            Segments(options: [String(localized: "Soft"), String(localized: "Mid"), String(localized: "Hard")], selection: model.value(.fxCompKnee, n - 1)) { model.setFx(.fxCompKnee, strip: n, $0) }
                            Text("KNEE").font(.system(size: 8 * s, weight: .semibold, design: .rounded)).foregroundStyle(EasyTokens.inkSecondary)
                        }
                    }
                    HStack(spacing: 4 * s) {
                        ParamKnob(title: "SC FREQ", param: .fxCompScFreq, strip: n)
                        ParamKnob(title: "SC GAIN", param: .fxCompScGain, strip: n, bipolar: true)
                        ParamKnob(title: "SC Q", param: .fxCompScQual, strip: n)
                    }
                }
                VStack(alignment: .leading, spacing: 6 * s) {
                    SectionLabel(String(localized: "Equalizer"))
                    HStack(alignment: .top, spacing: 8 * s) {
                        EQCurve(strip: n).frame(width: 190 * s, height: 118 * s)
                        VStack(spacing: 4 * s) {
                            HStack(spacing: 4 * s) {
                                ParamKnob(title: "LOW F", param: .fxEqLsvFreq, strip: n); ParamKnob(title: "MID F", param: .fxEqMidFreq, strip: n)
                                ParamKnob(title: "HIGH F", param: .fxEqHsvFreq, strip: n); ParamKnob(title: "MID Q", param: .fxEqMidQual, strip: n)
                            }
                            HStack(spacing: 4 * s) {
                                ParamKnob(title: "LOW G", param: .fxEqLsvGain, strip: n, bipolar: true); ParamKnob(title: "MID G", param: .fxEqMidGain, strip: n, bipolar: true)
                                ParamKnob(title: "HIGH G", param: .fxEqHsvGain, strip: n, bipolar: true); Color.clear.frame(width: 42 * s, height: 1)
                            }
                        }
                    }
                }
            } else {
                Text("No channel strip on input \(ch + 1). Switch it on to get a compressor and a 3-band EQ for this input.")
                    .font(.system(size: 11 * s)).foregroundStyle(EasyTokens.inkSecondary).frame(maxWidth: 320 * s, alignment: .leading)
            }
        }
    }
}

/// Frequency response of the strip's 3 EQ bands (20 Hz…20 kHz, ±18 dB) with precomputed RBJ biquad coefficients.
struct EQCurve: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let strip: Int

    private struct Biquad {
        let b0, b1, b2, a0, a1, a2: Double
        init(type: Int, f0: Double, gain: Double, q: Double) {
            let A = pow(10, gain / 40), w0 = 2 * Double.pi * f0 / 48000, cw = cos(w0), sw = sin(w0)
            if type == 1 {
                let alpha = sw / (2 * max(0.1, q))
                b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A; a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
            } else {
                let k = sqrt(2 * A) * sw, sgn = type == 0 ? 1.0 : -1.0
                b0 = A * ((A + 1) - sgn * (A - 1) * cw + k); b1 = sgn * 2 * A * ((A - 1) - sgn * (A + 1) * cw); b2 = A * ((A + 1) - sgn * (A - 1) * cw - k)
                a0 = (A + 1) + sgn * (A - 1) * cw + k; a1 = -sgn * 2 * ((A - 1) + sgn * (A + 1) * cw); a2 = (A + 1) + sgn * (A - 1) * cw - k
            }
        }
        func dB(c1: Double, c2: Double, s1: Double, s2: Double) -> Double {
            let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2), dr = a0 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
            return 10 * log10(max(1e-12, (nr * nr + ni * ni) / (dr * dr + di * di)))
        }
    }

    private func num(_ p: Param) -> Double { displayNumber(p.rawValue, model.value(p, strip - 1)) ?? 0 }

    var body: some View {
        let bypass = model.value(.fxEqBypass, strip - 1) == 1
        let bands = [(0, num(.fxEqLsvFreq), num(.fxEqLsvGain), 0.7), (1, num(.fxEqMidFreq), num(.fxEqMidGain), num(.fxEqMidQual)), (2, num(.fxEqHsvFreq), num(.fxEqHsvGain), 0.7)]
        let filters = bands.compactMap { $0.1 > 0 ? Biquad(type: $0.0, f0: $0.1, gain: $0.2, q: $0.3) : nil }
        Canvas { ctx, size in
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6 * s), with: .color(EasyTokens.readout))
            func x(_ f: Double) -> CGFloat { CGFloat(log10(f / 20) / 3) * size.width }
            func y(_ db: Double) -> CGFloat { size.height / 2 - CGFloat(db / 18) * (size.height / 2 - 4 * s) }
            for f in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] {
                ctx.stroke(Path { p in p.move(to: CGPoint(x: x(f), y: 0)); p.addLine(to: CGPoint(x: x(f), y: size.height)) }, with: .color(.white.opacity(f == 100 || f == 1000 || f == 10000 ? 0.16 : 0.07)), lineWidth: 0.6)
            }
            for db in [-12.0, -6, 0, 6, 12] {
                ctx.stroke(Path { p in p.move(to: CGPoint(x: 0, y: y(db))); p.addLine(to: CGPoint(x: size.width, y: y(db))) }, with: .color(.white.opacity(db == 0 ? 0.3 : 0.08)), lineWidth: 0.6)
            }
            var curve = Path(); let steps = max(2, Int(size.width))
            for i in 0...steps {
                let w = 2 * Double.pi * (20 * pow(1000, Double(i) / Double(steps))) / 48000
                let c1 = cos(w), s1 = sin(w), c2 = c1 * c1 - s1 * s1, s2 = 2 * s1 * c1
                let db = filters.reduce(0.0) { $0 + $1.dB(c1: c1, c2: c2, s1: s1, s2: s2) }
                let pt = CGPoint(x: CGFloat(i) / CGFloat(steps) * size.width, y: y(max(-18, min(18, db))))
                if i == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
            }
            var fill = curve; fill.addLine(to: CGPoint(x: size.width, y: y(0))); fill.addLine(to: CGPoint(x: 0, y: y(0))); fill.closeSubpath()
            let color = bypass ? Color.white.opacity(0.35) : EasyTokens.series4
            ctx.fill(fill, with: .color(color.opacity(0.18)))
            var glow = ctx; glow.addFilter(.shadow(color: color.opacity(0.8), radius: 3 * s))
            glow.stroke(curve, with: .color(color), style: StrokeStyle(lineWidth: 1.6 * s, lineJoin: .round))
            for (i, c) in [EasyTokens.series1, EasyTokens.series2, EasyTokens.series3].enumerated() where bands[i].1 > 0 {
                let p = CGPoint(x: x(bands[i].1), y: y(bands[i].2))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3 * s, y: p.y - 3 * s, width: 6 * s, height: 6 * s)), with: .color(c))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6 * s))
        .overlay(RoundedRectangle(cornerRadius: 6 * s).strokeBorder(.white.opacity(0.15), lineWidth: 0.8))
        .help("Approximate EQ response computed by this app from the band settings")
        .accessibilityLabel("Equalizer curve")
    }
}

// MARK: - Guitar amp & Reverb

struct GuitarAmpEditor: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s
    let ch: Int

    private static let layout: [[(String, Param)]] = [
        [("VOLUME", .gtrFxCleanVolume), ("DISTORTION", .gtrFxCleanDistortion), ("BLEND", .gtrFxCleanBlend), ("BASS", .gtrFxCleanBass), ("MIDDLE", .gtrFxCleanMiddle),
         ("TREBLE", .gtrFxCleanTreble), ("HI TREBLE", .gtrFxCleanHiTreble), ("VIB SPEED", .gtrFxCleanVibSpeed), ("VIB DEPTH", .gtrFxCleanVibDepth), ("OUTPUT", .gtrFxCleanOutput)],
        [("GAIN", .gtrFxCrunchVolume), ("BASS", .gtrFxCrunchBass), ("MIDDLE", .gtrFxCrunchMiddle), ("TREBLE", .gtrFxCrunchTreble), ("PRESENCE", .gtrFxCrunchPresence), ("OUTPUT", .gtrFxCrunchOutput)],
        [("GAIN", .gtrFxLeadPreAmp), ("MASTER", .gtrFxLeadMaster), ("BASS", .gtrFxLeadBass), ("MIDDLE", .gtrFxLeadMiddle), ("TREBLE", .gtrFxLeadTreble), ("PRESENCE", .gtrFxLeadPresence), ("OUTPUT", .gtrFxLeadOutput)],
        [("GAIN", .gtrFxDriveGain), ("MASTER", .gtrFxDriveMaster), ("BASS", .gtrFxDriveBass), ("MIDDLE", .gtrFxDriveMiddle), ("TREBLE", .gtrFxDriveTreble), ("PRESENCE", .gtrFxDrivePresence), ("OUTPUT", .gtrFxDriveOutput)],
    ]
    private static let choices: [[(Param, String)]] = [
        [(.gtrFxCleanSpType, "SPEAKER"), (.gtrFxCleanSpAir, "SPEAKER AIR"), (.gtrFxCleanMicPosition, "MIC POSITION"), (.gtrFxCleanChorus, "CHORUS / VIBRATO")],
        [(.gtrFxCrunchSpType, "SPEAKER"), (.gtrFxCrunchSpAir, "SPEAKER AIR"), (.gtrFxCrunchMicPosition, "MIC POSITION"), (.gtrFxCrunchType, "VOICING")],
        [(.gtrFxLeadSpType, "SPEAKER"), (.gtrFxLeadSpAir, "SPEAKER AIR"), (.gtrFxLeadMicPosition, "MIC POSITION"), (.gtrFxLeadSensitivity, "GAIN RANGE")],
        [(.gtrFxDriveSpType, "SPEAKER"), (.gtrFxDriveSpAir, "SPEAKER AIR"), (.gtrFxDriveMicPosition, "MIC POSITION"), (.gtrFxDriveType, "AMP TYPE")],
    ]

    private func choice(_ p: Param, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 3 * s) {
            Text(title).font(.system(size: 8 * s, weight: .semibold, design: .rounded)).foregroundStyle(EasyTokens.inkSecondary)
            Menu {
                ForEach(Array(model.range(p)), id: \.self) { v in Button(parameterLabel(p, v)) { model.set(p, 0, v) } }
            } label: {
                Text(model.text(p)).font(.system(size: 10 * s, weight: .medium)).foregroundStyle(EasyTokens.ink)
                    .padding(.horizontal, 8 * s).frame(minWidth: 70 * s, minHeight: 20 * s, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5 * s).fill(EasyTokens.groove))
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        }
    }

    var body: some View {
        let type = min(3, max(0, model.value(.gtrFxType)))
        let names = [String(localized: "Clean", comment: "amp type"), String(localized: "Crunch", comment: "amp type"), String(localized: "Lead", comment: "amp type"), String(localized: "Drive", comment: "amp type")]
        HStack(alignment: .top, spacing: 14 * s) {
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(String(localized: "Amp"))
                Segments(options: names, selection: type) { model.set(.gtrFxType, 0, $0) }
                LEDButton(label: model.value(.gtrFxBypass) == 0 ? String(localized: "AMP ACTIVE") : String(localized: "BYPASSED"), isOn: model.value(.gtrFxBypass) == 0, help: String(localized: "Bypass the amp model")) { model.set(.gtrFxBypass, 0, 1 - model.value(.gtrFxBypass)) }
                LEDButton(label: model.hasGuitarAmp(ch) ? String(localized: "ON INPUT \(ch + 1)") : String(localized: "PUT ON INPUT \(ch + 1)"), isOn: model.hasGuitarAmp(ch),
                          help: String(localized: "The UR44 has one guitar amp; it can sit on one mono input"), dimmed: model.isLinked(ch)) {
                    if !model.isLinked(ch) { model.setGuitarAmp(ch, inserted: !model.hasGuitarAmp(ch)) }
                }
                if model.isLinked(ch) {
                    Text("Input \(ch + 1) is part of a stereo pair. Unlink the pair (click STEREO above the strips) to use the amp on it.")
                        .font(.system(size: 9.5 * s)).foregroundStyle(EasyTokens.inkSecondary).frame(width: 190 * s, alignment: .leading)
                }
            }
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(names[type])
                HStack(spacing: 4 * s) { ForEach(Array(Self.layout[type].enumerated()), id: \.offset) { _, e in ParamKnob(title: e.0, param: e.1) } }
                HStack(spacing: 10 * s) { ForEach(Array(Self.choices[type].enumerated()), id: \.offset) { _, c in choice(c.0, c.1) } }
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
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel("REV-X")
                Segments(options: [String(localized: "Hall", comment: "REV-X type"), String(localized: "Room", comment: "REV-X type"), String(localized: "Plate", comment: "REV-X type")], selection: model.value(.fxRevType)) { model.set(.fxRevType, 0, $0) }
                LEDButton(label: model.value(.fxRevBypass) == 0 ? String(localized: "REVERB ACTIVE") : String(localized: "BYPASSED"), isOn: model.value(.fxRevBypass) == 0, help: String(localized: "Bypass the reverb")) { model.set(.fxRevBypass, 0, 1 - model.value(.fxRevBypass)) }
            }
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(String(localized: "Space"))
                HStack(spacing: 4 * s) { ForEach(Array(Self.space.enumerated()), id: \.offset) { _, k in ParamKnob(title: k.0, param: k.1) } }
            }
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(String(localized: "Tone"))
                HStack(spacing: 4 * s) { ForEach(Array(Self.tone.enumerated()), id: \.offset) { _, k in ParamKnob(title: k.0, param: k.1) } }
            }
            VStack(alignment: .leading, spacing: 6 * s) {
                SectionLabel(String(localized: "Returns"))
                HStack(spacing: 4 * s) {
                    ParameterKnob(value: model.value(.fxRevBus1Level), range: 0...127, resetTo: 0, title: "TO MIX 1", text: gainLabel(model.value(.fxRevBus1Level))) { model.set(.fxRevBus1Level, 0, $0) }
                    ParameterKnob(value: model.value(.fxRevBus2Level), range: 0...127, resetTo: 0, title: "TO MIX 2", text: gainLabel(model.value(.fxRevBus2Level))) { model.set(.fxRevBus2Level, 0, $0) }
                }
            }
        }
    }
}
