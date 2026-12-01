import CoreAudio
import SwiftUI
import Foundation
import Testing
import UR44Kit
@testable import EasyMacDSP

/// What the model does when USB changes (MixerModel.react): dropping the session stops stream mixes and routing.
@MainActor @Suite struct HardwareReactionTests {
    func react(_ hw: Hardware, _ c: MixerModel.Connection, last: Hardware? = nil, location: UInt32? = 7,
               replugged: Bool = false, hasDevice: Bool = true) -> (Bool, MixerModel.NextStep) {
        let r = MixerModel.react(to: hw, connection: c, last: last, location: location, replugged: replugged, hasDevice: hasDevice)
        return (r.dropSession, r.next)
    }

    @Test func otherDeviceChangesKeepTheSession() {
        #expect(react(.ur44(location: 7), .ready) == (false, .keep))
        #expect(react(.ur44(location: 7), .connecting) == (false, .keep))
    }

    @Test func quickReplugIntoTheSamePortStartsANewSession() {
        // Unplugged and plugged back in within the debounce: same location, but the old MIDI session is gone.
        #expect(react(.ur44(location: 7), .ready, replugged: true) == (true, .reconnect))
        #expect(react(.ur44(location: 7), .connecting, replugged: true) == (true, .reconnect))
        #expect(react(.ur44(location: 7), .failed("x"), last: .ur44(location: 7), replugged: true) == (true, .reconnect))
    }

    @Test func unplugAndMoveDropTheSession() {
        #expect(react(.none, .ready) == (true, .show))
        #expect(react(.ur44(location: 9), .ready) == (true, .reconnect))
        #expect(react(.unsupported(name: "UR22C"), .ready) == (true, .show))
    }

    @Test func failedSessionRetriesOnlyOnAChange() {
        #expect(react(.ur44(location: 7), .failed("x"), last: .ur44(location: 7)) == (false, .keep))
        #expect(react(.none, .failed("x"), last: .ur44(location: 7)) == (true, .show))
        #expect(react(.none, .failed("x"), last: .ur44(location: 7), hasDevice: false) == (false, .show))
    }

    @Test func idleAndDemo() {
        #expect(react(.ur44(location: 7), .noDevice, hasDevice: false) == (false, .reconnect))
        #expect(react(.none, .idle, hasDevice: false) == (false, .show))
        #expect(react(.none, .demo) == (false, .keep))
    }
}

final class SilentLink: MessageLink {
    var closed = false
    func send(_ bytes: [UInt8]) {}
    func close() { closed = true }
}

/// The real path from a USB notification through hardwareChanged() to onDeviceLost and a new session.
@MainActor @Suite struct HardwareChangeTests {
    func connectedModel(at location: UInt32) -> (MixerModel, () -> Int, () -> Int) {
        let model = MixerModel()
        var sessions = 0, lost = 0
        model.scan = { .ur44(location: location) }
        model.makeDevice = { mix, loc in
            sessions += 1
            return UR44Device(meterMix: mix, location: loc, retryDelay: 60, link: { _, _ in SilentLink() })
        }
        model.onDeviceLost = { lost += 1 }
        model.connect()
        return (model, { sessions }, { lost })
    }

