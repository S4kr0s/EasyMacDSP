import EasyKit
import SwiftUI
import UR44Kit

private struct UIScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1.25 }
extension EnvironmentValues {
    var uiScale: CGFloat { get { self[UIScaleKey.self] } set { self[UIScaleKey.self] = newValue } }
}

/// Reserve the same space that the scaled console occupies inside the scroll view.
struct ConsoleZoom: Layout {
    let scale: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first else { return .zero }
        let size = first.sizeThatFits(.unspecified)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified)
    }
}

extension View {
    func mixerSurface(_ fill: Color, radius: CGFloat = EasyTokens.radiusCard) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return background(fill, in: shape)
            .overlay(shape.strokeBorder(EasyTokens.hairline, lineWidth: 0.5).allowsHitTesting(false))
    }
}

struct LEDButton: View {
    let label: String
    let isOn: Bool
    var help = ""
    var dimmed = false
    let action: () -> Void
    var body: some View {
        EasyKit.ToggleButton(label, isOn: Binding(get: { isOn }, set: { _ in action() }))
            .opacity(dimmed ? 0.6 : 1).help(help).accessibilityLabel(help.isEmpty ? label : help)
    }
}

struct Segments: View {
    let options: [String]
    let selection: Int
    let onSelect: (Int) -> Void
    var body: some View {
        Picker("Selection", selection: Binding(get: { selection }, set: onSelect)) {
            ForEach(options.indices, id: \.self) { Text(options[$0]).tag($0) }
        }.pickerStyle(.segmented).labelsHidden().fixedSize()
    }
}

struct ParameterKnob: View {
    let value: Int
    let range: ClosedRange<Int>
    var bipolar = false
    let resetTo: Int
    let title: String
    let text: String
    let onChange: (Int) -> Void
    @State private var position: Double?

    var body: some View {
        let binding = Binding<Double>(
            get: { if let position, Int(position.rounded()) == value { return position }; return Double(value) },
            set: { position = $0; onChange(Int($0.rounded())) }
        )
        EasyKit.Knob(title, value: binding, in: Double(range.lowerBound)...Double(range.upperBound),
                     defaultValue: Double(resetTo), bipolar: bipolar) { _ in text }.fixedSize()
    }
}

/// Unified, force-unwrap-free knob bound directly to a UR44 parameter (optionally on a channel strip).
struct ParamKnob: View {
    @Environment(MixerModel.self) private var model
    let title: String
    let param: Param
    var strip: Int? = nil
    var bipolar = false

    var body: some View {
        let idx = strip.map { max(0, $0 - 1) } ?? 0
        let resetTo = paramInfo[param.rawValue]?.defaultValue ?? 0
        ParameterKnob(value: model.value(param, idx), range: model.range(param), bipolar: bipolar, resetTo: resetTo,
                      title: title, text: model.text(param, idx)) { v in
            if let strip { model.setFx(param, strip: strip, v) } else { model.set(param, 0, v) }
        }
    }
}

/// Leaf meter view observing only MeterStore so 30 Hz frames never re-render mixer strips or controls.
struct ChannelMeter: View {
    @Environment(MixerModel.self) private var model
    let index: Int
    var body: some View {
        EasyKit.Meter(decibels: model.meterStore.reading(index).level, style: .segments)
            .fixedSize()
            .help(String(localized: "Hardware peak"))
    }
}

struct HardwareFader: View {
    let value: Int
    let onChange: (Int) -> Void

