import Foundation
import Testing
@testable import EasyMacDSP

@MainActor @Suite struct VirtualDevicesTests {
    func fixture(_ name: String, short: String?, build: Int = 1) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("emd-vd-\(UUID().uuidString)/with space")
        let url = root.appendingPathComponent(name)
        if let short {
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let info: NSDictionary = ["CFBundleShortVersionString": short, "CFBundleVersion": "\(build)"]
            info.write(to: url.appendingPathComponent("Contents/Info.plist"), atomically: true)
        }
        return url
    }

    /// The pkg's markers in `hal` (one per install, named after Installer's script runner).
    func marks(_ hal: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: hal.path)) ?? [])
            .filter { $0.hasPrefix(".UR44Virtual.pkg-installing.") }.map { hal.appendingPathComponent($0) }
    }
    func removeMarks(_ hal: URL) { marks(hal).forEach { try? FileManager.default.removeItem(at: $0) } }

    @Test func states() throws {
        let bundled = try fixture("b.driver", short: "1.0.1", build: 9)
        #expect(VirtualDevices(bundled: bundled, installed: try fixture("i.driver", short: nil)).state == .notInstalled)
        #expect(VirtualDevices(bundled: bundled, installed: try fixture("i.driver", short: "1.0.1", build: 9)).state
                == .installed(.init(short: "1.0.1", build: 9)))
        #expect(VirtualDevices(bundled: bundled, installed: try fixture("i.driver", short: "1.0.0", build: 12)).state
                == .updateAvailable(installed: .init(short: "1.0.0", build: 12), bundled: .init(short: "1.0.1", build: 9)))
        #expect(VirtualDevices(bundled: bundled, installed: try fixture("i.driver", short: "1.0.1", build: 8)).state
                == .updateAvailable(installed: .init(short: "1.0.1", build: 8), bundled: .init(short: "1.0.1", build: 9)))
        // A newer plug-in installed by someone else is left alone.
        #expect(VirtualDevices(bundled: bundled, installed: try fixture("i.driver", short: "1.10.0", build: 1)).state
                == .installed(.init(short: "1.10.0", build: 1)))
    }

    @Test func installVerifiesTheRootCopyBeforeReplacing() async throws {
        let bundled = try fixture("UR44 Virtual.driver", short: "1.0.0")
        var commands: [String] = []
        let vd = VirtualDevices(bundled: bundled, installed: try fixture("it's.driver", short: nil),
                                requirement: { _ in #"cdhash H"ab""# }, devicesListed: { 2 }) { commands.append($0); return .done }
        await vd.install()
        let c = try #require(commands.first)
        // The body runs under lockf as `/bin/sh -c '<body>'`, so it is quoted once more.
        func inner(_ s: String) -> String { s.replacingOccurrences(of: "'", with: #"'\''"#) }
        #expect(c.hasPrefix("/bin/mkdir -p ") && c.contains(" && /usr/bin/lockf -s -k -t 3 "))
        #expect(c.contains(inner(VirtualDevices.sh(bundled.path))))
        #expect(c.contains(inner("'\\''s.driver'")))
        let verify = try #require(c.range(of: inner(#"/usr/bin/codesign --verify --strict -R='cdhash H"ab"' "$t/UR44Virtual.driver""#)))
        let replace = try #require(c.range(of: inner(#"/bin/mv "$n/new.driver" '"#)))
        #expect(verify.upperBound < replace.lowerBound)
        #expect(c.hasSuffix(VirtualDevices.restartAudio))
        #expect(vd.message == String(localized: "Virtual devices installed. “UR44 Stream Mix” and “UR44 Chat Mix” are available."))
        #expect(!vd.busy)
    }

    /// Runs codesign; returns its exit status and what it printed on stderr.
    @discardableResult func codesign(_ args: [String]) throws -> (status: Int32, err: String) {
        let p = Process(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = args; p.standardError = err
        try p.run(); p.waitUntilExit()
        return (p.terminationStatus, String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    /// An ad-hoc signed fixture plug-in and a requirement pinning its cdhash (stands in for the team check,
    /// since tests have no Developer ID).
    func signedFixture(_ name: String, short: String) throws -> (URL, String) {
        let url = try fixture(name, short: short)
        try #require(try codesign(["--force", "-s", "-", "-i", "de.sakros.test", url.path]).status == 0)
        let line = try #require(try codesign(["-dvvv", url.path]).err.split(separator: "\n").first { $0.hasPrefix("CDHash=") })
        return (url, "cdhash H\"\(line.dropFirst("CDHash=".count))\"")
    }

    @Test func unsignedPluginIsNeverInstalled() async throws {
        let bundled = try fixture("UR44Virtual.driver", short: "1.0.0")
        #expect(VirtualDevices.signingRequirement(for: bundled, appTeam: "ABCDE12345") == nil)
        let vd = VirtualDevices(bundled: bundled, installed: try fixture("i.driver", short: nil), ownTeam: "ABCDE12345", runAsAdmin: { _ in Issue.record("must not run"); return .done })
        await vd.install()
        #expect(vd.message == String(localized: "The virtual devices inside this copy of EasyMacDSP are not signed by its developer. Nothing was changed."))
    }

    /// Only our own plug-in is accepted: another plug-in signed by the same team gets no requirement.
    @Test func requirementPinsThePluginIdentifier() throws {
        let team = "ABCDE12345", ours = VirtualDevices.driverIdentifier
        #expect(VirtualDevices.requirement(signedIdentifier: ours, signedTeam: team, appTeam: team)
                == "identifier \"de.sakros.EasyMacDSP.UR44Virtual\" and anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"")
        #expect(VirtualDevices.requirement(signedIdentifier: "de.sakros.Other", signedTeam: team, appTeam: team) == nil)
        #expect(VirtualDevices.requirement(signedIdentifier: nil, signedTeam: team, appTeam: team) == nil)
        #expect(VirtualDevices.requirement(signedIdentifier: ours, signedTeam: "ZZZZZ99999", appTeam: team) == nil)
        // The identifier the build gives the plug-in is the pinned one.
        let script = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Scripts/build_driver.sh").standardized, encoding: .utf8)
        #expect(script.contains("<key>CFBundleIdentifier</key><string>\(ours)</string>"))
    }

    @Test func requirementNeedsTheAppsOwnTeam() async throws {
        let (bundled, _) = try signedFixture("UR44Virtual.driver", short: "1.0.0")
        // An ad-hoc build has no team to check against, so whatever plug-in sits in its bundle is never installed.
        #expect(VirtualDevices.signingRequirement(for: bundled, appTeam: nil) == nil)
        // An ad-hoc plug-in has no team, so a Developer ID app refuses it too.
        #expect(VirtualDevices.signingRequirement(for: bundled, appTeam: "ABCDE12345") == nil)
        let dev = VirtualDevices(bundled: bundled, installed: try fixture("i.driver", short: nil), ownTeam: nil, runAsAdmin: { _ in Issue.record("must not run"); return .done })
        await dev.install()
        #expect(dev.message?.contains("Scripts/install_driver.sh") == true)
    }

    /// Runs the real install command through /bin/sh as this user (chown and the audio restart stubbed out).
    @Test func installCommandCopiesOnlyAVerifiedPlugin() async throws {
        func sh(_ command: String, chown: String = "/usr/bin/true", moveIn: String? = nil, restore: String? = nil) -> VirtualDevices.Outcome {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            var c = command.replacingOccurrences(of: "/usr/sbin/chown -R root:wheel", with: chown)
                           .replacingOccurrences(of: VirtualDevices.restartAudio, with: "/usr/bin/true")
            // The body sits inside `/bin/sh -c '…'`, so the substitute's single quotes are quoted once more.
            if let moveIn { c = c.replacingOccurrences(of: #"/bin/mv "$n/new.driver""#, with: moveIn.replacingOccurrences(of: "'", with: #"'\''"#)) }
            if let restore { c = c.replacingOccurrences(of: #"/bin/mv "$n/old.driver""#, with: restore) }
            p.arguments = ["-c", c]
            p.standardError = Pipe()
            do { try p.run() } catch { return .failed("\(error)") }
            p.waitUntilExit()
            return p.terminationStatus == 0 ? .done : .failed("exit \(p.terminationStatus)")
        }
        let (bundled, req) = try signedFixture("UR44 Virtual.driver", short: "1.0.1")
        let installed = try fixture("it's.driver", short: "1.0.0")
        let hal = installed.deletingLastPathComponent()
        let lockFile = hal.appendingPathComponent(".UR44Virtual.lock")
        func leftovers() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: hal.path).filter { $0.hasPrefix(".UR44Virtual.") && $0 != lockFile.lastPathComponent }
        }
        func vd(_ chown: String = "/usr/bin/true", moveIn: String? = nil, restore: String? = nil) -> VirtualDevices {
            VirtualDevices(bundled: bundled, installed: installed, requirement: { _ in req }, devicesListed: { 2 },
                           runAsAdmin: { sh($0, chown: chown, moveIn: moveIn, restore: restore) })
        }
        let old = VirtualDevices.State.updateAvailable(installed: .init(short: "1.0.0", build: 1), bundled: .init(short: "1.0.1", build: 1))

        // The staged copy fails (as when the disk fills): the installed plug-in stays and nothing is left behind.
        let full = vd("/usr/bin/false"); await full.install()
        #expect(try full.state == old && leftovers().isEmpty)

        // Moving the new copy in fails after the old one was moved aside: the old one goes back.
        let stuck = vd(moveIn: "/usr/bin/false"); await stuck.install()
        #expect(try stuck.state == old && leftovers().isEmpty)

        // Neither the new copy nor the old one can be moved in (a failing disk): the old one is kept, not deleted.
        let lost = vd(moveIn: "/usr/bin/false", restore: "/usr/bin/false"); await lost.install()
        let kept = try leftovers()
        #expect(lost.state == .notInstalled && kept.count == 1)
        let backup = hal.appendingPathComponent(kept.first ?? "-").appendingPathComponent("old.driver")
        #expect(FileManager.default.fileExists(atPath: backup.appendingPathComponent("Contents/Info.plist").path))
        try FileManager.default.moveItem(at: backup, to: installed)
        try FileManager.default.removeItem(at: backup.deletingLastPathComponent())
        #expect(try leftovers().isEmpty)

        // The .pkg puts its own plug-in there between moving the old one aside and moving the new one in:
        // the pkg's copy stays (nothing nested inside it) and the install reports a failure.
        let pkgCopy = try fixture("pkg.driver", short: "2.0.0")
        let race = vd(moveIn: "/usr/bin/ditto \(VirtualDevices.sh(pkgCopy.path)) \(VirtualDevices.sh(installed.path)) && /bin/mv \"$n/new.driver\"")
        await race.install()
        #expect(race.state == .installed(.init(short: "2.0.0", build: 1)))
        #expect(!FileManager.default.fileExists(atPath: installed.appendingPathComponent("new.driver").path))
        #expect(try race.message?.contains("Copy Diagnostics") == true && leftovers().isEmpty)
        try FileManager.default.removeItem(at: installed)
        try FileManager.default.copyItem(at: try fixture("old.driver", short: "1.0.0"), to: installed)

        // Another install or removal holds the lock (a running lockf): nothing changes, and its lock is not taken.
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        holder.arguments = ["-k", lockFile.path, "/bin/sleep", "30"]
        try holder.run()
        defer { holder.terminate() }
        let flagged = hal.appendingPathComponent("held")
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/sh")
        probe.arguments = ["-c", "until ! /usr/bin/lockf -s -k -t 0 \(VirtualDevices.sh(lockFile.path)) /usr/bin/true; do sleep 0.05; done; touch \(VirtualDevices.sh(flagged.path))"]
        try probe.run(); probe.waitUntilExit()
        #expect(FileManager.default.fileExists(atPath: flagged.path))
        let busy = vd(); await busy.install()
        #expect(try busy.state == old && leftovers().isEmpty)
        holder.terminate(); holder.waitUntilExit()

        // Write bits the bundle's copy carries are not installed (signature checks ignore file modes).
        let plist = bundled.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: plist.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: bundled.appendingPathComponent("Contents").path)
        func acl(_ url: URL) throws -> String {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ls"); p.arguments = ["-led", url.path]
            let out = Pipe(); p.standardOutput = out; try p.run(); p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        let grant = Process(); grant.executableURL = URL(fileURLWithPath: "/bin/chmod")
        grant.arguments = ["+a", "everyone allow write,append,delete", plist.path]
        try grant.run(); grant.waitUntilExit()
        #expect(try acl(plist).contains("allow write"))
        let ok = vd(); await ok.install()
        #expect(try !acl(installed.appendingPathComponent("Contents/Info.plist")).contains("allow"))
        #expect(try ok.state == .installed(.init(short: "1.0.1", build: 1)) && leftovers().isEmpty)
        for item in ["Contents", "Contents/Info.plist"] {
            let mode = try #require(FileManager.default.attributesOfItem(atPath: installed.appendingPathComponent(item).path)[.posixPermissions] as? Int)
            #expect(mode & 0o022 == 0, "\(item) is writable by others: \(String(mode, radix: 8))")
        }

        // Swapped after the check in the app: root's copy fails the pinned requirement and nothing is replaced.
        try FileManager.default.removeItem(at: installed)
        try FileManager.default.copyItem(at: try fixture("old.driver", short: "1.0.0"), to: installed)
        let info = NSMutableDictionary(contentsOf: bundled.appendingPathComponent("Contents/Info.plist"))!
        info["CFBundleShortVersionString"] = "9.9.9"
        info.write(to: bundled.appendingPathComponent("Contents/Info.plist"), atomically: true)
        let swapped = vd(); await swapped.install()
        #expect(swapped.state == .updateAvailable(installed: .init(short: "1.0.0", build: 1), bundled: .init(short: "9.9.9", build: 1)))
        #expect(try swapped.message?.contains("Copy Diagnostics") == true && leftovers().isEmpty)

        // A Mac without a HAL folder yet: the first install creates it (lockf needs it for the lock file).
        let fresh = hal.appendingPathComponent("fresh/HAL/UR44Virtual.driver")
        info["CFBundleShortVersionString"] = "1.0.1"
        info.write(to: bundled.appendingPathComponent("Contents/Info.plist"), atomically: true)
        let first = VirtualDevices(bundled: bundled, installed: fresh, requirement: { _ in req }, devicesListed: { 2 }, runAsAdmin: { sh($0) })
        await first.install()
        #expect(first.state == .installed(.init(short: "1.0.1", build: 1)))
    }

    /// Remove when coreaudiod cannot be restarted: the plug-in is gone, so Setup says it was removed and asks for a
    /// restart instead of reporting a failure.
    @Test func removalWithAFailedAudioRestartSaysRemoved() async throws {
        let installed = try fixture("UR44Virtual.driver", short: "1.0.0")
        let vd = VirtualDevices(bundled: nil, installed: installed, devicesListed: { 2 }, settle: .milliseconds(100)) { _ in
            try? FileManager.default.removeItem(at: installed)
            return .failed("killall: no matching processes")
        }
        await vd.remove()
        let removed = String(localized: "Virtual devices removed, but the audio system did not restart. Restart the Mac to unload them.")
        #expect(vd.message == removed)
        // coreaudiod down: nothing is listed, and the restart advice still stands.
        let down = try fixture("UR44Virtual.driver", short: "1.0.0")
        let none = VirtualDevices(bundled: nil, installed: down, devicesListed: { 0 }, settle: .milliseconds(100)) { _ in
            try? FileManager.default.removeItem(at: down)
            return .failed("killall: no matching processes")
        }
        await none.remove()
        #expect(none.message == removed)
        #expect(none.changes == 1)
        // Nothing removed: still a failure.
        let kept = try fixture("UR44Virtual.driver", short: "1.0.0")
        let failed = VirtualDevices(bundled: nil, installed: kept, devicesListed: { 2 }) { _ in .failed("osascript") }
        await failed.remove()
        #expect(failed.message == String(localized: "That did not work. Copy Diagnostics (Help menu) has the details."))
    }

    /// Install or update whose audio restart failed: the new plug-in is in place, so Setup says so and asks for a
    /// restart; a failure before the copy is still reported as one.
    @Test func installWithAFailedAudioRestartSaysInstalled() async throws {
        let bundled = try fixture("UR44Virtual.driver", short: "1.0.1")
        let installed = try fixture("i.driver", short: "1.0.0")
        let vd = VirtualDevices(bundled: bundled, installed: installed, requirement: { _ in "r" }, devicesListed: { 0 },
                                settle: .milliseconds(100)) { _ in
            try? FileManager.default.removeItem(at: installed)
            try? FileManager.default.copyItem(at: bundled, to: installed)
            return .failed("killall: no matching processes")
        }
        await vd.install()
        #expect(vd.message == String(localized: "Virtual devices installed, but the audio system did not restart. Restart the Mac to load them."))
        let old = try fixture("j.driver", short: "1.0.0")
        let failed = VirtualDevices(bundled: bundled, installed: old, requirement: { _ in "r" }, devicesListed: { 2 }) { _ in .failed("codesign") }
        await failed.install()
        #expect(failed.message == String(localized: "That did not work. Copy Diagnostics (Help menu) has the details."))
    }

    @Test func devicesThatNeverAppearAreReported() async throws {
        let vd = VirtualDevices(bundled: try fixture("UR44Virtual.driver", short: "1.0.0"), installed: try fixture("i.driver", short: nil),
                                requirement: { _ in "r" }, devicesListed: { 0 }, settle: .milliseconds(300)) { _ in .done }
        await vd.install()
        #expect(vd.message?.contains("Restart the Mac") == true)
        let gone = VirtualDevices(bundled: nil, installed: try fixture("i.driver", short: "1.0.0"),
                                  devicesListed: { 2 }, settle: .milliseconds(300)) { _ in .done }
        await gone.remove()
        #expect(gone.message?.contains("still listed") == true)
        // Only one of the two left over after Remove still asks for a restart; so does half an install.
        let half = VirtualDevices(bundled: nil, installed: try fixture("i.driver", short: "1.0.0"),
                                  devicesListed: { 1 }, settle: .milliseconds(300)) { _ in .done }
        await half.remove()
        #expect(half.message?.contains("still listed") == true)
        let halfIn = VirtualDevices(bundled: try fixture("UR44Virtual.driver", short: "1.0.0"), installed: try fixture("i.driver", short: nil),
                                    requirement: { _ in "r" }, devicesListed: { 1 }, settle: .milliseconds(300)) { _ in .done }
        await halfIn.install()
        #expect(halfIn.message?.contains("Restart the Mac") == true)
    }

    @Test func cancelAndFailureLeaveAMessage() async throws {
        let installed = try fixture("i.driver", short: "1.0.0")
        let cancelled = VirtualDevices(bundled: nil, installed: installed, runAsAdmin: { _ in .cancelled })
        await cancelled.remove()
        #expect(cancelled.state == .installed(.init(short: "1.0.0", build: 1)))
        #expect(cancelled.message == String(localized: "Cancelled. Nothing was changed."))
        let failed = VirtualDevices(bundled: nil, installed: installed, runAsAdmin: { _ in .failed("disk full") })
        await failed.remove()
        #expect(failed.message == String(localized: "That did not work. Copy Diagnostics (Help menu) has the details."))
        let noBundle = VirtualDevices(bundled: nil, installed: try fixture("x.driver", short: nil), runAsAdmin: { _ in Issue.record("must not run"); return .done })
        await noBundle.install()
        #expect(noBundle.message != nil)
    }

    @Test func removeForgetsTheReceipt() async throws {
        var cmd = ""
        let vd = VirtualDevices(bundled: nil, installed: try fixture("i.driver", short: "1.0.0"), devicesListed: { 0 }, runAsAdmin: { cmd = $0; return .done })
        await vd.remove()
        #expect(cmd.contains("pkgutil --forget de.sakros.EasyMacDSP.UR44Virtual"))
    }

    /// The pkg's preinstall holds Setup's lock until postinstall removes its marker, so Setup cannot swap the
    /// plug-in while Installer writes the payload.
    @Test func pkgHoldsTheLockWhileItInstalls() async throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let hal = target.appendingPathComponent("Library/Audio/Plug-Ins/HAL")
        func run(_ exe: String, _ args: [String]) throws -> Int32 {
            let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit(); return p.terminationStatus
        }
        func lockFree() throws -> Bool {
            try run("/usr/bin/lockf", ["-s", "-k", "-t", "0", hal.appendingPathComponent(".UR44Virtual.lock").path, "/usr/bin/true"]) == 0
        }
        // Setup holds the lock when the pkg starts: preinstall waits for it instead of going on.
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        let setup = Process()
        setup.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        // The stand-in holds the lock until the test removes `busy` (no fixed time: other tests may hold up the main
        // actor for seconds).
        let busy = target.appendingPathComponent("setup-busy")
        try Data().write(to: busy)
        defer { try? FileManager.default.removeItem(at: busy) }
        setup.arguments = ["-k", hal.appendingPathComponent(".UR44Virtual.lock").path, "/bin/sh", "-c",
                           "while [ -e \"$0\" ]; do /bin/sleep 0.05; done", busy.path]
        try setup.run()
        var tries = 0
        while try lockFree(), tries < 200 { tries += 1; try await Task.sleep(for: .milliseconds(25)) }
        #expect(try !lockFree() && setup.isRunning)
        let pre = Process()
        pre.executableURL = URL(fileURLWithPath: "/bin/sh")
        pre.arguments = [scripts.appendingPathComponent("preinstall").path, "pkg", "/", target.path, "/"]
        pre.standardError = FileHandle.nullDevice
        try pre.run()
        try await Task.sleep(for: .milliseconds(500))
        #expect(pre.isRunning)      // preinstall waits while Setup holds the lock
        try FileManager.default.removeItem(at: busy)
        let status = await Task.detached { pre.waitUntilExit(); return pre.terminationStatus }.value
        #expect(status == 0)
        #expect(!setup.isRunning)   // preinstall went on only after Setup let go
        #expect(FileManager.default.fileExists(atPath: hal.appendingPathComponent(".UR44Virtual.pkg-locked.\(getpid())").path))
        #expect(try !lockFree())
        // Setup's install now fails without touching anything.
        let installed = hal.appendingPathComponent("UR44Virtual.driver")
        let vd = VirtualDevices(bundled: try fixture("b.driver", short: "1.0.1"), installed: installed,
                                requirement: { _ in "r" }, devicesListed: { 2 }, runAsAdmin: { c in
            (try? run("/bin/sh", ["-c", c.replacingOccurrences(of: VirtualDevices.restartAudio, with: "/usr/bin/true")])) == 0 ? .done : .failed("busy")
        })
        await vd.install()
        #expect(vd.state == .notInstalled)
        // What postinstall does first: the helper lets go.
        #expect(marks(hal).count == 1)
        removeMarks(hal)
        tries = 0
        while try !lockFree(), tries < 40 { tries += 1; try await Task.sleep(for: .milliseconds(100)) }
        #expect(try lockFree())
    }

    /// Two pkg installs at once, both waiting before either helper has the lock: only the one whose own helper
    /// holds it goes on; the other fails rather than writing alongside it.
    @Test func secondPkgInstallWaitsForItsOwnLock() async throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let hal = target.appendingPathComponent("Library/Audio/Plug-Ins/HAL")
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        defer { removeMarks(hal) }
        // The 2-minute waits shortened to a second or two, and the helpers slowed so both installs are waiting
        // before the first one takes the lock.
        let original = try String(contentsOf: scripts.appendingPathComponent("preinstall"), encoding: .utf8)
        #expect(original.contains(#"'/usr/bin/touch "$2"; i=0"#))
        let script = original.replacingOccurrences(of: "-t 120", with: "-t 1").replacingOccurrences(of: "-lt 1250", with: "-lt 15")
            .replacingOccurrences(of: #"'/usr/bin/touch "$2"; i=0"#, with: #"'/bin/sleep 0.5; /usr/bin/touch "$2"; i=0"#)
        let short = target.appendingPathComponent("preinstall-short")
        try script.write(to: short, atomically: true, encoding: .utf8)
        // Stand-ins for two Installer script runners: each runs preinstall, notes its exit status, stays alive.
        func runner(_ status: URL) throws -> Process {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "/bin/sh \"$0\" pkg / \"$1\" / >/dev/null 2>&1; echo $? > \"$2\"; exec /bin/sleep 60",
                           short.path, target.path, status.path]
            try p.run(); return p
        }
        func status(_ url: URL) async -> String? {
            for _ in 0..<100 {
                if let s = try? String(contentsOf: url, encoding: .utf8), s.hasSuffix("\n") { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return nil
        }
        let s1 = target.appendingPathComponent("status1"), s2 = target.appendingPathComponent("status2")
        let first = try runner(s1), second = try runner(s2)
        defer { [first, second].filter(\.isRunning).forEach { $0.terminate() } }
        let results = [await status(s1), await status(s2)]
        #expect(results.filter { $0 == "0" }.count == 1, "\(results)")
        let winner = results[0] == "0" ? first : second
        #expect(marks(hal).map(\.lastPathComponent) == [".UR44Virtual.pkg-installing.\(winner.processIdentifier)"])
    }

    /// The first install's postinstall frees only its own lock: a second install still waiting keeps its marker, so
    /// its helper takes the lock and holds it while that install writes.
    @Test func postinstallLeavesAWaitingInstallItsMarker() async throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let hal = target.appendingPathComponent("Library/Audio/Plug-Ins/HAL")
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        defer { removeMarks(hal) }
        let pre = try String(contentsOf: scripts.appendingPathComponent("preinstall"), encoding: .utf8)
            .replacingOccurrences(of: "-t 120", with: "-t 15").replacingOccurrences(of: "-lt 1250", with: "-lt 100")
        // postinstall up to the audio restart (which must not run here).
        let post = try String(contentsOf: scripts.appendingPathComponent("postinstall"), encoding: .utf8)
            .components(separatedBy: "# Restart the audio server")[0]
        let preURL = target.appendingPathComponent("preinstall-short"), postURL = target.appendingPathComponent("postinstall-head")
        try pre.write(to: preURL, atomically: true, encoding: .utf8)
        try post.write(to: postURL, atomically: true, encoding: .utf8)
        func runner(_ status: URL) throws -> Process {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "/bin/sh \"$0\" pkg / \"$1\" / >/dev/null 2>&1; echo $? > \"$2\"; exec /bin/sleep 60",
                           preURL.path, target.path, status.path]
            try p.run(); return p
        }
        func status(_ url: URL) async -> String? {
            for _ in 0..<300 {
                if let s = try? String(contentsOf: url, encoding: .utf8), s.hasSuffix("\n") { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return nil
        }
        let s1 = target.appendingPathComponent("status1"), s2 = target.appendingPathComponent("status2")
        let first = try runner(s1)
        defer { first.terminate() }
        #expect(await status(s1) == "0")
        let second = try runner(s2)
        defer { second.terminate() }
        let waiting = hal.appendingPathComponent(".UR44Virtual.pkg-installing.\(second.processIdentifier)")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: waiting.path) { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))      // the second install is now waiting for the lock
        #expect(FileManager.default.fileExists(atPath: waiting.path))
        // The first install finishes: its postinstall runs.
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = [postURL.path, "pkg", "/", target.path, "/"]
        try p.run(); p.waitUntilExit()
        #expect(await status(s2) == "0")
        #expect(marks(hal).map(\.lastPathComponent) == [waiting.lastPathComponent])
        #expect(FileManager.default.fileExists(atPath: hal.appendingPathComponent(".UR44Virtual.pkg-locked.\(second.processIdentifier)").path))
        let probe = Process(); probe.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        probe.arguments = ["-s", "-k", "-t", "0", hal.appendingPathComponent(".UR44Virtual.lock").path, "/usr/bin/true"]
        try probe.run(); probe.waitUntilExit()
        #expect(probe.terminationStatus != 0, "the second install's helper holds the lock")
    }

    /// A failed install (no postinstall) and a retry in the same Installer script runner: the retry takes over the
    /// lock instead of waiting for the failed install's helper, which holds it while the runner lives.
    @Test func retryInTheSameRunnerTakesTheLock() async throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let hal = target.appendingPathComponent("Library/Audio/Plug-Ins/HAL")
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        defer { removeMarks(hal) }
        let pre = try String(contentsOf: scripts.appendingPathComponent("preinstall"), encoding: .utf8)
            .replacingOccurrences(of: "-t 120", with: "-t 3").replacingOccurrences(of: "-lt 1250", with: "-lt 60")
        let preURL = target.appendingPathComponent("preinstall-short")
        try pre.write(to: preURL, atomically: true, encoding: .utf8)
        let status = target.appendingPathComponent("status")
        // One runner: preinstall, (the install fails, no postinstall), preinstall again.
        let runner = Process(); runner.executableURL = URL(fileURLWithPath: "/bin/sh")
        runner.arguments = ["-c", "/bin/sh \"$0\" pkg / \"$1\" / >/dev/null 2>&1; a=$?; /bin/sh \"$0\" pkg / \"$1\" / >/dev/null 2>&1;"
                            + " echo \"$a $?\" > \"$2\"; exec /bin/sleep 60", preURL.path, target.path, status.path]
        try runner.run()
        defer { runner.terminate() }
        var result: String?
        for _ in 0..<300 where result == nil {
            if let s = try? String(contentsOf: status, encoding: .utf8), s.hasSuffix("\n") { result = s.trimmingCharacters(in: .whitespacesAndNewlines) }
            else { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(result == "0 0")
        #expect(marks(hal).map(\.lastPathComponent) == [".UR44Virtual.pkg-installing.\(runner.processIdentifier)"])
        #expect(FileManager.default.fileExists(atPath: hal.appendingPathComponent(".UR44Virtual.pkg-locked.\(runner.processIdentifier)").path))
    }

    /// When Setup keeps the lock past preinstall's wait, preinstall fails so Installer writes nothing.
    @Test func preinstallFailsWhileSetupKeepsTheLock() async throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let hal = target.appendingPathComponent("Library/Audio/Plug-Ins/HAL")
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        // The script with its 2-minute waits shortened to under a second.
        let script = try String(contentsOf: scripts.appendingPathComponent("preinstall"), encoding: .utf8)
            .replacingOccurrences(of: "-t 120", with: "-t 1").replacingOccurrences(of: "-lt 1250", with: "-lt 8")
        let short = hal.deletingLastPathComponent().appendingPathComponent("preinstall-short")
        try script.write(to: short, atomically: true, encoding: .utf8)
        // Setup stand-in: takes the lock, then says "ready" on its stdout and stays alive until the test closes its
        // stdin, so it holds the lock for as long as preinstall's shortened waits take, whatever the machine load.
        let setup = Process()
        setup.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        setup.arguments = ["-k", hal.appendingPathComponent(".UR44Virtual.lock").path,
                           "/bin/sh", "-c", "echo ready; exec /bin/cat >/dev/null"]
        let ready = Pipe(), alive = Pipe()
        setup.standardOutput = ready; setup.standardInput = alive
        try setup.run()
        defer { try? alive.fileHandleForWriting.close(); setup.terminate(); removeMarks(hal) }
        // Blocks until the holder has the lock (empty read = it died without saying so).
        let line = String(decoding: ready.fileHandleForReading.availableData, as: UTF8.self)
        #expect(line == "ready\n", "the lock holder did not report the lock")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [short.path, "pkg", "/", target.path, "/"]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus != 0)
        #expect(setup.isRunning)
        #expect(marks(hal).isEmpty)
    }

    /// Past its 2 minutes the helper keeps the lock while Installer's script runner is alive, and lets go soon after
    /// it exits even when postinstall never ran (a failed install), so Setup is not blocked.
    @Test func pkgLockFollowsTheInstallerSession() async throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let hal = target.appendingPathComponent("Library/Audio/Plug-Ins/HAL")
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        defer { removeMarks(hal) }
        // The 2 minutes shortened to 1 second.
        let script = try String(contentsOf: scripts.appendingPathComponent("preinstall"), encoding: .utf8)
            .replacingOccurrences(of: "[ $i -lt 120 ]", with: "[ $i -lt 1 ]")
        let short = target.appendingPathComponent("preinstall-short")
        try script.write(to: short, atomically: true, encoding: .utf8)
        func run(_ exe: String, _ args: [String]) throws -> Int32 {
            let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit(); return p.terminationStatus
        }
        func lockFree() throws -> Bool {
            try run("/usr/bin/lockf", ["-s", "-k", "-t", "0", hal.appendingPathComponent(".UR44Virtual.lock").path, "/usr/bin/true"]) == 0
        }
        // A stand-in for Installer's script runner: runs preinstall, then stays alive (paused) until the test ends
        // it, without postinstall.
        let runner = Process()
        runner.executableURL = URL(fileURLWithPath: "/bin/sh")
        runner.arguments = ["-c", "/bin/sh \"$0\" pkg / \"$1\" / >/dev/null 2>&1 && exec /bin/sleep 60", short.path, target.path]
        try runner.run()
        defer { if runner.isRunning { runner.terminate() } }
        let owned = hal.appendingPathComponent(".UR44Virtual.pkg-locked.\(runner.processIdentifier)")
        var tries = 0
        while !FileManager.default.fileExists(atPath: owned.path), tries < 100 { tries += 1; try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .seconds(2))      // past the shortened 2 minutes
        #expect(runner.isRunning)
        #expect(try !lockFree())
        runner.terminate(); runner.waitUntilExit()
        tries = 0
        while try !lockFree(), tries < 40 { tries += 1; try await Task.sleep(for: .milliseconds(100)) }
        #expect(try lockFree())
        #expect(marks(hal).count == 1)
    }

    /// An install that failed (Installer's runner gone, no postinstall) does not block Setup for the 2 minutes:
    /// Setup removes the dead runner's marker and gets the lock within seconds. A live runner's marker stays.
    @Test func setupFreesTheLockOfAFailedPkgInstall() async throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let hal = target.appendingPathComponent("Library/Audio/Plug-Ins/HAL")
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        defer { removeMarks(hal) }
        func setupRemove() async -> VirtualDevices.Outcome {
            var command = ""
            let vd = VirtualDevices(bundled: nil, installed: hal.appendingPathComponent("UR44Virtual.driver"), devicesListed: { 0 },
                                    runAsAdmin: { command = $0; return .done })
            await vd.remove()
            let shell = command.replacingOccurrences(of: VirtualDevices.restartAudio, with: "/usr/bin/true")
            // Waits off the main actor: lockf may wait 3 s, and the other lock tests' timing runs there.
            return await Task.detached {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", shell]
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { return VirtualDevices.Outcome.failed("\(error)") }
                p.waitUntilExit()
                return p.terminationStatus == 0 ? .done : .failed("\(p.terminationStatus)")
            }.value
        }
        // A runner that stays alive until the test ends it: its marker and lock stay, so Setup fails.
        let live = Process()
        live.executableURL = URL(fileURLWithPath: "/bin/sh")
        live.arguments = ["-c", "/bin/sh \"$0\" pkg / \"$1\" / >/dev/null 2>&1 && exec /bin/sleep 60", scripts.appendingPathComponent("preinstall").path, target.path]
        try live.run()
        defer { if live.isRunning { live.terminate() } }
        let mark = hal.appendingPathComponent(".UR44Virtual.pkg-installing.\(live.processIdentifier)")
        let owned = hal.appendingPathComponent(".UR44Virtual.pkg-locked.\(live.processIdentifier)")
        var tries = 0
        while !FileManager.default.fileExists(atPath: owned.path), tries < 100 { tries += 1; try await Task.sleep(for: .milliseconds(50)) }
        #expect(marks(hal) == [mark])
        // A marker left by an earlier failed install (its runner is gone): Setup removes that one only, never the
        // marker of the install running now, so the running install keeps its lock.
        let dead = Process(); dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try dead.run(); dead.waitUntilExit()
        let stale = hal.appendingPathComponent(".UR44Virtual.pkg-installing.\(dead.processIdentifier)")
        try Data().write(to: stale)
        #expect(await setupRemove() != .done)
        #expect(marks(hal) == [mark])
        // The runner exits without postinstall: Setup gets the lock at once, well inside the helper's 2 minutes.
        live.terminate(); live.waitUntilExit()
        let clock = ContinuousClock(), start = clock.now
        #expect(await setupRemove() == .done)
        #expect(clock.now - start < .seconds(5))
        #expect(!FileManager.default.fileExists(atPath: mark.path))
    }

    /// When preinstall cannot set up its marker it fails, so Installer writes nothing without holding the lock.
    @Test func preinstallFailsWhenItCannotPrepare() throws {
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Installer/driver-scripts")
        let target = try fixture("t", short: nil).deletingLastPathComponent()
        let audio = target.appendingPathComponent("Library/Audio")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try Data().write(to: audio.appendingPathComponent("Plug-Ins"))     // a file where the folder should be
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scripts.appendingPathComponent("preinstall").path, "pkg", "/", target.path, "/"]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus != 0)
    }
}