    func settle(until done: () -> Bool) async {
        for _ in 0..<40 where !done() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func removingTheControlledUR44DropsItAndReconnects() async {
        let (model, sessions, lost) = connectedModel(at: 7)
        #expect(sessions() == 1 && model.connection == .connecting)
        // Unplugged and back in the same port before the check runs.
        model.usbChanged(.ur44Removed(location: 7))
        model.usbChanged(.changed)
        await settle { sessions() == 2 }
        #expect(lost() == 1 && sessions() == 2)
    }

    @Test func removingAnotherUR44KeepsTheSession() async {
        let (model, sessions, lost) = connectedModel(at: 7)
        model.usbChanged(.ur44Removed(location: 9))
        try? await Task.sleep(for: .milliseconds(1000))
        #expect(lost() == 0 && sessions() == 1 && model.connection == .connecting)
    }

    @Test func unreadableStateGoesToDiagnosticsNotTheWindow() {
        var logged: [String] = []
        let saved = MixerModel.logError
        MixerModel.logError = { logged.append($0) }
        defer { MixerModel.logError = saved }
        let shown = MixerModel.describe(.unreadableState("bad length 12"))
        #expect(logged == ["Unreadable state dump: bad length 12"])
        #expect(!shown.contains("bad length"))
        #expect(shown == String(localized: "Could not read the mixer state from the UR44, so EasyMacDSP changes nothing on it. Copy Diagnostics (Help menu) has the details."))
    }

    final class FakeStreams: SessionAudio { var calls: [String] = []; func suspend() { calls.append("suspend") }; func resume() { calls.append("resume") } }
    final class FakeRouter: RoutingAudio { var calls: [String] = []; func suspend() { calls.append("suspend") }; func resume() { calls.append("resume") } }

    /// The wiring the app uses (App.swift calls bindAudio): stream mixes and routing stop when the UR44 goes away
    /// during a ready session, and the stream mixes start again when the new session is ready.
    @Test func losingAReadySessionStopsAudioAndReadyResumesIt() async {
        let model = MixerModel()
        var devices: [UR44Device] = []
        model.scan = { .ur44(location: 7) }
        model.makeDevice = { mix, loc in
            let d = UR44Device(meterMix: mix, location: loc, retryDelay: 60, link: { _, _ in SilentLink() })
            devices.append(d); return d
        }
        let streams = FakeStreams(), router = FakeRouter()
        model.bindAudio(streams: streams, router: router)
        model.connect()
        devices[0].onStatus?(.ready)
        #expect(model.connection == .ready && streams.calls == ["resume"] && router.calls == ["resume"])
        model.usbChanged(.ur44Removed(location: 7))
        model.usbChanged(.changed)
        await settle { devices.count == 2 }
        #expect(streams.calls == ["resume", "suspend"] && router.calls == ["resume", "suspend"])
        devices[1].onStatus?(.ready)
        #expect(streams.calls == ["resume", "suspend", "resume"] && router.calls == ["resume", "suspend", "resume"])
    }

    /// Unplugged and replugged at the same port, then Try again before the USB check: the new session stays (the
    /// removal belonged to the old one).
    @Test func tryAgainAfterAQuickReplugKeepsTheNewSession() async {
        let (model, sessions, _) = connectedModel(at: 7)
        model.usbChanged(.ur44Removed(location: 7))
        model.usbChanged(.changed)
        model.connect()                                  // Try again
        #expect(sessions() == 2)
        try? await Task.sleep(for: .milliseconds(900))   // past the 500 ms check
        #expect(sessions() == 2 && model.connection == .connecting)
    }

    /// Try again after a failed session, with the UR44 already unplugged but before the USB debounce: the stream
    /// mixes are still stopped and queued, and start again once the UR44 is back and ready.
    @Test func tryAgainEndsTheFailedSessionsAudio() async {
        let model = MixerModel()
        var devices: [UR44Device] = []
        var plugged = true
        model.scan = { plugged ? .ur44(location: 7) : .none }
        model.makeDevice = { mix, loc in
            let d = UR44Device(meterMix: mix, location: loc, retryDelay: 60, link: { _, _ in SilentLink() })
            devices.append(d); return d
        }
        let streams = FakeStreams(), router = FakeRouter()
        model.bindAudio(streams: streams, router: router)
        model.connect()
        devices[0].onStatus?(.ready)
        devices[0].onStatus?(.failed(.unreadableState("bad resync")))
        plugged = false
        model.connect()                                  // Try again
        #expect(model.connection == .noDevice)
        #expect(streams.calls == ["resume", "suspend"] && router.calls == ["resume", "suspend"])
        model.usbChanged(.ur44Removed(location: 7))       // the debounce fires later: no second suspend
        try? await Task.sleep(for: .milliseconds(800))
        plugged = true
        model.usbChanged(.changed)
        await settle { devices.count == 2 }
        devices[1].onStatus?(.ready)
        #expect(streams.calls == ["resume", "suspend", "resume"] && router.calls == ["resume", "suspend", "resume"])
    }

    /// A session that fails while the UR44 stays plugged in stops stream mixes and routing at once, only once.
    @Test func failedSessionStopsAudioOnce() {
        let model = MixerModel()
        var devices: [UR44Device] = []
        model.scan = { .ur44(location: 9) }
        model.makeDevice = { mix, loc in
            let d = UR44Device(meterMix: mix, location: loc, retryDelay: 60, link: { _, _ in SilentLink() })
            devices.append(d); return d
        }
        let streams = FakeStreams(), router = FakeRouter()
        model.bindAudio(streams: streams, router: router)
        model.connect()
        devices[0].onStatus?(.ready)
        devices[0].onStatus?(.failed(.noAnswer))
        #expect(streams.calls == ["resume", "suspend"] && router.calls == ["resume", "suspend"])
        model.connect()                                  // Try again: already stopped
        #expect(streams.calls == ["resume", "suspend"] && router.calls == ["resume", "suspend"])
        devices[1].onStatus?(.ready)
        #expect(streams.calls == ["resume", "suspend", "resume"] && router.calls == ["resume", "suspend", "resume"])
        model.disconnect()
    }

    /// CoreMIDI dropping the control ports (USB stays up) ends the session like an unplug.
    @Test func controlPortsGoneReconnects() async {
        // Its own port number: the notification reaches every model, including other tests' ones.
        let (model, sessions, lost) = connectedModel(at: 11)
        NotificationCenter.default.post(name: Transport.portsGone, object: nil, userInfo: ["location": UInt32(11)])
        await settle { sessions() == 2 }
        #expect(lost() == 1)
        #expect(sessions() == 2 && model.connection == .connecting)
    }

    /// A mix whose microphone prompt is still open when the UR44 goes away is resumed like a running one, and the
    /// late answer does not start it while the UR44 is gone.
    @Test func mixWaitingForMicrophoneAccessIsResumed() async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        var pending: [(Bool) -> Void] = []
        mix.requestAccess = { pending.append($0) }
        all.resume()                           // the first session is ready
        mix.start()
        #expect(mix.starting && !mix.running)
        all.suspend()
        #expect(!mix.starting)
        pending[0](true)                       // answered while the UR44 is away
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!mix.running && mix.error == nil)
        all.resume()
        #expect(pending.count == 2 && mix.starting)   // asks again, starts once access is answered
        mix.stop()
    }

    /// After a replug the session can be ready before Core Audio lists the UR44: the queued mix waits for the audio
    /// device instead of failing, then opens.
    @Test func queuedMixWaitsForCoreAudioToListTheUR44() async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        var listed = false, opened = 0
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { listed }
        mix.open = { _ in opened += 1 }
        mix.start()                                  // queued: no session yet
        all.resume()                                 // the MIDI session is ready, Core Audio not yet
        try? await Task.sleep(for: .milliseconds(800))
        #expect(opened == 0 && mix.starting)
        listed = true
        try? await Task.sleep(for: .milliseconds(800))
        #expect(opened == 1 && !mix.starting)
        // Stopped while waiting: never opens.
        listed = false
        mix.start(); mix.stop()
        listed = true
        try? await Task.sleep(for: .milliseconds(800))
        #expect(opened == 1)
    }

    /// The button cancels a start that is still waiting (for Core Audio, or queued for the UR44) instead of
    /// starting it again.
    @Test func buttonCancelsAWaitingStart() async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        var opened = 0
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { false }
        mix.open = { _ in opened += 1 }
        mix.toggle()                                 // queued: no session yet
        #expect(mix.pending)
        mix.toggle()                                 // cancelled
        #expect(!mix.pending)
        all.resume()
        #expect(!mix.starting && opened == 0)
        mix.toggle()                                 // waiting for Core Audio
        try? await Task.sleep(for: .milliseconds(100))
        #expect(mix.starting && mix.pending)
        mix.toggle()
        #expect(!mix.starting && !mix.pending)
        mix.ur44Listed = { true }
        try? await Task.sleep(for: .milliseconds(800))
        #expect(opened == 0)
    }

    /// Setup's install or removal restarts the audio system: a running mix opens again, or stops with a message
    /// when its output device is gone.
    @Test func audioRestartReopensOrStopsARunningMix() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let other = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID) }
        mix.ur44Listed = { true }
        mix.listOutputs = { [own, other] }
        mix.refreshOutputs()
        #expect(mix.config.outputUID == own.id)
        mix.running = true
        await mix.audioSystemRestarted(wait: .milliseconds(300))   // e.g. an update: the device is back
        #expect(opened == [own.id] && mix.running)
        mix.listOutputs = { [other] }                // removed
        await mix.audioSystemRestarted(wait: .milliseconds(300))
        #expect(opened == [own.id] && !mix.running && mix.error != nil)
    }

    /// Install while a mix runs on BlackHole (picked because nothing else was there): it stays on BlackHole, which
    /// OBS records, even though the app's own device now appears; and a BlackHole slow to come back is waited for.
    @Test func audioRestartKeepsTheOutputOtherAppsRecord() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let other = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID) }
        mix.ur44Listed = { true }
        mix.listOutputs = { [other] }
        mix.refreshOutputs()
        mix.running = true
        var calls = 0
        mix.listOutputs = { calls += 1; return calls < 4 ? [own] : [own, other] }   // BlackHole back after ~0.75 s
        await mix.audioSystemRestarted(wait: .seconds(60))   // ends when BlackHole is listed, not on the clock
        #expect(opened == [other.id] && mix.running)
    }

    /// Choosing another output while recovery waits for the old one keeps the new choice.
    @Test func audioRestartLeavesAMixMovedMeanwhile() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let a = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        let b = StreamMix.OutputDevice(id: "Loopback_UID", name: "Loopback")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID) }
        mix.ur44Listed = { true }
        mix.listOutputs = { [a, b] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = a.id }
        mix.running = true
        var calls = 0
        mix.listOutputs = {
            calls += 1
            if calls == 2 { mix.update { $0.outputUID = b.id } }   // the user picks B while A is missing
            return calls < 4 ? [b] : [a, b]                        // A comes back later
        }
        await mix.audioSystemRestarted(wait: .seconds(60))
        #expect(mix.config.outputUID == b.id && opened == [b.id] && mix.running)
    }

    /// Two mixes recover side by side: one whose output is gone does not hold back the other, whichever it is
    /// (a one-after-the-other recovery fails one of the two cases).
    @Test(arguments: [0, 1]) func mixesRecoverAtTheSameTime(goneIndex: Int) async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let gone = StreamMix.OutputDevice(id: "Gone_UID", name: "Gone")
        let there = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        var opened: [String] = []
        var goneStillWaitingAfterTheOtherOpened = false
        for (i, m) in all.mixes.enumerated() {
            let out = i == goneIndex ? gone : there
            m.open = { opened.append($0.config.outputUID) }
            m.ur44Listed = { true }
            m.listOutputs = { [out] }
            m.refreshOutputs()
            m.update { $0.outputUID = out.id; $0.userChoseOutput = true }
            m.running = true
            m.listOutputs = i == goneIndex ? { if !opened.isEmpty { goneStillWaitingAfterTheOtherOpened = true }; return [there] }
                                           : { [there] }
        }
        await all.audioSystemRestarted(wait: .seconds(2))
        #expect(opened == [there.id] && goneStillWaitingAfterTheOtherOpened)
        #expect(!all.mixes[goneIndex].running && all.mixes[1 - goneIndex].running)
    }

    /// "Look for devices again" while recovery waits changes no choice: the mix still reopens (or stops), never
    /// stays ON with nothing open.
    @Test func lookingForDevicesWhileRecoveryWaitsIsNoChoice() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let a = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        let b = StreamMix.OutputDevice(id: "Loopback_UID", name: "Loopback")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID) }
        mix.listOutputs = { [a, b] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = a.id; $0.userChoseOutput = true }
        mix.running = true
        var calls = 0
        mix.listOutputs = {
            calls += 1
            // The Setup button while recovery waits (its own listing is call 3): A is missing, so B is taken.
            if calls == 2 { mix.refreshOutputs() }
            return [b]                                  // A never comes back
        }
        await mix.audioSystemRestarted(wait: .seconds(1))
        #expect(calls >= 3)
        #expect(!mix.running && opened.isEmpty)       // never moved to B: apps record from A
    }

    /// A user action while recovery waits ends the recovery: picking B in the menu, or stopping and starting again
    /// on B, keeps the mix running on B when A never comes back.
    @Test(arguments: ["menu", "restart"]) func userActionDuringRecoveryStands(_ action: String) async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let a = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        let b = StreamMix.OutputDevice(id: "Loopback_UID", name: "Loopback")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID); $0.running = true }
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { true }
        mix.paused = false
        mix.listOutputs = { [a, b] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = a.id; $0.userChoseOutput = true }
        mix.running = true
        var calls = 0
        mix.listOutputs = {
            calls += 1
            if calls == 2 {
                if action == "menu" {
                    mix.refreshOutputs()                // "Look for devices again" (keeps A while recovery waits)
                    mix.update { $0.outputUID = b.id; $0.userChoseOutput = true }
                } else {
                    mix.stop(); mix.refreshOutputs(); mix.start()   // stopped, A is missing so B is selected
                }
            }
            return [b]
        }
        await mix.audioSystemRestarted(wait: .seconds(1))
        if action == "restart" { for _ in 0..<50 where opened.isEmpty { try? await Task.sleep(for: .milliseconds(20)) } }
        #expect(mix.running && opened == [b.id] && mix.config.outputUID == b.id)
    }

    /// While recovery waits for A: "Look for devices again" and a gain change keep A, and the mix reopens on A with
    /// the new gain when A is back.
    @Test func refreshAndGainDuringRecoveryKeepTheOutput() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let a = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        let b = StreamMix.OutputDevice(id: "Loopback_UID", name: "Loopback")
        var opened: [(String, Double)] = []
        var calls = 0, openedAtCall = 0, duringWait = ""
        mix.open = { opened.append(($0.config.outputUID, $0.config.inputGainDB[0])); openedAtCall = calls }
        mix.ur44Listed = { true }
        mix.listOutputs = { [a, b] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = a.id; $0.userChoseOutput = true }
        mix.running = true
        mix.listOutputs = {
            calls += 1
            if calls == 2 {
                mix.refreshOutputs(); mix.update { $0.inputGainDB[0] = -6 }
                duringWait = mix.config.outputUID
            }
            return calls < 5 ? [b] : [a, b]
        }
        await mix.audioSystemRestarted(wait: .seconds(60))
        #expect(duringWait == a.id)                     // the refresh kept A
        #expect(opened.count == 1 && openedAtCall >= 5)  // opened once, when A was back, not on the gain change
        #expect(opened.first?.0 == a.id && opened.first?.1 == -6 && mix.running)
    }

    /// A recovery ended by stop and start does not touch the output afterwards, even when the app's own device
    /// shows up.
    @Test func endedRecoveryLeavesTheOutputAlone() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let a = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        let b = StreamMix.OutputDevice(id: "Loopback_UID", name: "Loopback")
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        mix.open = { $0.running = true }
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { true }
        mix.paused = false
        mix.listOutputs = { [a, b] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = a.id }
        mix.running = true
        var calls = 0
        mix.listOutputs = {
            calls += 1
            if calls == 2 { mix.stop(); mix.listOutputs = { [b] }; mix.refreshOutputs(); mix.start(); mix.listOutputs = { [b, own] } }
            return [b]
        }
        await mix.audioSystemRestarted(wait: .seconds(1))
        #expect(mix.config.outputUID == b.id)
    }

    /// Stopped while recovery waits with no device listed, then started once BlackHole is back: the start reads the
    /// device list again so the menu offers BlackHole, and leaves the chosen output alone (it never reroutes audio).
    @Test func startAfterACancelledRecoveryListsTheCurrentDevices() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let blackHole = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID); $0.running = true }
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { true }
        mix.paused = false
        mix.listOutputs = { [own, blackHole] }
        mix.refreshOutputs()
        mix.running = true
        var calls = 0
        mix.listOutputs = {
            calls += 1
            if calls == 2 { mix.refreshOutputs(); mix.stop() }   // rescan finds nothing, then Stop
            return []
        }
        await mix.audioSystemRestarted(wait: .seconds(1))
        mix.listOutputs = { [blackHole] }                       // BlackHole is back, the removed device is not
        mix.start()                                             // the menu offers BlackHole again; the output stays
        for _ in 0..<50 where opened.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(mix.outputs == [blackHole] && opened == [own.id])
        mix.stop()
        mix.listOutputs = { [] }; mix.listOutputsAgain()        // the empty state's rescan: nothing listed
        mix.listOutputs = { [blackHole] }; mix.listOutputsAgain()
        #expect(mix.outputs == [blackHole] && mix.config.outputUID == own.id)       // offered, not chosen
    }

    /// With no output saved, the empty state's rescan picks the device it finds, so START has somewhere to go.
    @Test func emptyStateRescanPicksAnOutputWhenNoneIsSaved() {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let blackHole = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        mix.listOutputs = { [] }; mix.listOutputsAgain()
        mix.update { $0.outputUID = "" }
        mix.listOutputs = { [blackHole] }; mix.listOutputsAgain()
        #expect(mix.config.outputUID == blackHole.id)
        mix.update { $0.outputUID = "" }
        mix.listOutputs = { [blackHole, own] }; mix.listOutputsAgain()
        #expect(mix.config.outputUID == own.id)
        mix.listOutputs = { [blackHole] }; mix.listOutputsAgain()
        #expect(mix.config.outputUID == own.id)                 // a saved output is kept, listed or not
    }

    /// A start (also the resume after the UR44 comes back) keeps an output that is still listed, even when the app's own
    /// device appeared since and would be preferred: other apps record from the output the mix used.
    @Test func startKeepsAListedOutput() async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let blackHole = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID); $0.running = true }
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { true }
        mix.paused = false
        mix.listOutputs = { [blackHole] }
        mix.refreshOutputs()
        mix.start()
        for _ in 0..<50 where opened.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        mix.listOutputs = { [own, blackHole] }          // Setup installed the app's own devices meanwhile
        all.suspend(); all.resume()                     // the UR44 went away and came back
        for _ in 0..<50 where opened.count < 2 { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(opened == [blackHole.id, blackHole.id] && mix.config.outputUID == blackHole.id)
    }

    /// A start queued while the UR44 is away leaves the output alone; the resume reads the device list when it opens.
    @Test func queuedStartKeepsAnOutputThatComesBack() async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        let loopback = StreamMix.OutputDevice(id: "Loopback_UID", name: "Loopback Audio")
        let blackHole = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID); $0.running = true }
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { true }
        mix.listOutputs = { [loopback, blackHole] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = loopback.id; $0.userChoseOutput = true }
        mix.listOutputs = { [blackHole] }               // the loopback is off for a moment
        mix.listOutputsAgain()
        #expect(mix.outputs == [blackHole])
        mix.start()                                     // queued: the UR44 is away
        mix.listOutputs = { [loopback, blackHole] }     // the loopback is back before the UR44
        all.resume()
        for _ in 0..<100 where opened.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(opened == [loopback.id] && mix.outputs == [loopback, blackHole])   // the resume listed both again
        // Again, with the loopback back only while the resumed start waits for Core Audio to list the UR44.
        var listed = true
        var polls = 0
        mix.ur44Listed = { polls += 1; return listed }
        all.suspend(); mix.listOutputs = { [blackHole] }; listed = false
        all.resume()
        for _ in 0..<100 where polls < 2 { try? await Task.sleep(for: .milliseconds(20)) }   // Core Audio was asked
        #expect(polls >= 2 && opened.count == 1 && mix.outputs == [blackHole])
        mix.listOutputs = { [loopback, blackHole] }; listed = true
        for _ in 0..<100 where opened.count < 2 { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(opened == [loopback.id, loopback.id] && mix.outputs == [loopback, blackHole])   // listed when it opens
    }

    /// A rescan (the menu's, or after a cancelled Setup step) never moves a running mix: its output stays until the
    /// user picks another, which reopens the stream there.
    @Test func rescanNeverMovesARunningMix() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let a = StreamMix.OutputDevice(id: "A_UID", name: "A"), b = StreamMix.OutputDevice(id: "B_UID", name: "B")
        var opened: [String] = []
        mix.open = { opened.append($0.config.outputUID); $0.running = true }
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { true }
        mix.paused = false
        mix.listOutputs = { [a, b] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = a.id; $0.userChoseOutput = true }
        mix.start()
        for _ in 0..<50 where opened.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        mix.listOutputs = { [b] }                       // A went away
        mix.refreshOutputs()
        mix.update { $0.inputGainDB[0] = -6 }           // a gain change reopens on the same output
        #expect(mix.running && mix.outputs == [b] && mix.config.outputUID == a.id && opened.allSatisfy { $0 == a.id })
    }

    /// After Setup restarts Core Audio the virtual output can be back before the UR44: recovery waits for both.
    @Test func recoveryWaitsForTheUR44BeforeReopening() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        var listed = false, openedWhileListed: [Bool] = []
        mix.ur44Listed = { listed }
        mix.open = { openedWhileListed.append(listed); $0.running = true }
        mix.listOutputs = { [own] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = own.id }
        mix.running = true
        Task { try? await Task.sleep(for: .milliseconds(300)); listed = true }
        await mix.audioSystemRestarted(wait: .seconds(20))   // ends when both are listed, not on the clock
        #expect(openedWhileListed == [true]); #expect(mix.running)
    }

    /// A mix waiting for the UR44 keeps its output when Setup removes that device meanwhile: no silent move.
    @Test func suspendedMixKeepsItsOutputThroughAnAudioRestart() async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let blackHole = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        mix.listOutputs = { [own, blackHole] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = own.id }
        mix.running = true
        all.suspend()                                   // the UR44 is unplugged: the mix waits for it
        mix.listOutputs = { [blackHole] }               // then Setup removes the app's own devices
        await mix.audioSystemRestarted(wait: .milliseconds(300))
        #expect(mix.pending && mix.config.outputUID == own.id)
    }

    /// A start waiting for Core Audio to list the UR44 keeps its output when Setup removes that device meanwhile.
    @Test func startingMixKeepsItsOutputThroughAnAudioRestart() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let blackHole = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        var opened: [String] = [], listed = false
        mix.open = { opened.append($0.config.outputUID); $0.running = true }
        mix.requestAccess = { $0(true) }
        mix.ur44Listed = { listed }
        mix.paused = false
        mix.listOutputs = { [own, blackHole] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = own.id }
        mix.start()
        for _ in 0..<50 where !mix.starting { try? await Task.sleep(for: .milliseconds(20)) }
        mix.listOutputs = { [blackHole] }               // Setup removes the app's own devices during the wait
        await mix.audioSystemRestarted(wait: .milliseconds(300))
        #expect(mix.config.outputUID == own.id)
        listed = true
        for _ in 0..<100 where opened.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(opened == [own.id])                     // never BlackHole without a choice
        mix.stop()
    }

    /// A recovery that gives up stops the mix and points the next start at a device that is still listed.
    @Test func recoveryThatGivesUpPicksAListedOutputForTheNextStart() async {
        let mix = StreamMixes(defaults: isolatedDefaults()).mixes[0]
        let own = StreamMix.OutputDevice(id: "local.ur44mixer.virtual.stream", name: "UR44 Stream Mix")
        let blackHole = StreamMix.OutputDevice(id: "BlackHole2ch_UID", name: "BlackHole 2ch")
        mix.open = { $0.running = true }
        mix.ur44Listed = { true }
        mix.listOutputs = { [own, blackHole] }
        mix.refreshOutputs()
        mix.update { $0.outputUID = own.id }
        mix.running = true
        mix.listOutputs = { [blackHole] }               // Setup removed the app's own device
        await mix.audioSystemRestarted(wait: .milliseconds(300))
        #expect(!mix.running && mix.error != nil && mix.config.outputUID == blackHole.id)
    }

    /// An answer to a cancelled prompt that arrives after a newer start leaves that start waiting for its own answer.
    @Test func staleMicrophoneAnswerDoesNotConsumeANewerStart() async {
        let all = StreamMixes(defaults: isolatedDefaults())
        let mix = all.mixes[0]
        var pending: [(Bool) -> Void] = []
        mix.requestAccess = { pending.append($0) }
        all.resume()
        mix.start(); all.suspend(); all.resume()
        #expect(pending.count == 2 && mix.starting)
        pending[0](true)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(mix.starting && !mix.running)
        pending[1](false)                           // the newer start gets its own answer
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!mix.starting && mix.error == String(localized: "Microphone access was not allowed (System Settings > Privacy & Security > Microphone)."))
    }

    /// A mix stopped while the UR44 is gone (Stop button or easymacdsp://stream/stop) stays stopped when it is
    /// back; one that is not stopped starts again.
    @Test func mixStoppedWhileTheUR44IsGoneStaysStopped() {
        let all = StreamMixes(defaults: isolatedDefaults())
        var asked = [0, 0]
        for (i, m) in all.mixes.enumerated() { m.requestAccess = { _ in asked[i] += 1 } }
        // Fresh launch, the UR44 still connecting (easymacdsp://stream/start): nothing opens before the first ready
        // session.
        all.mixes[0].start()
        #expect(asked == [0, 0] && !all.mixes[0].starting && all.mixes[0].resumeWhenBack)
        all.resume()
        #expect(asked == [1, 0] && all.mixes[0].starting)
        all.mixes[0].stop()
        asked = [0, 0]
        all.mixes.forEach { $0.start() }
        all.suspend()
        #expect(all.mixes.allSatisfy { !$0.starting && $0.resumeWhenBack })
        all.mixes[0].stop()
        all.resume()
        #expect(asked == [1, 2] && !all.mixes[0].starting && all.mixes[1].starting)
        all.suspend(); all.resume()                     // a second loss does not bring the stopped one back
        #expect(asked == [1, 3] && !all.mixes[0].starting)
        // Started (easymacdsp://stream/start) while the UR44 is gone or the session failed: opens nothing, starts
        // once a session is ready.
        all.suspend()
        all.mixes[0].start()
        #expect(asked == [1, 3] && !all.mixes[0].starting && !all.mixes[0].running && all.mixes[0].resumeWhenBack)
        all.resume()
        #expect(asked == [2, 4] && all.mixes[0].starting && !all.mixes[0].resumeWhenBack)
        all.stopAll()
    }

    /// Firmware this app was not tested with shows the notice; tested, unknown-yet and demo do not.
    @Test func untestedFirmwareShowsTheNotice() {
        let model = MixerModel()
        #expect(model.firmwareTested)
        model.firmware = "V9.99"
        #expect(!model.firmwareTested)
        for tested in UR44Device.testedFirmware { model.firmware = tested; #expect(model.firmwareTested) }
        model.firmware = "demo"
        #expect(model.firmwareTested)
    }
}

