import EasyKit
import SwiftUI
import UR44Kit

private struct UIScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1.25 }
extension EnvironmentValues { var uiScale: CGFloat { get { self[UIScaleKey.self] } set { self[UIScaleKey.self] = newValue } } }
extension Binding { @MainActor static func of(_ get: @escaping @MainActor @Sendable () -> Value, _ set: @escaping @MainActor @Sendable (Value) -> Void) -> Binding<Value> { Binding(get: get, set: set) } }

struct ConsoleZoom: Layout {
    let scale: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { subviews.first.map { let s = $0.sizeThatFits(.unspecified); return CGSize(width: s.width * scale, height: s.height * scale) } ?? .zero }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) { subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified) }
}

extension View {
    func mixerSurface(_ fill: Color, radius: CGFloat = EasyTokens.radiusCard) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius); return background(fill, in: shape).overlay(shape.strokeBorder(EasyTokens.hairline, lineWidth: 0.5).allowsHitTesting(false))
    }
    func scaledFont(_ size: CGFloat, _ s: CGFloat, weight: Font.Weight = .regular, rounded: Bool = false, color: Color = EasyTokens.ink) -> some View {
        font(.system(size: size * s, weight: weight, design: rounded ? .rounded : .default)).foregroundStyle(color)
    }
}
extension Text {
    func scaledFont(_ size: CGFloat, _ s: CGFloat, weight: Font.Weight = .regular, rounded: Bool = false, color: Color = EasyTokens.ink) -> Text {
        font(.system(size: size * s, weight: weight, design: rounded ? .rounded : .default)).foregroundStyle(color)
    }
}

