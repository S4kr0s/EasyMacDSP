import CoreAudio
import EasyKit
import Foundation
import Observation
import Security

/// The optional "UR44 Stream Mix" / "UR44 Chat Mix" Core Audio plug-in: shows whether it is installed,
/// and installs, updates or removes it from the copy inside the app (administrator password, then the
/// audio system restarts, so sound drops for a second or two).
@MainActor
@Observable
final class VirtualDevices {
    struct Version: Comparable, Equatable {
        let short: String, build: Int
        static func < (a: Version, b: Version) -> Bool {
            let x = a.short.split(separator: ".").map { Int($0) ?? 0 }, y = b.short.split(separator: ".").map { Int($0) ?? 0 }
            return x != y ? x.lexicographicallyPrecedes(y) : a.build < b.build
        }
        var text: String { short }
    }
    enum State: Equatable { case notInstalled, installed(Version), updateAvailable(installed: Version, bundled: Version) }
    enum Outcome: Equatable { case done, cancelled, failed(String) }

    /// Runs a shell command as root; returns nil on success, "cancelled", or an error text.
    typealias AdminRunner = (_ command: String) async -> Outcome

    nonisolated static let installedURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/UR44Virtual.driver")
    nonisolated static let receipt = "de.sakros.EasyMacDSP.UR44Virtual"

    private(set) var state: State = .notInstalled
    private(set) var busy = false
    private(set) var message: String?
    let bundledURL: URL?
    private let installedURL: URL
    private let runAsAdmin: AdminRunner
    private let requirement: (URL) -> String?
    private let devicesListed: () -> Int
    private let settle: Duration
    private let ownTeam: String?

    /// `requirement` gives the code-signing requirement the copy installed as root must meet (nil: refuse);
    /// `devicesListed` says how many of the two virtual devices Core Audio lists.
    init(bundled: URL? = Bundle.main.url(forResource: "UR44Virtual", withExtension: "driver"),
         installed: URL = VirtualDevices.installedURL,
         requirement: @escaping (URL) -> String? = { VirtualDevices.signingRequirement(for: $0) },
         devicesListed: @escaping () -> Int = VirtualDevices.coreAudioDeviceCount,
         settle: Duration = .seconds(10), ownTeam: String? = VirtualDevices.ownTeam(),
         runAsAdmin: @escaping AdminRunner = VirtualDevices.osascript) {
        bundledURL = bundled; installedURL = installed; self.runAsAdmin = runAsAdmin
        self.requirement = requirement; self.devicesListed = devicesListed; self.settle = settle; self.ownTeam = ownTeam
        refresh()
    }

    static func version(of bundle: URL) -> Version? {
        guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let short = info["CFBundleShortVersionString"] as? String else { return nil }
        return Version(short: short, build: Int(info["CFBundleVersion"] as? String ?? "") ?? 0)
    }

    var bundledVersion: Version? { bundledURL.flatMap(Self.version(of:)) }

    func refresh() {
        guard FileManager.default.fileExists(atPath: installedURL.path) else { state = .notInstalled; return }
        let installed = Self.version(of: installedURL) ?? Version(short: "0", build: 0)
        if let bundled = bundledVersion, installed < bundled { state = .updateAvailable(installed: installed, bundled: bundled) }
        else { state = .installed(installed) }
    }

    /// Restarts the audio server so it loads or drops the plug-in (sound drops for a moment).
    nonisolated static let restartAudio = "(/bin/launchctl kickstart -k system/com.apple.audio.coreaudiod || /usr/bin/killall coreaudiod)"