/// The real AppRouter with a fake app list and fake routes: no route runs while the UR44 is gone, and saved
/// routes start again on resume.
@MainActor @Suite struct AppRouterPauseTests {
    final class FakeSession: RoutedSession {
        let processObjects: [AudioObjectID]; let gain = AppRouter.Shared(1); var stopped = false
        init(_ p: [AudioObjectID]) { processObjects = p }
        func takePeak() -> Float { 0 }
        func stop() { stopped = true }
    }

    @Test func suspendedRouterStartsNoRouteAndResumeRestoresThem() throws {
        let suite = "emd-router-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let router = AppRouter(defaults: defaults)
        var opened: [(String, AppRouter.Destination)] = []
        var sessions: [FakeSession] = []
        router.listApps = { [AppRouter.AudioApp(id: "t.app", name: "T", icon: nil, processObjects: [41], playing: true)] }
        router.openSession = { app, r in
            opened.append((app.id, r.destination)); let s = FakeSession(app.processObjects); sessions.append(s); return s
        }
        router.start()
        router.setDestination("t.app", .mix1)
        #expect(opened.isEmpty && router.paused)     // no session ready yet: the saved route waits
        router.resume()
        #expect(opened.map(\.0) == ["t.app"] && opened.last?.1 == .mix1)

        router.suspend()
        #expect(sessions[0].stopped && router.paused)
        router.setDestination("t.app", .mix2)       // changing a route while paused only saves it
        router.refresh()
        #expect(opened.count == 1)

        router.resume()
        #expect(!router.paused && opened.count == 2 && opened.last?.1 == .mix2)
        #expect(!sessions[1].stopped)
    }
}

