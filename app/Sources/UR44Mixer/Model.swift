import AppKit
import EasyKit
import Observation
import UR44Kit

/// Things that have a level, mute and solo in a mix: the six inputs and the DAW return.
enum Source: Hashable {
    case input(Int), daw
    var slot: Int { if case .input(let c) = self { return c } else { return 6 } }
    static let all: [Source] = (0..<6).map { .input($0) } + [.daw]
}

@MainActor
@Observable
final class MixerModel {
    enum Connection: Equatable {
        case idle, connecting, ready, demo
        /// No UR44 on USB. Connects on its own when one is plugged in.
        case noDevice
        /// Another Steinberg UR model is connected; it is never sent anything.
        case unsupported(String)
        case failed(String)
    }

    var connection: Connection = .idle {
        didSet { if connection != oldValue { Diagnostics.logger.notice("UR44 connection: \(self.connection.diagnosticText, privacy: .public)") } }
    }
    var firmware = "" {
        didSet { if !firmware.isEmpty, firmware != oldValue { Diagnostics.logger.notice("UR44 firmware \(self.firmware, privacy: .public)") } }
    }
    /// False when the UR44 reports a firmware version this app was not tested with.
    var firmwareTested: Bool { firmware.isEmpty || firmware == "demo" || UR44Device.testedFirmware.contains(firmware) }
    /// Called when the UR44 goes away while connected, and when it is ready again.
    var onDeviceLost: (() -> Void)?
    var onDeviceReady: (() -> Void)?
    /// Current value of every parameter, one entry per instance.
    private(set) var state: [UInt16: [Int]] = [:]
    /// 22 meters as (level, peak hold) raw values.
    private(set) var meters = [Int](repeating: 0, count: 44)
    /// Mix shown in the window: 0 = MIX 1, 1 = MIX 2.
    var mix = 0 { didSet { if mix != oldValue { device?.setMeterMix(mix) } } }
    /// Input whose insert effects the editor shows.
    var selectedChannel = 0
    /// The mute the user asked for, per mix and source, independent of what solo currently forces.
    private var userOn = [[Int]](repeating: [Int](repeating: 1, count: 7), count: 2)

    private var device: UR44Device?
    /// Seams for tests: how the model looks at USB and opens a session.
    var scan: () -> Hardware = { USBScan.current() }
    var makeDevice: (_ meterMix: Int, _ location: UInt32?) -> UR44Device = { UR44Device(meterMix: $0, location: $1) }
    private var location: UInt32?
    private var watcher: USBWatcher?
    private var lastHardware: Hardware?
    private var hardwareCheckPending = false
    /// The UR44 went away since the last check: even the same port then means a new session.
    private var sawRemoval = false
    static let stockEditorBundleID = "com.yamaha.dspMixFx_UR44"

    // MARK: Connection

    func connect() {
        // A new attempt (Try again) ends the old session like an unplug: stream mixes and routing stop and are
        // queued to start again once a session is ready, even when the UR44 is gone before USB says so.
        if let old = device { old.disconnect(); device = nil; audioLost() }
        // A removal seen before this attempt belongs to the old session; the pending check must not end this one.
        sawRemoval = false
        location = nil
        if let path = ProcessInfo.processInfo.environment["UR44_DEMO"] { loadDemo(path); return }
        if watcher == nil {
            watcher = USBWatcher { [weak self] change in MainActor.assumeIsolated { self?.usbChanged(change) } }
            // Control ports gone while USB stayed up: the same as the UR44 going away and coming back.
            NotificationCenter.default.addObserver(forName: Transport.portsGone, object: nil, queue: .main) { [weak self] note in
                let loc = note.userInfo?["location"] as? UInt32
                MainActor.assumeIsolated { self?.usbChanged(.ur44Removed(location: loc)) }
            }
        }
        let hardware = scan()
        lastHardware = hardware
        switch hardware {
        case .none: connection = .noDevice; return
        case .unsupported(let name): connection = .unsupported(name); return
        case .ur44(let loc): location = loc
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: Self.stockEditorBundleID).isEmpty {
            connection = .failed(String(localized: "dspMixFx UR44 is running. Quit it first: only one editor can control the UR44 at a time."))
            return
        }
        let dev = makeDevice(mix, location)
        dev.onStatus = { [weak self] s in
            guard let self else { return }
            switch s {
            case .connecting: self.connection = .connecting
            case .ready: self.connection = .ready; self.audioReady()
            case .failed(let why): self.connection = .failed(Self.describe(why)); self.audioLost()
            }
        }
        dev.onState = { [weak self] dump in self?.apply(dump) }
        dev.onMeters = { [weak self] v in if v.count == 44 { self?.meters = v } }
        dev.onVersion = { [weak self] _, main in self?.firmware = main }
        device = dev
        firmware = ""
        dev.connect()
    }