struct PillMenu<Items: View>: View {
    @Environment(\.uiScale) private var s
    let label: Text; var width: CGFloat? = nil; var minWidth: CGFloat? = nil; @ViewBuilder let items: () -> Items
    var body: some View {
        Menu { items() } label: {
            label.scaledFont(10, s, weight: .medium).padding(.horizontal, 8 * s)
                .frame(minWidth: minWidth.map { $0 * s }, idealWidth: width.map { $0 * s }, maxWidth: width.map { $0 * s }, minHeight: 20 * s, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 5 * s).fill(EasyTokens.groove))
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}

struct LEDButton: View {
    let label: String; let isOn: Bool; var help = ""; var dimmed = false; let action: () -> Void
    var body: some View { EasyKit.ToggleButton(label, isOn: .of({ isOn }, { _ in action() })).opacity(dimmed ? 0.6 : 1).help(help).accessibilityLabel(help.isEmpty ? label : help) }
}
struct ParamToggle: View {
    @Environment(MixerModel.self) private var model
    let label: String; let param: Param; var index = 0; var strip: Int? = nil; var activeWhen = 1; var linked = false; let help: String
    var body: some View {
        let i = strip.map { max(0, $0 - 1) } ?? index, cur = model.value(param, i)
        LEDButton(label: label, isOn: cur == activeWhen, help: help) { if let strip { model.setFx(param, strip: strip, 1 - cur) } else if linked { model.setLinked(param, i, 1 - cur) } else { model.set(param, i, 1 - cur) } }
    }
}
struct Segments: View {
    let options: [String]; let selection: Int; let onSelect: @MainActor (Int) -> Void
    var body: some View { Picker("Selection", selection: .of({ selection }, { onSelect($0) })) { ForEach(options.indices, id: \.self) { Text(options[$0]).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize() }
}
struct ParameterKnob: View {
    let value: Int; let range: ClosedRange<Int>; var bipolar = false; let resetTo: Int; let title: String; let text: String; let onChange: (Int) -> Void
    @State private var position: Double?
    var body: some View {
        EasyKit.Knob(title, value: .of({ if let position, Int(position.rounded()) == value { return position }; return Double(value) }, { position = $0; onChange(Int($0.rounded())) }),
                     in: Double(range.lowerBound)...Double(range.upperBound), defaultValue: Double(resetTo), bipolar: bipolar) { _ in text }.fixedSize()
    }
}
struct ParamKnob: View {
    @Environment(MixerModel.self) private var model
    let title: String; let param: Param; var strip: Int? = nil; var bipolar = false
    var body: some View {
        let idx = strip.map { max(0, $0 - 1) } ?? 0
        ParameterKnob(value: model.value(param, idx), range: model.range(param), bipolar: bipolar, resetTo: paramInfo[param.rawValue]?.defaultValue ?? 0, title: title, text: model.text(param, idx)) {
            if let strip { model.setFx(param, strip: strip, $0) } else { model.set(param, 0, $0) }
        }
    }
}
struct KnobRow: View {
    @Environment(\.uiScale) private var s
    let items: [(String, Param)]; var strip: Int? = nil; var bipolar: Set<Param> = []
    var body: some View { HStack(spacing: 4 * s) { ForEach(Array(items.enumerated()), id: \.offset) { _, k in ParamKnob(title: k.0, param: k.1, strip: strip, bipolar: bipolar.contains(k.1)) } } }
}
struct FaderKnob: View {
    @Environment(MixerModel.self) private var model
    let title: String; let param: Param; var index = 0; var resetTo = 0; var linked = false
    var body: some View { ParameterKnob(value: model.value(param, index), range: 0...127, resetTo: resetTo, title: title, text: gainLabel(model.value(param, index))) { linked ? model.setLinked(param, index, $0) : model.set(param, index, $0) } }
}
struct PanKnob: View {
    @Environment(MixerModel.self) private var model
    let title: String; let param: Param; var index = 0
    var body: some View { ParameterKnob(value: model.value(param, index), range: -16...16, bipolar: true, resetTo: 0, title: title, text: panLabel(model.value(param, index))) { model.set(param, index, $0) } }
}
struct GainKnob: View {
    let db: Double; let onChange: (Double) -> Void
    var body: some View { ParameterKnob(value: Int(db), range: -40...12, resetTo: 0, title: String(localized: "Gain"), text: MetricFormat.value(db, .decibels)) { onChange(Double($0)) } }
}
struct ChannelMeter: View {
    @Environment(MixerModel.self) private var model
    let index: Int
    var body: some View { EasyKit.Meter(decibels: model.meterStore.reading(index).level, style: .segments).fixedSize().help(String(localized: "Hardware peak")) }
}
struct HardwareFader: View {
    let value: Int; let onChange: (Int) -> Void
    var body: some View {
        let floor = UR44Kit.Fader.dB(1) - 2, current = value == 0 ? floor : UR44Kit.Fader.dB(value)
        EasyKit.Fader("Level", decibels: .of({ current }, { db in
            var step = db <= floor ? 0 : UR44Kit.Fader.value(dB: db); let delta = db - current
            if step == value, abs(delta) == 0.5 { step = min(127, max(0, value + (delta > 0 ? 1 : -1))) }; onChange(step)
        }), in: floor...UR44Kit.Fader.dB(127))
        .overlay(alignment: .bottom) { if value == 0 { Text(gainLabel(0)).font(EasyTokens.label).monospacedDigit().foregroundStyle(EasyTokens.live).padding(3).frame(maxWidth: .infinity).background(EasyTokens.readout).accessibilityHidden(true) } }
        .accessibilityValue(gainLabel(value))
    }
}
struct SectionLabel: View { let text: String; init(_ text: String) { self.text = text }; var body: some View { Text(text).font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary) } }
struct EditorGroup<Content: View>: View {
    @Environment(\.uiScale) private var s
    let title: String; @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) { self.title = title; self.content = content }
    var body: some View { VStack(alignment: .leading, spacing: 6 * s) { SectionLabel(title); content() } }
}

func panLabel(_ v: Int) -> String { v == 0 ? "C" : (v < 0 ? "L" : "R") + abs(v).formatted(.number.locale(MetricFormat.appLocale)) }
func gainLabel(_ step: Int) -> String { MetricFormat.value(UR44Kit.Fader.dB(step), .decibels) }

func choiceLabel(_ raw: String) -> String? {
    switch raw {
    case "Off": String(localized: "Off"); case "On": String(localized: "On"); case "Norma", "Normal": String(localized: "Normal")
    case "Reverse": String(localized: "Reverse", comment: "phase"); case "no fix": String(localized: "no fix", comment: "channel strip preset link")
    case "no fx": String(localized: "no fx", comment: "Sweet Spot morph preset"); case "Soft": String(localized: "Soft")
    case "Middle": String(localized: "Middle", comment: "compressor knee"); case "Hard": String(localized: "Hard")
    case "Center": String(localized: "Center", comment: "amp mic position"); case "Edge": String(localized: "Edge", comment: "amp mic position")
    case "Cho": String(localized: "Chorus", comment: "amp modulation"); case "Vib": String(localized: "Vibrato", comment: "amp modulation")
    case "Bright": String(localized: "Bright", comment: "amp switch"); case "High": String(localized: "High", comment: "amp switch"); case "Low": String(localized: "Low", comment: "amp switch")
    case "Hall": String(localized: "Hall", comment: "REV-X type"); case "Room": String(localized: "Room", comment: "REV-X type"); case "Plate": String(localized: "Plate", comment: "REV-X type")
    case "Clean": String(localized: "Clean", comment: "amp type"); case "Crunch": String(localized: "Crunch", comment: "amp type")
    case "Lead": String(localized: "Lead", comment: "amp type"); case "Drive": String(localized: "Drive", comment: "amp type")
    default: nil
    }
}
func parameterLabel(_ parameter: Param, _ step: Int) -> String {
    let id = parameter.rawValue
    guard let idx = paramDisplayTable[id], displayTables.indices.contains(idx), displayTables[idx].values.indices.contains(step) else { return step.formatted(.number.locale(MetricFormat.appLocale)) }
    let table = displayTables[idx], raw = table.values[step]
    guard let number = displayNumber(id, step) else { return raw.isEmpty ? step.formatted(.number.locale(MetricFormat.appLocale)) : choiceLabel(raw) ?? raw }
    if table.unit == "dB" { return MetricFormat.value(number, .decibels) }
    let kilo = raw.hasSuffix("k"), digits = kilo ? String(raw.dropLast()) : raw, prec = digits.split(separator: ".").dropFirst().first?.count ?? 0
    let formatted = (kilo ? number / 1000 : number).formatted(.number.locale(MetricFormat.appLocale).precision(.fractionLength(prec)))
    let unit = parameter == .fxRevTime ? "s" : (table.unit == "msec" ? "ms" : table.unit)
    return unit.isEmpty ? formatted : formatted + (kilo ? " k" : " ") + unit
}
