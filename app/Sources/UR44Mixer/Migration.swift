import EasyKit
import Foundation

@MainActor enum AppMigration {
    nonisolated static let current = "de.sakros.EasyMacDSP"
    nonisolated static let sources: [(domain: String, marker: String)] = [
        ("com.s4kr0s.EasyMacDSP", "EasyMacDSP.migrated.com.s4kr0s"),
        ("local.ur44mixer", "EasyMacDSP.migrated.local.ur44mixer"),
    ]

    @discardableResult
    static func run(support: URL, currentDomain: String = current, sources: [(domain: String, marker: String)] = sources) -> URL {
        let legacy = support.appendingPathComponent("UR44 Mixer", isDirectory: true), target = support.appendingPathComponent("EasyMacDSP", isDirectory: true)
        var failed = false
        if FileManager.default.fileExists(atPath: target.path) { merge(legacy, into: target, clashes: support.appendingPathComponent("UR44 Mixer (not imported)", isDirectory: true)) }
        for source in sources {
            do { try LegacyMigration.run(oldDomain: source.domain, newDomain: currentDomain, folders: [.init(from: legacy, to: target)], marker: source.marker) }
            catch { NSLog("EasyMacDSP migration from %@ failed: %@", source.domain, error.localizedDescription); failed = true }
        }
        return sceneRoot(target: target, legacy: legacy, failed: failed)
    }

    static func merge(_ from: URL, into: URL, clashes: URL) {
        let fm = FileManager.default; guard let items = try? fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent, dest = into.appendingPathComponent(name)
            var isDir: ObjCBool = false, destIsDir: ObjCBool = false
            fm.fileExists(atPath: item.path, isDirectory: &isDir)
            if !fm.fileExists(atPath: dest.path, isDirectory: &destIsDir) { try? fm.moveItem(at: item, to: dest) }
            else if isDir.boolValue && destIsDir.boolValue { merge(item, into: dest, clashes: clashes.appendingPathComponent(name, isDirectory: true)) }
            else if (try? fm.createDirectory(at: clashes, withIntermediateDirectories: true)) != nil, !fm.fileExists(atPath: clashes.appendingPathComponent(name).path) {
                try? fm.moveItem(at: item, to: clashes.appendingPathComponent(name))
            }
        }
        rmdir(from.path)
    }

    static func sceneRoot(target: URL, legacy: URL, failed: Bool) -> URL {
        let fm = FileManager.default
        return failed && !fm.fileExists(atPath: target.path) && fm.fileExists(atPath: legacy.path) ? legacy : target
    }
}