    /// Where failure details go: the diagnostics log (Help > Copy Diagnostics). Tests replace it.
    static var logError: (String) -> Void = { Diagnostics.logger.error("\($0, privacy: .public)") }

    static func describe(_ f: UR44Device.Failure) -> String {
        switch f {
        case .deviceNotFound: return String(localized: "No Steinberg UR44 found on USB.")
        case .driverMissing: return String(localized: "The UR44 is connected, but its control port did not appear. Install the Yamaha Steinberg USB driver and try again.")
        case .noAnswer: return String(localized: "The UR44 did not answer. Is dspMixFx or a DAW extension still connected to it?")
        case .unreadableState(let detail):
            // The parser's detail is English and technical: it goes to the diagnostics report, not the window.
            logError("Unreadable state dump: \(detail)")
            return String(localized: "Could not read the mixer state from the UR44, so EasyMacDSP changes nothing on it. Copy Diagnostics (Help menu) has the details.")
        case .midi(let what, let status):
            let part: String
            switch what {
            case "client": part = String(localized: "client", comment: "CoreMIDI object that could not be created")
            case "output port": part = String(localized: "output port", comment: "CoreMIDI object that could not be created")
            case "input port": part = String(localized: "input port", comment: "CoreMIDI object that could not be created")
            case "connect": part = String(localized: "connection", comment: "CoreMIDI object that could not be created")
            default:
                // A system error text, not one of the names above.
                logError("CoreMIDI failure: \(what) (\(status))")
                part = String(localized: "setup", comment: "CoreMIDI step that failed with a system error")
            }
            return String(localized: "CoreMIDI \(part) failed (\(status)).")
        }
    }

