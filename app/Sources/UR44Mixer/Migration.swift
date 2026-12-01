import EasyKit
import Foundation

/// Moves settings and scenes from earlier builds into `de.sakros.EasyMacDSP`.
///
/// Earlier builds used two preference domains: `local.ur44mixer` ("UR44 Mixer", scenes in
/// `~/Library/Application Support/UR44 Mixer`) and `com.s4kr0s.EasyMacDSP` (scenes already in
/// `…/EasyMacDSP`). Each source has its own marker so a user who already ran one migration still
/// gets the other. Values already in the current domain win, then `com.s4kr0s.EasyMacDSP`, then
/// `local.ur44mixer` (LegacyMigration never overwrites an existing key).
@MainActor enum AppMigration {
    nonisolated static let current = "de.sakros.EasyMacDSP"
    nonisolated static let sources: [(domain: String, marker: String)] = [
        ("com.s4kr0s.EasyMacDSP", "EasyMacDSP.migrated.com.s4kr0s"),
        // Not EasyKit's default marker: the com.s4kr0s build wrote "EasyKit.migrated" into its own domain, and
        // that key is copied over with its settings, which would skip this source.
        ("local.ur44mixer", "EasyMacDSP.migrated.local.ur44mixer"),
    ]

    /// Returns the folder scenes live in: the new one, or the legacy one when moving it failed.
    @discardableResult
    static func run(support: URL, currentDomain: String = current,
                    sources: [(domain: String, marker: String)] = sources) -> URL {
        let legacy = support.appendingPathComponent("UR44 Mixer", isDirectory: true)
        let target = support.appendingPathComponent("EasyMacDSP", isDirectory: true)
        var failed = false
        // Both legacy builds' folders can exist (local.ur44mixer used "UR44 Mixer", com.s4kr0s already
        // "EasyMacDSP"): move the older files over first, so the folder move below never fails on a taken name.
        // Older scenes whose names are taken go to "UR44 Mixer (not imported)" at once, so a later launch never
        // brings one back (after the user deleted the newer scene of that name); a move that fails stays for the
        // next launch.
        if FileManager.default.fileExists(atPath: target.path) {
            merge(legacy, into: target, clashes: support.appendingPathComponent("UR44 Mixer (not imported)", isDirectory: true))
        }
        for source in sources {
            do {
                try LegacyMigration.run(oldDomain: source.domain, newDomain: currentDomain,
                                        folders: [.init(from: legacy, to: target)], marker: source.marker)
            } catch {
                NSLog("EasyMacDSP migration from %@ failed: %@", source.domain, error.localizedDescription)
                failed = true
            }
        }
        return sceneRoot(target: target, legacy: legacy, failed: failed)
    }

    /// Moves each item of `from` that `into` lacks, merging folders both have; a file whose name is taken moves to
    /// the same place under `clashes` (nothing is overwritten or deleted). Removes `from` if it ends up empty.
    static func merge(_ from: URL, into: URL, clashes: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent
            let dest = into.appendingPathComponent(name)
            var isDir: ObjCBool = false, destIsDir: ObjCBool = false
            fm.fileExists(atPath: item.path, isDirectory: &isDir)
            if !fm.fileExists(atPath: dest.path, isDirectory: &destIsDir) {
                try? fm.moveItem(at: item, to: dest)
            } else if isDir.boolValue && destIsDir.boolValue {
                merge(item, into: dest, clashes: clashes.appendingPathComponent(name, isDirectory: true))
            } else if (try? fm.createDirectory(at: clashes, withIntermediateDirectories: true)) != nil,
                      !fm.fileExists(atPath: clashes.appendingPathComponent(name).path) {
                try? fm.moveItem(at: item, to: clashes.appendingPathComponent(name))
            }
        }
        rmdir(from.path)                                   // only when empty: never deletes a file saved meanwhile
    }

    /// Where scenes are after all sources ran: the new folder once it exists (a later source may have moved them
    /// after an earlier one failed), else the legacy one when a move failed, so scenes stay reachable and the
    /// destination stays free for a retry.
    static func sceneRoot(target: URL, legacy: URL, failed: Bool) -> URL {
        let fm = FileManager.default
        return failed && !fm.fileExists(atPath: target.path) && fm.fileExists(atPath: legacy.path) ? legacy : target
    }
}