    /// Installs or updates the plug-in from the copy inside the app. The app bundle may be writable by the user,
    /// so root first copies the plug-in to a private folder, checks that copy's signature and only then installs it.
    func install() async {
        guard let src = bundledURL else { message = String(localized: "This copy of EasyMacDSP has no virtual devices inside it."); return }
        guard let req = requirement(src) else {
            message = ownTeam == nil
                ? String(localized: "This development build cannot install the virtual devices: it is not signed with a Developer ID. Use Scripts/install_driver.sh instead.")
                : String(localized: "The virtual devices inside this copy of EasyMacDSP are not signed by its developer. Nothing was changed.")
            return
        }
        let dst = Self.sh(installedURL.path)
        let stageIn = Self.sh(installedURL.deletingLastPathComponent().appendingPathComponent(".UR44Virtual.XXXXXX").path)
        let body = "t=$(/usr/bin/mktemp -d /private/tmp/UR44Virtual.XXXXXX) && /usr/bin/ditto \(Self.sh(src.path)) \"$t/UR44Virtual.driver\""
            + " && /usr/bin/codesign --verify --strict -R=\(Self.sh(req)) \"$t/UR44Virtual.driver\""
            // Stage the verified copy in its own hidden folder beside the installed one, move the old one aside and
            // the new one in. A failed copy leaves the old one in place; a failed move puts the old one back. If
            // something else (the .pkg) put a plug-in there meanwhile, that one stays and the install reports a
            // failure instead of moving the new copy inside it.
            + " && n=$(/usr/bin/mktemp -d \(stageIn)) && /usr/bin/ditto \"$t/UR44Virtual.driver\" \"$n/new.driver\""
            // Root-owned and writable by root only: write bits or ACL entries the bundle's copy carried (ditto keeps
            // both) would let a user change the plug-in after the signature check.
            + " && /usr/sbin/chown -R root:wheel \"$n/new.driver\" && /bin/chmod -R -N \"$n/new.driver\" && /bin/chmod -R go-w \"$n/new.driver\""
            + " && { [ ! -e \(dst) ] || /bin/mv \(dst) \"$n/old.driver\"; }"
            + " && { { [ ! -e \(dst) ] && /bin/mv \"$n/new.driver\" \(dst) && [ ! -e \(dst)/new.driver ]; }"
            + " || { [ ! -e \(dst)/new.driver ] || /bin/rm -rf \(dst)/new.driver; [ -e \(dst) ] || [ ! -e \"$n/old.driver\" ] || /bin/mv \"$n/old.driver\" \(dst); false; }; };"
            // If neither move worked, the old plug-in is kept in the staging folder rather than deleted.
            + " s=$?; /bin/rm -rf \"$t\"; if [ -n \"$n\" ] && [ ! -e \(dst) ] && [ -e \"$n/old.driver\" ];"
            + " then echo \"The previous plug-in is kept at $n/old.driver\" >&2; else /bin/rm -rf \"$n\"; fi; [ $s -eq 0 ]"
        let command = locked(body)
        await run(command, expectDevices: true,
                  done: String(localized: "Virtual devices installed. “UR44 Stream Mix” and “UR44 Chat Mix” are available."),
                  unseen: String(localized: "Virtual devices installed, but they have not appeared yet. Restart the Mac if they are still missing."))
    }

    func remove() async {
        await run(locked("/bin/rm -rf \(Self.sh(installedURL.path)) && (/usr/sbin/pkgutil --forget \(Self.receipt) >/dev/null 2>&1 || true)"),
                  expectDevices: false, done: String(localized: "Virtual devices removed."),
                  unseen: String(localized: "Virtual devices removed, but they are still listed. Restart the Mac to unload them."))
    }

    /// Runs `body` while holding an exclusive flock (lockf) on a file beside the installed plug-in, so two installs
    /// or removals at the same time never interleave; then restarts audio. The kernel drops the lock when its holder
    /// exits, so a crash never leaves a stale lock and a running holder's lock is never taken over.
    private func locked(_ body: String) -> String {
        let dir = installedURL.deletingLastPathComponent()
        let lock = Self.sh(dir.appendingPathComponent(".UR44Virtual.lock").path)
        let marks = Self.sh(dir.appendingPathComponent(".UR44Virtual.pkg-installing").path) + ".*"
        // A Mac that never had an audio plug-in has no HAL folder yet, and lockf needs it for the lock file.
        // Each pkg install's marker is named after Installer's script runner: once that process is gone the install
        // failed, so its marker is removed and the pkg's helper lets go of the lock within a second (lockf waits up
        // to 3 s for it). A retry writes a marker of its own name, so it is never the one removed.
        return "/bin/mkdir -p \(Self.sh(dir.path)) && { for m in \(marks); do p=${m##*.}; case \"$p\" in ''|*[!0-9]*) ;;"
            + " *) /bin/kill -0 \"$p\" 2>/dev/null || /bin/rm -f \"$m\" ;; esac; done; }"
            + " && /usr/bin/lockf -s -k -t 3 \(lock) /bin/sh -c \(Self.sh(body)) && \(Self.restartAudio)"
    }

