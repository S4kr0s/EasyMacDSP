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
        let size = subviews[0].sizeThatFits(.unspecified)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified)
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
            .opacity(dimmed ? 0.6 : 1)
            .help(help)
            .accessibilityLabel(help.isEmpty ? label : help)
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
    // Retain sub-step motion during slow or Option-modified drags on quantized parameters.
    @State private var position: Double?

    var body: some View {
        let binding = Binding<Double>(get: {
            if let position, Int(position.rounded()) == value { return position }
            return Double(value)
        }, set: { next in
            position = next
            onChange(Int(next.rounded()))
        })
        EasyKit.Knob(title, value: binding, in: Double(range.lowerBound)...Double(range.upperBound),
                     defaultValue: Double(resetTo), bipolar: bipolar) { _ in text }
            .fixedSize()
    }
}

struct ChannelMeter: View {
    let reading: (level: Double, peak: Double)

    var body: some View {
        EasyKit.Meter(decibels: reading.level, style: .segments)
            .fixedSize()
            .help(String(localized: "Hardware peak") + " · " + MetricFormat.value(reading.peak, .decibels))
    }
}

struct HardwareFader: View {
    let value: Int
    let onChange: (Int) -> Void

    var body: some View {
        // Reserve the bottom detent for silence, immediately below the first finite gain.
        let floor = UR44Kit.Fader.dB(1) - 2
        let current = value == 0 ? floor : UR44Kit.Fader.dB(value)
        let binding = Binding<Double>(get: { current }, set: { db in
            var step = db <= floor ? 0 : UR44Kit.Fader.value(dB: db)
            // EasyKit nudges by 0.5 dB. The UR44's quietest detents are 2 dB apart.
            let delta = db - current
            if step == value, abs(delta) == 0.5 {
                step = min(127, max(0, value + (delta > 0 ? 1 : -1)))
            }
            onChange(step)
        })
        EasyKit.Fader("Level", decibels: binding, in: floor...UR44Kit.Fader.dB(127))
            .overlay(alignment: .bottom) {
                if value == 0 {
                    Text(gainLabel(0)).font(EasyTokens.label).monospacedDigit()
                        .foregroundStyle(EasyTokens.live)
                        .padding(3).frame(maxWidth: .infinity)
                        .background(EasyTokens.readout)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityValue(gainLabel(value))
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary)
    }
}

func panLabel(_ v: Int) -> String {
    v == 0 ? "C" : (v < 0 ? "L" : "R") + abs(v).formatted(.number.locale(MetricFormat.appLocale))
}

func gainLabel(_ step: Int) -> String {
    MetricFormat.value(UR44Kit.Fader.dB(step), .decibels)
}

/// The device tables' word choices, localized. Names stay as the UR44 shows them and are not listed here:
/// ALL-CAPS labels (MIXBUS 1, CHSTRIP 1, GUITER FX), cabinet models (BS 4x12), pan positions (L16, C, R1) and the
/// Sweet Spot presets (Raw1, Vintage1, Modern1).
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
    guard let index = paramDisplayTable[id], displayTables[index].values.indices.contains(step) else {
        return step.formatted(.number.locale(MetricFormat.appLocale))
    }
    let table = displayTables[index]
    let raw = table.values[step]
    guard let number = displayNumber(id, step) else {
        return raw.isEmpty ? step.formatted(.number.locale(MetricFormat.appLocale)) : choiceLabel(raw) ?? raw
    }
    if table.unit == "dB" { return MetricFormat.value(number, .decibels) }
    let kilo = raw.hasSuffix("k")
    let digits = kilo ? String(raw.dropLast()) : raw
    let precision = digits.split(separator: ".").dropFirst().first?.count ?? 0
    let formatted = (kilo ? number / 1000 : number).formatted(
        .number.locale(MetricFormat.appLocale).precision(.fractionLength(precision)))
    let unit = parameter == .fxRevTime ? "s" : (table.unit == "msec" ? "ms" : table.unit)
    return unit.isEmpty ? formatted : formatted + (kilo ? " k" : " ") + unit
}