    var body: some View {
        let floor = UR44Kit.Fader.dB(1) - 2
        let current = value == 0 ? floor : UR44Kit.Fader.dB(value)
        let binding = Binding<Double>(get: { current }, set: { db in
            var step = db <= floor ? 0 : UR44Kit.Fader.value(dB: db)
            let delta = db - current
            if step == value, abs(delta) == 0.5 { step = min(127, max(0, value + (delta > 0 ? 1 : -1))) }
            onChange(step)
        })
        EasyKit.Fader("Level", decibels: binding, in: floor...UR44Kit.Fader.dB(127))
            .overlay(alignment: .bottom) {
                if value == 0 {
                    Text(gainLabel(0)).font(EasyTokens.label).monospacedDigit()
                        .foregroundStyle(EasyTokens.live).padding(3).frame(maxWidth: .infinity)
                        .background(EasyTokens.readout).accessibilityHidden(true)
                }
            }
            .accessibilityValue(gainLabel(value))
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary) }
}

func panLabel(_ v: Int) -> String { v == 0 ? "C" : (v < 0 ? "L" : "R") + abs(v).formatted(.number.locale(MetricFormat.appLocale)) }
func gainLabel(_ step: Int) -> String { MetricFormat.value(UR44Kit.Fader.dB(step), .decibels) }

/// Localized word choices from the UR44 device tables.
func choiceLabel(_ raw: String) -> String? {
    switch raw {
    case "Off": String(localized: "Off")
    case "On": String(localized: "On")
    case "Norma", "Normal": String(localized: "Normal")
    case "Reverse": String(localized: "Reverse", comment: "phase")
    case "no fix": String(localized: "no fix", comment: "channel strip preset link")
    case "no fx": String(localized: "no fx", comment: "Sweet Spot morph preset")
    case "Soft": String(localized: "Soft")
    case "Middle": String(localized: "Middle", comment: "compressor knee")
    case "Hard": String(localized: "Hard")
    case "Center": String(localized: "Center", comment: "amp mic position")
    case "Edge": String(localized: "Edge", comment: "amp mic position")
    case "Cho": String(localized: "Chorus", comment: "amp modulation")
    case "Vib": String(localized: "Vibrato", comment: "amp modulation")
    case "Bright": String(localized: "Bright", comment: "amp switch")
    case "High": String(localized: "High", comment: "amp switch")
    case "Low": String(localized: "Low", comment: "amp switch")
    case "Hall": String(localized: "Hall", comment: "REV-X type")
    case "Room": String(localized: "Room", comment: "REV-X type")
    case "Plate": String(localized: "Plate", comment: "REV-X type")
    case "Clean": String(localized: "Clean", comment: "amp type")
    case "Crunch": String(localized: "Crunch", comment: "amp type")
    case "Lead": String(localized: "Lead", comment: "amp type")
    case "Drive": String(localized: "Drive", comment: "amp type")
    default: nil
    }
}

/// Localize the device's numeric lookup tables while keeping enum names and DSP precision.
func parameterLabel(_ parameter: Param, _ step: Int) -> String {
    let id = parameter.rawValue
    guard let index = paramDisplayTable[id], displayTables.indices.contains(index), displayTables[index].values.indices.contains(step) else {
        return step.formatted(.number.locale(MetricFormat.appLocale))
    }
    let table = displayTables[index], raw = table.values[step]
    guard let number = displayNumber(id, step) else {
        return raw.isEmpty ? step.formatted(.number.locale(MetricFormat.appLocale)) : choiceLabel(raw) ?? raw
    }
    if table.unit == "dB" { return MetricFormat.value(number, .decibels) }
    let kilo = raw.hasSuffix("k"), digits = kilo ? String(raw.dropLast()) : raw
    let precision = digits.split(separator: ".").dropFirst().first?.count ?? 0
    let formatted = (kilo ? number / 1000 : number).formatted(.number.locale(MetricFormat.appLocale).precision(.fractionLength(precision)))
    let unit = parameter == .fxRevTime ? "s" : (table.unit == "msec" ? "ms" : table.unit)
    return unit.isEmpty ? formatted : formatted + (kilo ? " k" : " ") + unit
}

struct EditorGroup<Content: View>: View {
    @Environment(\.uiScale) private var s
    let title: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) { self.title = title; self.content = content }
    var body: some View { VStack(alignment: .leading, spacing: 6 * s) { SectionLabel(title); content() } }
}