    /// Counts finished admin commands (each one restarts the audio system, even a failed one may have).
    private(set) var changes = 0

    private func run(_ command: String, expectDevices: Bool, done: String, unseen: String) async {
        busy = true; message = nil
        let outcome = await runAsAdmin(command)
        if outcome == .done { await waitForDevices(present: expectDevices) }
        busy = false
        refresh()
        if outcome != .cancelled { changes += 1 }
        switch outcome {
        case .done: message = devicesSettled(present: expectDevices) ? done : unseen
        case .cancelled: message = String(localized: "Cancelled. Nothing was changed.")
        case .failed(let why):
            // The system's own text (osascript, ditto, codesign) is English; it goes to the diagnostics report.
            Diagnostics.logger.error("Virtual devices command failed: \(why, privacy: .public)")
            // A removal whose audio restart failed still removed the plug-in: say so, with the restart advice (the
            // device list proves nothing then: with coreaudiod down it is empty).
            if !expectDevices && !FileManager.default.fileExists(atPath: installedURL.path) {
                message = String(localized: "Virtual devices removed, but the audio system did not restart. Restart the Mac to unload them.")
            } else if expectDevices, let v = Self.version(of: installedURL), v == bundledVersion {
                // Likewise an install or update whose plug-in (this app's version) is in place: only the audio
                // restart failed. Another version there (the .pkg's, mid-install) is still a failure.
                message = String(localized: "Virtual devices installed, but the audio system did not restart. Restart the Mac to load them.")
            } else {
                message = String(localized: "That did not work. Copy Diagnostics (Help menu) has the details.")
            }
        }
    }

    /// Installed: both devices listed. Removed: neither is (one left over still needs a restart).
    private func devicesSettled(present: Bool) -> Bool {
        devicesListed() == (present ? Self.deviceUIDs.count : 0)
    }

    /// The audio server takes a moment to come back after the restart.
    private func waitForDevices(present: Bool) async {
        let clock = ContinuousClock(), end = clock.now + settle
        while !devicesSettled(present: present), clock.now < end { try? await Task.sleep(for: .milliseconds(250)) }
    }

    nonisolated static let deviceUIDs: Set<String> = ["local.ur44mixer.virtual.stream", "local.ur44mixer.virtual.chat"]

    nonisolated static func coreAudioDeviceCount() -> Int {
        let uids = CA.devices().compactMap { CA.string($0, kAudioDevicePropertyDeviceUID) }
        return deviceUIDs.intersection(uids).count
    }

