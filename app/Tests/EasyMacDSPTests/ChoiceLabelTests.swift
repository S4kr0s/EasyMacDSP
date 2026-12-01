import Foundation
import Testing
import UR44Kit
@testable import EasyMacDSP

/// The device tables' word choices (menus such as Mic Position or Chorus / Vibrato) are shown through `parameterLabel`:
/// each one is either localized (with a German entry) or a name the UR44 itself shows.
@Suite struct ChoiceLabelTests {
    /// Names kept as the UR44 shows them: ALL-CAPS labels, cabinet models, pan positions, Sweet Spot presets and
    /// line levels (+4dBu, -10dBV).
    static func keptName(_ v: String) -> Bool {
        v == v.uppercased() || v.range(of: #"^[A-Z]{2} \d+x\d+$"#, options: .regularExpression) != nil
            || v.range(of: #"^(L|R)\d+$|^C$"#, options: .regularExpression) != nil
            || v.range(of: #"^(Raw|Vintage|Modern)\d$"#, options: .regularExpression) != nil
            || v.range(of: #"^[-+]\d+dB(u|V)$"#, options: .regularExpression) != nil
    }

    static var words: Set<String> {
        var out: Set<String> = []
        for (id, index) in paramDisplayTable {
            for (step, v) in displayTables[index].values.enumerated() where !v.isEmpty && displayNumber(id, step) == nil { out.insert(v) }
        }
        return out
    }

    @Test func everyTableWordIsLocalizedOrAKeptName() {
        let missed = Self.words.filter { choiceLabel($0) == nil && !Self.keptName($0) }
        #expect(missed.isEmpty, "shown in English: \(missed.sorted())")
        #expect(Self.words.contains("Center") && Self.words.contains("Cho"))
    }

    @Test func everyLocalizedWordHasAGermanEntry() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/de.lproj/Localizable.strings")
        let german = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for word in Self.words { if let key = choiceLabel(word) { #expect(german[key] != nil, "no German entry for \(key)") } }
    }
}