/// The window shows the mixer only when ready; the no-device screen tells what the UR44 needs and links Yamaha's driver.
@MainActor @Test func noDeviceScreenNamesTheDriverAndDspMixFx() throws {
    let none = try #require(ContentView.emptyState(for: .noDevice))
    #expect(none.text.contains("Yamaha Steinberg USB Driver") && none.text.contains("dspMixFx UR44") && !none.retry)
    #expect(none.link?.url == AppInfo.usbDriver && AppInfo.usbDriver.host == "usa.yamaha.com")
    #expect(ContentView.emptyState(for: .ready) == nil && ContentView.emptyState(for: .demo) == nil)
    #expect(ContentView.emptyState(for: .connecting)?.link == nil)
    #expect(ContentView.emptyState(for: .failed("x")) == ContentView.EmptyState(text: "x", retry: true))
}

/// An unsupported Steinberg model is never opened: no session, no MIDI port, nothing sent, also after a USB change.
@MainActor @Test func unsupportedModelIsNeverOpened() async {
    let model = MixerModel()
    model.scan = { USBScan.classify([SteinbergUSBDevice(location: 3, productID: 0x1700, name: "Steinberg UR44C")]) }
    var sessions = 0, opens = 0
    model.makeDevice = { mix, loc in
        sessions += 1
        return UR44Device(meterMix: mix, location: loc, retryDelay: 60, link: { _, _ in opens += 1; return SilentLink() })
    }
    model.connect()
    #expect(model.connection == .unsupported("Steinberg UR44C"))
    model.usbChanged(.changed)
    try? await Task.sleep(for: .milliseconds(800))
    #expect(model.connection == .unsupported("Steinberg UR44C") && sessions == 0 && opens == 0)
}