    /// USB notifications come in bursts; look once things settle.
    /// The controlled UR44 going away counts as a removal even if it is back at the same port by the next check;
    /// another UR44 going away does not.
    func usbChanged(_ change: USBChange) {
        if case .ur44Removed(let loc) = change, loc == nil || loc == location { sawRemoval = true }
        guard !hardwareCheckPending else { return }
        hardwareCheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in MainActor.assumeIsolated {
            self?.hardwareCheckPending = false; self?.hardwareChanged()
        } }
    }

    private func hardwareChanged() {
        let hardware = scan(), replugged = sawRemoval
        sawRemoval = false
        defer { lastHardware = hardware }
        let r = Self.react(to: hardware, connection: connection, last: lastHardware, location: location,
                           replugged: replugged, hasDevice: device != nil)
        if r.dropSession {
            device?.linkLost(); device = nil; location = nil; firmware = ""
            audioLost()
        }
        switch r.next {
        case .keep: break
        case .reconnect: connect()
        case .show: show(hardware)
        }
    }

    enum NextStep: Equatable { case keep, reconnect, show }

    /// What a USB change means for the session: whether to drop it (stopping stream mixes and routing through
    /// `onDeviceLost`) and what to do next. `replugged`: the UR44 itself went away since the last check.
    static func react(to hardware: Hardware, connection: Connection, last: Hardware?, location: UInt32?,
                      replugged: Bool, hasDevice: Bool) -> (dropSession: Bool, next: NextStep) {
        let next: NextStep = if case .ur44 = hardware { .reconnect } else { .show }
        switch connection {
        case .demo: return (false, .keep)
        case .ready, .connecting:
            // A quick replug into the same port keeps the location, but the old MIDI session is gone.
            if case .ur44(let loc) = hardware, loc == location, !replugged { return (false, .keep) }
            return (true, next)
        case .idle, .noDevice, .unsupported:
            return (false, next)
        case .failed:
            // Retry on its own only when something was plugged in or out; a failed session still holds the
            // device and its stream mixes, so drop them first.
            guard hardware != last || replugged else { return (false, .keep) }
            return (hasDevice, next)
        }
    }

    private func show(_ hardware: Hardware) {
        switch hardware {
        case .none: connection = .noDevice
        case .unsupported(let name): connection = .unsupported(name)
        case .ur44: break
        }
    }

    func disconnect() { device?.disconnect(); device = nil }

    /// Stream mixes and routing are stopped once per lost session: a failed session stops them, and Try again or
    /// an unplug after that does not stop them again. The next ready session starts them.
    private var audioStopped = false
    private func audioReady() { audioStopped = false; onDeviceReady?() }
    private func audioLost() { if !audioStopped { audioStopped = true; onDeviceLost?() } }

    /// Stream mixes and app routing play through the UR44: stop them while it is gone (routing creates no new
    /// taps meanwhile) and start them again when a session is ready.
    func bindAudio(streams: some SessionAudio, router: some RoutingAudio) {
        onDeviceLost = { streams.suspend(); router.suspend() }
        onDeviceReady = { streams.resume(); router.resume() }
    }

    /// Re-read everything from the device (it does not report changes made elsewhere).
    func resync() { device?.requestState() }

    private func apply(_ dump: StateDump) {
        var s: [UInt16: [Int]] = [:]
        for (id, _) in dump.layout { s[id] = dump.ints(id) }
        state = s
        rebuildUserMutes()
    }

    private func loadDemo(_ path: String) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { connection = .failed(String(localized: "Demo file not readable")); return }
        let hex = text.filter { $0.isHexDigit }
        var bytes: [UInt8] = []; var i = hex.startIndex
        while i < hex.endIndex, let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) { bytes.append(UInt8(hex[i..<j], radix: 16) ?? 0); i = j }
        guard let dump = try? StateDump(sysex: bytes) else { connection = .failed(String(localized: "Demo dump not parseable")); return }
        apply(dump)
        var m = [Int](repeating: 0, count: 44)
        for (i, db) in [(0, -22.0), (1, -24.0), (4, -48.0), (5, -51.0), (6, -14.0), (7, -16.0), (8, -9.0), (9, -4.0)] {
            m[i * 2] = Int(8192 + db * 102.4); m[i * 2 + 1] = min(8192, m[i * 2] + 400)
        }
        meters = m; firmware = "demo"; connection = .demo
    }

    // MARK: Parameters

    func value(_ p: Param, _ index: Int = 0) -> Int {
        guard let v = state[p.rawValue], index >= 0, index < v.count else { return paramInfo[p.rawValue]?.defaultValue ?? 0 }
        return v[index]
    }

    func text(_ p: Param, _ index: Int = 0) -> String { parameterLabel(p, value(p, index)) }
    func range(_ p: Param) -> ClosedRange<Int> { let i = paramInfo[p.rawValue]!; return i.min...max(i.min, i.max) }

    func set(_ p: Param, _ index: Int = 0, _ newValue: Int) {
        guard let info = paramInfo[p.rawValue], var v = state[p.rawValue], index >= 0, index < v.count else { return }
        let clamped = min(info.max, max(info.min, newValue))
        guard v[index] != clamped else { return }
        v[index] = clamped; state[p.rawValue] = v
        device?.set(p, index: index, value: clamped)
        if !fromController { lastTouched = (p, index) }
    }

    /// Control changed most recently in the window; MIDI learn binds a hardware control to it.
    var lastTouched: (param: Param, index: Int)?
    private var fromController = false

    /// Apply a hardware controller value (0...127) to a parameter, scaled to its range. Two-state
    /// parameters toggle when the control goes above half; mutes go through the solo-aware path.
    func setFromController(_ p: Param, _ index: Int, cc: Int) {
        guard let info = paramInfo[p.rawValue] else { return }
        fromController = true; defer { fromController = false }
        let twoState = info.max - info.min == 1
        if twoState {
            guard cc >= 64 else { return }
            for m in 0..<2 { for src in Source.all where onParam(src, mix: m) == p && self.index(src) == index {
                userOn[m][src.slot] = 1 - userOn[m][src.slot]
                if let q = partner(src) { userOn[m][q.slot] = userOn[m][src.slot] }
                applyMutes(m); return
            } }
            if p == .haP48VOnf { return }                 // phantom power is never controller-driven
            set(p, index, value(p, index) == info.max ? info.min : info.max)
        } else {
            let v = info.min + Int((Double(cc) / 127 * Double(info.max - info.min)).rounded())
            set(p, index, v); mirrorLinkedIfSend(p, index)
        }
    }

    private func mirrorLinkedIfSend(_ p: Param, _ ch: Int) {
        if [.chSendMixBus1Level, .chSendMixBus2Level, .chSendFxBusLevel].contains(p) { mirrorLinked(p, ch, value(p, ch)) }
    }

    /// The UR44 moves the partner of a linked pair itself; mirror that locally instead of sending twice.
    private func mirrorLinked(_ p: Param, _ ch: Int, _ newValue: Int) {
        guard isLinked(ch), var v = state[p.rawValue], (ch ^ 1) < v.count else { return }
        v[ch ^ 1] = newValue; state[p.rawValue] = v
    }

    func setLinked(_ p: Param, _ ch: Int, _ newValue: Int) {
        set(p, ch, newValue)
        mirrorLinked(p, ch, value(p, ch))
    }

    func setAllInstances(_ p: Param, _ newValue: Int) {
        for i in 0..<(state[p.rawValue]?.count ?? 0) { set(p, i, newValue) }
    }

    func isLinked(_ ch: Int) -> Bool { value(.chPairOnf, ch) == 1 }

    func setPairLinked(_ pair: Int, _ linked: Bool) {
        set(.chPairOnf, pair * 2, linked ? 1 : 0); set(.chPairOnf, pair * 2 + 1, linked ? 1 : 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.resync() }
    }

    // MARK: Per-mix parameters

    func levelParam(_ src: Source) -> Param {
        switch src { case .input: return mix == 0 ? .chSendMixBus1Level : .chSendMixBus2Level
                     case .daw: return mix == 0 ? .dawSendMixBus1Level : .dawSendMixBus2Level }
    }
    func onParam(_ src: Source, mix m: Int? = nil) -> Param {
        let mx = m ?? mix
        switch src { case .input: return mx == 0 ? .chSendMixBus1Onf : .chSendMixBus2Onf
                     case .daw: return mx == 0 ? .dawSendMixBus1Onf : .dawSendMixBus2Onf }
    }
    func soloParam(_ src: Source, mix m: Int? = nil) -> Param {
        let mx = m ?? mix
        switch src { case .input: return mx == 0 ? .chSendMixBus1SoloOnf : .chSendMixBus2SoloOnf
                     case .daw: return mx == 0 ? .dawSendMixBus1SoloOnf : .dawSendMixBus2SoloOnf }
    }
    func panParam(_ src: Source) -> Param {
        switch src { case .input: return mix == 0 ? .chSendMixBus1Pan : .chSendMixBus2Pan
                     case .daw: return mix == 0 ? .dawSendMixBus1Bal : .dawSendMixBus2Bal }
    }
    var masterLevel: Param { mix == 0 ? .masterMixBus1Level : .masterMixBus2Level }
    var masterOn: Param { mix == 0 ? .masterMixBus1Onf : .masterMixBus2Onf }
    var masterBal: Param { mix == 0 ? .masterMixBus1Bal : .masterMixBus2Bal }
    var revReturn: Param { mix == 0 ? .fxRevBus1Level : .fxRevBus2Level }
    var revOn: Param { mix == 0 ? .fxRevMixBus1Onf : .fxRevMixBus2Onf }

    private func index(_ src: Source) -> Int { if case .input(let c) = src { return c } else { return 0 } }

    // MARK: Mute and solo
    //
    // Like dspMixFx, solo is done by the editor: while any source of a mix is soloed, every other
    // source is switched off in that mix and switched back to the user's own mute state afterwards.

    func isMuted(_ src: Source) -> Bool { userOn[mix][src.slot] == 0 }
    func isSoloed(_ src: Source) -> Bool { value(soloParam(src), index(src)) == 1 }
    func anySolo(mix m: Int? = nil) -> Bool { Source.all.contains { value(soloParam($0, mix: m), index($0)) == 1 } }
    /// True when the source is silent only because something else is soloed.
    func isSilencedBySolo(_ src: Source) -> Bool { anySolo() && !isSoloed(src) }

    private func partner(_ src: Source) -> Source? {
        if case .input(let c) = src, isLinked(c) { return .input(c ^ 1) }
        return nil
    }

    func isMutedInAllMixes(_ src: Source) -> Bool { userOn[0][src.slot] == 0 && userOn[1][src.slot] == 0 }

    /// Mute or unmute a source in the shown mix, or in both mixes.
    func setMuted(_ src: Source, _ muted: Bool, inAllMixes: Bool) {
        for m in (inAllMixes ? [0, 1] : [mix]) {
            userOn[m][src.slot] = muted ? 0 : 1
            applyMutes(m)
        }
    }

    func toggleMute(_ src: Source) {
        let new = userOn[mix][src.slot] == 0 ? 1 : 0
        userOn[mix][src.slot] = new
        if let p = partner(src) { userOn[mix][p.slot] = new }
        applyMutes(mix)
    }

    func toggleSolo(_ src: Source) {
        let new = isSoloed(src) ? 0 : 1
        set(soloParam(src), index(src), new)
        if let p = partner(src), var v = state[soloParam(p).rawValue] { v[index(p)] = new; state[soloParam(p).rawValue] = v }
        applyMutes(mix)
    }

    private func applyMutes(_ m: Int) {
        let solo = anySolo(mix: m)
        for src in Source.all {
            let want = solo ? (value(soloParam(src, mix: m), index(src)) == 1 ? 1 : 0) : userOn[m][src.slot]
            set(onParam(src, mix: m), index(src), want)
        }
    }

    private func rebuildUserMutes() {
        for m in 0..<2 {
            let solo = anySolo(mix: m)
            for src in Source.all {
                let on = value(onParam(src, mix: m), index(src))
                // While a solo is active the stored on/off state reflects the solo, not the user's mutes.
                userOn[m][src.slot] = solo ? (value(soloParam(src, mix: m), index(src)) == 1 ? on : 1) : on
            }
        }
    }

    // MARK: Insert effects

    /// Channel strip number (1...4) inserted on an input, or 0. `post` tells which insert position it uses.
    func strip(for ch: Int) -> (number: Int, post: Bool) {
        let pre = value(.chFxInsPrePatch, ch), post = value(.chFxInsPostPatch, ch)
        return pre > 0 ? (pre, false) : (post, post > 0)
    }

    func hasGuitarAmp(_ ch: Int) -> Bool { value(.chGtrFxInsPrePatch, ch) == 1 || value(.chGtrFxInsPostPatch, ch) == 1 }

    func setStrip(_ ch: Int, inserted: Bool, post: Bool) {
        guard let device else { return }
        device.sendRaw(SysEx.releaseChannelStrip(channel: ch))
        if inserted { device.sendRaw(SysEx.assignChannelStrip(channel: ch, post: post)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.resync() }
    }

    /// The single guitar amp can sit on one mono (unlinked) input.
    func setGuitarAmp(_ ch: Int, inserted: Bool) {
        guard let device else { return }
        for c in 0..<6 where hasGuitarAmp(c) { device.sendRaw(SysEx.releaseGuitarAmp(channel: c)) }
        if inserted { device.sendRaw(SysEx.assignGuitarAmp(channel: ch, post: false)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.resync() }
    }

    /// Set a channel-strip parameter; a stereo-linked strip pair is kept identical.
    func setFx(_ p: Param, strip n: Int, _ newValue: Int) {
        guard n >= 1 else { return }
        set(p, n - 1, newValue)
        if value(.fxStereoLinkOnf, n - 1) == 1 {
            let other = ((n - 1) ^ 1)
            if value(.fxStereoLinkOnf, other) == 1, stripInUse(other + 1) { set(p, other, newValue) }
        }
    }

    private func stripInUse(_ n: Int) -> Bool {
        (0..<6).contains { value(.chFxInsPrePatch, $0) == n || value(.chFxInsPostPatch, $0) == n }
    }

    static let morphPairs: [(Param, Param)] = [
        (.fxCompAttack, .morphCompAttack), (.fxCompRelease, .morphCompRelease), (.fxCompRatio, .morphCompRatio), (.fxCompKnee, .morphCompKnee),
        (.fxCompThreshOfst, .morphCompThreshOfst), (.fxCompMakeupOfst, .morphCompMakeupOfst), (.fxCompScFreq, .morphCompScFreq),
        (.fxCompScGain, .morphCompScGain), (.fxCompScQual, .morphCompScQual), (.fxEqHsvFreq, .morphEqHsvFreq), (.fxEqHsvGain, .morphEqHsvGain),
        (.fxEqMidFreq, .morphEqMidFreq), (.fxEqMidGain, .morphEqMidGain), (.fxEqMidQual, .morphEqMidQual), (.fxEqLsvFreq, .morphEqLsvFreq),
        (.fxEqLsvGain, .morphEqLsvGain), (.fxEqPeqGain, .morphEqPeqGain)]

    /// MORPH sweeps the compressor and EQ through the strip's nine stored "sweet spot" settings.
    /// The interpolation between the nine points is this app's own (linear); dspMixFx's exact curve is not known.
    func setMorph(strip n: Int, _ newValue: Int) {
        guard n >= 1 else { return }
        setFx(.fxMorphValue, strip: n, newValue)
        let pos = Double(value(.fxMorphValue, n - 1)) / 120 * 8
        let lo = min(7, Int(pos)), frac = pos - Double(lo)
        for (fx, morph) in Self.morphPairs {
            let a = Double(value(morph, (n - 1) * 9 + lo)), b = Double(value(morph, (n - 1) * 9 + lo + 1))
            let v = fx == .fxCompKnee ? (frac < 0.5 ? a : b) : a + (b - a) * frac
            setFx(fx, strip: n, Int(v.rounded()))
        }
    }

    // MARK: Meters

    /// Meter level and peak hold in dBFS for meter index 0...21.
    func meter(_ i: Int) -> (level: Double, peak: Double) {
        (Meter.dBFS(meters[i * 2]), Meter.dBFS(meters[i * 2 + 1]))
    }

    // MARK: Scenes (stored by this app as files; the UR44's own scene memory is not used)

    /// Parameters a scene never changes: phantom power (safety), sample rate, meter routing,
    /// the strips' stored morph tables and insert assignments (which need their own commands).
    private static let sceneExcluded: Set<Param> = {
        var s: Set<Param> = [.haP48VOnf, .sysFsCode, .patchDawMeter, .patchMasterMeter, .sysSoloOnf, .morphSystemId, .morphSystemName,
                             .chFxInsPrePatch, .chFxInsPostPatch, .chGtrFxInsPrePatch, .chGtrFxInsPostPatch]
        for (_, m) in morphPairs { s.insert(m) }
        return s
    }()

    func snapshot() -> [String: [Int]] {
        var out: [String: [Int]] = [:]
        for (id, v) in state { if let info = paramInfo[id] { out[info.name] = v } }
        return out
    }

    /// Apply a stored scene by sending every parameter that differs. Returns how many values changed.
    @discardableResult
    func recall(_ values: [String: [Int]]) -> Int {
        var changed = 0
        // Channel-strip inserts first, so strip parameters land on the right strips.
        if let pre = values["ChFxInsPrePatch"], let post = values["ChFxInsPostPatch"], pre.count == 6, post.count == 6, let device {
            for ch in stride(from: 0, to: 6, by: 1) where !(isLinked(ch) && ch % 2 == 1) {
                let want = pre[ch] > 0 ? (true, false) : (post[ch] > 0, true)
                let have = strip(for: ch)
                if (have.number > 0) != want.0 || (want.0 && have.post != want.1) {
                    device.sendRaw(SysEx.releaseChannelStrip(channel: ch))
                    if want.0 { device.sendRaw(SysEx.assignChannelStrip(channel: ch, post: want.1)) }
                    changed += 1
                }
            }
        }
        for p in Param.allCases where !Self.sceneExcluded.contains(p) {
            guard let info = paramInfo[p.rawValue], let want = values[info.name], let have = state[p.rawValue] else { continue }
            for i in 0..<min(want.count, have.count) where want[i] != have[i] { set(p, i, want[i]); changed += 1 }
        }
        rebuildUserMutes()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.resync() }
        return changed
    }
}

/// What bindAudio needs from the stream mixes and the app router (protocols so tests can watch the calls).
@MainActor protocol SessionAudio: AnyObject { func suspend(); func resume() }
@MainActor protocol RoutingAudio: AnyObject { func suspend(); func resume() }
extension StreamMixes: SessionAudio {}
extension AppRouter: RoutingAudio {}