    /// The requirement the installed copy must meet: the plug-in's identifier and the app's own Developer ID team.
    /// nil when the plug-in is unsigned, invalid or signed by another team, and in an ad-hoc build, which has no
    /// team to check against (from source, use Scripts/install_driver.sh).
    nonisolated static func signingRequirement(for driver: URL, appTeam: String? = VirtualDevices.ownTeam()) -> String? {
        guard let appTeam, !appTeam.isEmpty, appTeam.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(driver as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), nil) == errSecSuccess
        else { return nil }
        var raw: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &raw) == errSecSuccess,
              let info = raw as? [String: Any]
        else { return nil }
        return requirement(signedIdentifier: info[kSecCodeInfoIdentifier as String] as? String,
                           signedTeam: info[kSecCodeInfoTeamIdentifier as String] as? String, appTeam: appTeam)
    }

    /// The plug-in's fixed code-signing identifier (its bundle ID, set by Scripts/build_driver.sh).
    nonisolated static let driverIdentifier = "de.sakros.EasyMacDSP.UR44Virtual"

    /// The requirement for a plug-in signed as `signedIdentifier` by `signedTeam`: nil unless it is our plug-in
    /// (the fixed identifier, never whatever the bundle says) signed by the app's own team, so another plug-in
    /// from the same team swapped into the app bundle is never installed.
    nonisolated static func requirement(signedIdentifier: String?, signedTeam: String?, appTeam: String) -> String? {
        guard signedIdentifier == driverIdentifier, signedTeam == appTeam else { return nil }
        return "identifier \"\(driverIdentifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(appTeam)\""
    }

    /// The team that signed the running app, nil for an ad-hoc build.
    nonisolated static func ownTeam() -> String? {
        var me: SecCode?, stat: SecStaticCode?, raw: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &stat) == errSecSuccess, let stat,
              SecCodeCopySigningInformation(stat, SecCSFlags(rawValue: kSecCSSigningInformation), &raw) == errSecSuccess
        else { return nil }
        return (raw as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Single-quotes a path for /bin/sh.
    nonisolated static func sh(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Shows the system administrator prompt through `osascript … with administrator privileges`.
    nonisolated static func osascript(_ command: String) async -> Outcome {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            p.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
            let err = Pipe(); p.standardError = err; p.standardOutput = Pipe()
            p.terminationHandler = { proc in
                let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if proc.terminationStatus == 0 { cont.resume(returning: .done) }
                else if text.contains("-128") { cont.resume(returning: .cancelled) }
                else { cont.resume(returning: .failed(text.isEmpty ? "osascript \(proc.terminationStatus)" : text)) }
            }
            do { try p.run() } catch { cont.resume(returning: .failed(error.localizedDescription)) }
        }
    }
}

import EasyKit
import SwiftUI

/// Setup row: state of the virtual devices with Install / Update / Remove.
struct VirtualDevicesSettings: View {
    @State private var devices = VirtualDevices()
    @Environment(StreamMixes.self) private var streams
    @Environment(\.uiScale) private var s
    @State private var confirmRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4 * s) {
            HStack {
                Text("Virtual devices").font(.system(size: 12 * s, weight: .medium)).foregroundStyle(EasyTokens.ink)
                Spacer()
                switch devices.state {
                case .notInstalled:
                    Button("Install…") { act { await devices.install() } }.disabled(devices.bundledURL == nil)
                case .installed:
                    Button("Remove…") { confirmRemove = true }
                case .updateAvailable:
                    Button("Update…") { act { await devices.install() } }
                    Button("Remove…") { confirmRemove = true }
                }
            }
            .disabled(devices.busy)
            Text(status).font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary).fixedSize(horizontal: false, vertical: true)
            if let m = devices.message { Text(m).font(.system(size: 10 * s)).foregroundStyle(EasyTokens.ink).fixedSize(horizontal: false, vertical: true) }
        }
        .onAppear { devices.refresh() }
        .confirmationDialog("Remove the virtual devices?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { act { await devices.remove() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("“UR44 Stream Mix” and “UR44 Chat Mix” disappear and apps using them switch to another device. The audio system restarts, so sound drops for a moment.") }
    }

    private var status: String {
        switch devices.state {
        case .notInstalled: String(localized: "“UR44 Stream Mix” and “UR44 Chat Mix” are not installed. They are optional: stream mixes can also use a loopback driver such as BlackHole. Installing asks for an administrator password and restarts the audio system.")
        case .installed(let v): String(localized: "Installed (version \(v.text)).")
        case .updateAvailable(let old, let new): String(localized: "Installed version \(old.text); this app brings version \(new.text).")
        }
    }

    private func act(_ work: @escaping () async -> Void) {
        Task {
            let before = devices.changes
            await work()
            // Core Audio needs a moment after the restart before the devices show up.
            try? await Task.sleep(for: .seconds(2))
            if devices.changes == before { streams.mixes.forEach { $0.refreshOutputs() } }
            else { await streams.audioSystemRestarted() }
        }
    }
}
