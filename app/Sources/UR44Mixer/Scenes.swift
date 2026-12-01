import AppKit
import Observation

/// Scenes are plain JSON files in ~/Library/Application Support/EasyMacDSP/Scenes.
/// They are this app's own; the UR44's built-in scene memory is not read or written.
@MainActor
@Observable
final class SceneStore {
    struct Entry: Identifiable, Equatable {
        let id: URL
        let name: String
        let values: [String: [Int]]
    }
    private struct File: Codable { var name: String; var saved: Date; var values: [String: [Int]] }

    private(set) var entries: [Entry] = []
    let directory: URL

    init(appSupport: URL) {
        directory = appSupport.appendingPathComponent("Scenes", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        reload()
    }

    func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        entries = urls.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url), let f = try? dec.decode(File.self, from: data) else { return nil }
            return Entry(id: url, name: f.name, values: f.values)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func save(name rawName: String, values: [String: [Int]]) {
        let typed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = typed.isEmpty ? unusedDefaultName() : typed
        let safe = Self.fileName(name)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(File(name: name, saved: Date(), values: values)) {
            try? data.write(to: directory.appendingPathComponent(safe + ".json"), options: .atomic)
        }
        reload()
    }

    private static func fileName(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    /// "Scene n" for a save without a name, with the first n that no scene uses yet (a default name never
    /// overwrites a scene, such as one named "Szene 2" by hand or saved in another language).
    private func unusedDefaultName() -> String {
        var n = entries.count + 1
        while true {
            let name = String(localized: "Scene \(n)")
            let file = directory.appendingPathComponent(Self.fileName(name) + ".json")
            if !entries.contains(where: { $0.name == name }) && !FileManager.default.fileExists(atPath: file.path) { return name }
            n += 1
        }
    }

    func delete(_ entry: Entry) {
        try? FileManager.default.trashItem(at: entry.id, resultingItemURL: nil)
        reload()
    }

    func reveal() { NSWorkspace.shared.activateFileViewerSelecting([directory]) }
}