/// The no-device screen's view (not just the state behind it) holds the driver Link to Yamaha's page, and no
/// Try again button. Reads the built view tree, since the accessibility tree needs a TCC grant in tests.
@MainActor @Test func noDeviceScreenRendersTheDriverLink() throws {
    func tree(_ view: some View) -> (types: [String], urls: [URL]) {
        var types: [String] = [], urls: [URL] = []
        func walk(_ value: Any, _ depth: Int) {
            guard depth < 40 else { return }
            types.append(String(describing: type(of: value)))
            if let url = value as? URL { urls.append(url) }
            for child in Mirror(reflecting: value).children { walk(child.value, depth + 1) }
        }
        walk(view.body, 0)
        return (types, urls)
    }
    let none = tree(EmptyStateView(state: try #require(ContentView.emptyState(for: .noDevice))) {})
    #expect(none.types.contains { $0.hasPrefix("Link<") } && none.urls == [AppInfo.usbDriver])
    #expect(!none.types.contains { $0.hasPrefix("Button<") })
    let failed = tree(EmptyStateView(state: try #require(ContentView.emptyState(for: .failed("x")))) {})
    #expect(!failed.types.contains { $0.hasPrefix("Link<") } && failed.types.contains { $0.hasPrefix("Button<") })
}

/// Stream mix settings for one test only, so a choice saved by one test never leaks into another.
@MainActor func isolatedDefaults() -> UserDefaults {
    let name = "test.easymacdsp.streammix.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
}
