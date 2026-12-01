import Foundation
import Testing
@testable import EasyMacDSP

/// Runs the migration against throwaway preference domains and a temporary support folder,
/// never against the real `de.sakros.EasyMacDSP` domain.
@MainActor @Suite(.serialized) struct MigrationTests {
    let id = UUID().uuidString
    var current: String { "test.easymacdsp.\(id).current" }
    var s4kr0s: String { "test.easymacdsp.\(id).s4kr0s" }
    var local: String { "test.easymacdsp.\(id).local" }
    var sources: [(domain: String, marker: String)] { [(s4kr0s, "m.s4kr0s"), (local, "m.local")] }
    let defaults = UserDefaults.standard

    func withSupport(_ body: (URL) throws -> Void) rethrows {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("emd-mig-\(id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: support)
            let prefs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
            for d in [current, s4kr0s, local] {
                defaults.removePersistentDomain(forName: d)
                CFPreferencesAppSynchronize(d as CFString)
                try? FileManager.default.removeItem(at: prefs.appendingPathComponent("\(d).plist"))
            }
        }
        try body(support)
    }

    /// A legacy scenes folder that is a link to the new one is left alone: nothing moves to "not imported"
    /// (contentsOfDirectory does not follow the link, so merge has nothing to move).
    @Test func legacyFolderLinkedToTheNewOneMovesNothing() throws {
        try withSupport { support in
            let fm = FileManager.default
            let target = support.appendingPathComponent("EasyMacDSP/Scenes", isDirectory: true)
            let legacy = support.appendingPathComponent("UR44 Mixer/Scenes", isDirectory: true)
            let clashes = support.appendingPathComponent("UR44 Mixer (not imported)", isDirectory: true)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: target.appendingPathComponent("Live.json"))
            try fm.createSymbolicLink(at: legacy, withDestinationURL: target)
            AppMigration.merge(legacy, into: target, clashes: clashes)
            #expect(fm.fileExists(atPath: target.appendingPathComponent("Live.json").path))
            #expect(!fm.fileExists(atPath: clashes.path))
        }
    }

    @Test func firstUpgradeMovesScenesAndPrefersNewerDomain() throws {
        try withSupport { support in
            defaults.setPersistentDomain(["uiScale": 1.0, "editorTab": "eq", "onlyLocal": 1], forName: local)
            defaults.setPersistentDomain(["uiScale": 1.25], forName: s4kr0s)
            let scenes = support.appendingPathComponent("UR44 Mixer/Scenes", isDirectory: true)
            try FileManager.default.createDirectory(at: scenes, withIntermediateDirectories: true)
            let scene = #"{"name": "Live", "saved": "2025-06-01T12:00:00Z", "values": {"mix1.fader": [90, 100]}}"#
            try Data(scene.utf8).write(to: scenes.appendingPathComponent("Live.json"))

            let root = AppMigration.run(support: support, currentDomain: current, sources: sources)

            #expect(root.lastPathComponent == "EasyMacDSP")
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Scenes/Live.json").path))
            // The upgraded app lists the scene, not only the file.
            let listed = SceneStore(appSupport: root).entries
            #expect(listed.map(\.name) == ["Live"] && listed.first?.values == ["mix1.fader": [90, 100]])
            let prefs = defaults.persistentDomain(forName: current) ?? [:]
            #expect(prefs["uiScale"] as? Double == 1.25)       // com.s4kr0s wins over local.ur44mixer
            #expect(prefs["editorTab"] as? String == "eq")
            #expect(prefs["onlyLocal"] as? Int == 1)
            #expect(prefs["m.s4kr0s"] as? Bool == true && prefs["m.local"] as? Bool == true)
        }
    }

    /// Scenes from both legacy builds: the older "UR44 Mixer" ones join the com.s4kr0s build's "EasyMacDSP" ones;
    /// a file whose name is taken stays in the old folder, never overwritten.
    @Test func scenesFromBothLegacyFoldersAreListed() throws {
        try withSupport { support in
            defaults.setPersistentDomain(["uiScale": 1.0], forName: local)
            let fm = FileManager.default
            func save(_ folder: String, _ name: String, _ value: Int) throws {
                let dir = support.appendingPathComponent("\(folder)/Scenes", isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let json = #"{"name": "\#(name)", "saved": "2025-06-01T12:00:00Z", "values": {"mix1.fader": [\#(value)]}}"#
                try Data(json.utf8).write(to: dir.appendingPathComponent("\(name).json"))
            }
            try save("UR44 Mixer", "Old", 1); try save("UR44 Mixer", "Both", 2)
            try save("EasyMacDSP", "New", 3); try save("EasyMacDSP", "Both", 4)

            let root = AppMigration.run(support: support, currentDomain: current, sources: sources)

            let listed = SceneStore(appSupport: root).entries
            #expect(Set(listed.map(\.name)) == ["Old", "New", "Both"])
            #expect(listed.first { $0.name == "Both" }?.values == ["mix1.fader": [4]])
            let kept = support.appendingPathComponent("UR44 Mixer (not imported)/Scenes/Both.json")
            #expect(fm.fileExists(atPath: kept.path) && !fm.fileExists(atPath: support.appendingPathComponent("UR44 Mixer").path))
            // Deleting the newer "Both" never brings the older one back on the next launch.
            try fm.removeItem(at: root.appendingPathComponent("Scenes/Both.json"))
            AppMigration.run(support: support, currentDomain: current, sources: sources)
            #expect(!SceneStore(appSupport: root).entries.map(\.name).contains("Both"))
        }
    }

    /// A scene whose move fails (the new folder not writable) stays in "UR44 Mixer" for the next launch, which
    /// imports it once the folder is writable again.
    @Test func failedSceneMoveIsTriedAgain() throws {
        try withSupport { support in
            defaults.setPersistentDomain(["uiScale": 1.0], forName: local)
            let fm = FileManager.default
            let old = support.appendingPathComponent("UR44 Mixer/Scenes", isDirectory: true)
            let new = support.appendingPathComponent("EasyMacDSP/Scenes", isDirectory: true)
            for dir in [old, new] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            func save(_ dir: URL, _ name: String, _ value: Int) throws {
                let json = #"{"name": "\#(name)", "saved": "2025-06-01T12:00:00Z", "values": {"mix1.fader": [\#(value)]}}"#
                try Data(json.utf8).write(to: dir.appendingPathComponent("\(name).json"))
            }
            try save(old, "Only", 1); try save(old, "Both", 2); try save(new, "Both", 3)
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: new.path)
            AppMigration.run(support: support, currentDomain: current, sources: sources)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: new.path)
            #expect(fm.fileExists(atPath: old.appendingPathComponent("Only.json").path))
            // The user deletes the newer "Both" before the next launch: the older one never comes back.
            try fm.removeItem(at: new.appendingPathComponent("Both.json"))
            let root = AppMigration.run(support: support, currentDomain: current, sources: sources)
            #expect(SceneStore(appSupport: root).entries.map(\.name) == ["Only"])
        }
    }

    @Test func alreadyMigratedFromOneDomainStillGetsTheOther() {
        withSupport { support in
            // An install that ran the local.ur44mixer migration under its old marker only.
            defaults.setPersistentDomain(["uiScale": 1.5, "m.local": true], forName: current)
            defaults.setPersistentDomain(["uiScale": 1.0, "midiBindings": "x"], forName: s4kr0s)
            AppMigration.run(support: support, currentDomain: current, sources: sources)
            let prefs = defaults.persistentDomain(forName: current) ?? [:]
            #expect(prefs["uiScale"] as? Double == 1.5)         // existing value kept
            #expect(prefs["midiBindings"] as? String == "x")    // unique value arrives
        }
    }

    @Test func rerunChangesNothing() {
        withSupport { support in
            defaults.setPersistentDomain(["uiScale": 1.0], forName: local)
            AppMigration.run(support: support, currentDomain: current, sources: sources)
            let first = defaults.persistentDomain(forName: current) as NSDictionary?
            defaults.setPersistentDomain(["uiScale": 2.0, "late": 1], forName: local)
            AppMigration.run(support: support, currentDomain: current, sources: sources)
            #expect(defaults.persistentDomain(forName: current) as NSDictionary? == first)
        }
    }

    /// One source failed but another moved the scenes: the new folder is used. Still not moved: the legacy one.
    @Test func sceneRootFollowsWhereTheScenesAre() throws {
        try withSupport { support in
            let legacy = support.appendingPathComponent("UR44 Mixer"), target = support.appendingPathComponent("EasyMacDSP")
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            #expect(AppMigration.sceneRoot(target: target, legacy: legacy, failed: true) == legacy)
            try FileManager.default.moveItem(at: legacy, to: target)   // a later source moved them
            #expect(AppMigration.sceneRoot(target: target, legacy: legacy, failed: true) == target)
            #expect(AppMigration.sceneRoot(target: target, legacy: legacy, failed: false) == target)
        }
    }

    @Test func freshInstallHasNothingToMove() {
        withSupport { support in
            let root = AppMigration.run(support: support, currentDomain: current, sources: sources)
            #expect(root.lastPathComponent == "EasyMacDSP")
            #expect(!FileManager.default.fileExists(atPath: support.appendingPathComponent("UR44 Mixer").path))
        }
    }

    /// The com.s4kr0s build already ran EasyKit's migration and kept its marker: local.ur44mixer still migrates.
    @Test func olderBuildsMarkerDoesNotSkipTheLegacyDomain() {
        withSupport { support in
            defaults.setPersistentDomain(["onlyLocal": 1], forName: local)
            defaults.setPersistentDomain(["uiScale": 1.25, "EasyKit.migrated": true], forName: s4kr0s)
            let production = AppMigration.sources.map(\.marker)
            AppMigration.run(support: support, currentDomain: current, sources: [(s4kr0s, production[0]), (local, production[1])])
            let migrated = defaults.persistentDomain(forName: current) ?? [:]
            #expect(migrated["onlyLocal"] as? Int == 1)
            #expect(migrated["uiScale"] as? Double == 1.25)
        }
    }

    /// Saving without a name never overwrites a scene that already has the default name.
    @Test func defaultSceneNameIsUnused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SceneStore(appSupport: root)
        store.save(name: String(localized: "Scene 2"), values: ["a": [1]])
        store.save(name: " ", values: ["a": [2]])
        #expect(store.entries.map(\.name) == [String(localized: "Scene 2"), String(localized: "Scene 3")])
        #expect(store.entries.first?.values == ["a": [1]])
    }
}
