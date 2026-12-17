import AppKit
import EasyKit
import Observation
import UR44Kit

enum Source: Hashable {
    case input(Int), daw
    var slot: Int { if case .input(let c) = self { return c } else { return 6 } }
    var index: Int { if case .input(let c) = self { return c } else { return 0 } }
    static let all: [Source] = (0..<6).map { .input($0) } + [.daw]
}

/// Separate observable store for high-frequency meter updates so 30 Hz frames only invalidate meter leaf views.
@MainActor @Observable final class MeterStore {
    private(set) var raw = [Int](repeating: 0, count: 44)
    func update(_ values: [Int]) { if values.count == 44 { raw = values } }
    func clear() { if raw.contains(where: { $0 != 0 }) { raw = [Int](repeating: 0, count: 44) } }
    func reading(_ i: Int) -> (level: Double, peak: Double) {
        guard i >= 0, i * 2 + 1 < raw.count else { return (-.infinity, -.infinity) }
        return (Meter.dBFS(raw[i * 2]), Meter.dBFS(raw[i * 2 + 1]))
    }
}

@MainActor @Observable final class MixerModel {
    enum Connection: Equatable { case idle, connecting, ready, demo, noDevice, unsupported(String), failed(String) }
    enum NextStep: Equatable { case keep, reconnect, show }

    var connection: Connection = .idle { didSet { if connection != oldValue { Diagnostics.logger.notice("UR44 connection: \(self.connection.diagnosticText, privacy: .public)") } } }
    var firmware = "" { didSet { if !firmware.isEmpty, firmware != oldValue { Diagnostics.logger.notice("UR44 firmware \(self.firmware, privacy: .public)") } } }
    var firmwareTested: Bool { firmware.isEmpty || firmware == "demo" || UR44Device.testedFirmware.contains(firmware) }
    var onDeviceLost: (() -> Void)?
    var onDeviceReady: (() -> Void)?
    private(set) var state: [UInt16: [Int]] = [:]
    var mix = 0 { didSet { if mix != oldValue { device?.setMeterMix(mix) } } }
    var selectedChannel = 0
    var lastTouched: (param: Param, index: Int)?
    private(set) var isDimmed = UserDefaults.standard.object(forKey: "dimRestoreLevel") != nil
    private var dimRestoreLevel: Int? = UserDefaults.standard.object(forKey: "dimRestoreLevel") as? Int
    private var userOn = [[Int]](repeating: [Int](repeating: 1, count: 7), count: 2)

    @ObservationIgnored let meterStore = MeterStore()
    @ObservationIgnored private var cachedMicInputs: [Int] = (UserDefaults.standard.array(forKey: "micInputs") as? [Int]) ?? [0, 1]
    @ObservationIgnored private var device: UR44Device?
    @ObservationIgnored var scan: () -> Hardware = { USBScan.current() }
    @ObservationIgnored var makeDevice: (_ meterMix: Int, _ location: UInt32?) -> UR44Device = { UR44Device(meterMix: $0, location: $1) }
    @ObservationIgnored private var location: UInt32?
    @ObservationIgnored private var watcher: USBWatcher?
    @ObservationIgnored nonisolated(unsafe) private var portsGoneObserver: NSObjectProtocol?
    @ObservationIgnored private var lastHardware: Hardware?
    @ObservationIgnored private var hardwareCheckPending = false
    @ObservationIgnored private var sawRemoval = false
    @ObservationIgnored private var audioStopped = false
    @ObservationIgnored private var mainVisible = true
    @ObservationIgnored private var miniVisible = false
    @ObservationIgnored private var fromController = false

    static let stockEditorBundleID = "com.yamaha.dspMixFx_UR44"
    static var logError: (String) -> Void = { Diagnostics.logger.error("\($0, privacy: .public)") }

    deinit { if let obs = portsGoneObserver { NotificationCenter.default.removeObserver(obs) } }

    var metersWanted: Bool { mainVisible || miniVisible }
    func setMainVisible(_ v: Bool) { guard v != mainVisible else { return }; mainVisible = v; syncMeters() }
    func setMiniVisible(_ v: Bool) { guard v != miniVisible else { return }; miniVisible = v; syncMeters() }
    private func syncMeters() { device?.setMetersEnabled(metersWanted); if !metersWanted { meterStore.clear() } }

    // MARK: Connection

    func connect() {
        if let old = device { old.disconnect(); device = nil; audioLost() }
        sawRemoval = false; location = nil
        if let path = ProcessInfo.processInfo.environment["UR44_DEMO"] { loadDemo(path); return }
        if watcher == nil {
            watcher = USBWatcher { [weak self] c in MainActor.assumeIsolated { self?.usbChanged(c) } }
            portsGoneObserver = NotificationCenter.default.addObserver(forName: Transport.portsGone, object: nil, queue: .main) { [weak self] note in
                let loc = note.userInfo?["location"] as? UInt32
                MainActor.assumeIsolated { self?.usbChanged(.ur44Removed(location: loc)) }
            }
        }
        let hardware = scan(); lastHardware = hardware
        switch hardware {
        case .none: connection = .noDevice; return
        case .unsupported(let name): connection = .unsupported(name); return
        case .ur44(let loc): location = loc
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: Self.stockEditorBundleID).isEmpty {
            connection = .failed(String(localized: "dspMixFx UR44 is running. Quit it first: only one editor can control the UR44 at a time.")); return
        }
        let dev = makeDevice(mix, location)
        dev.setMetersEnabled(metersWanted)
        dev.onStatus = { [weak self] s in
            guard let self else { return }
            switch s {
            case .connecting: self.connection = .connecting
            case .ready: self.connection = .ready; self.audioReady()
            case .failed(let why): self.connection = .failed(Self.describe(why)); self.audioLost()
            }
        }
        dev.onState = { [weak self] in self?.apply($0) }
        dev.onMeters = { [weak self] in self?.meterStore.update($0) }
        dev.onVersion = { [weak self] _, main in self?.firmware = main }
        device = dev; firmware = ""; dev.connect()
    }

    static func describe(_ f: UR44Device.Failure) -> String {
        switch f {
        case .deviceNotFound: return String(localized: "No Steinberg UR44 found on USB.")
        case .driverMissing: return String(localized: "The UR44 is connected, but its control port did not appear. Install the Yamaha Steinberg USB driver and try again.")
        case .noAnswer: return String(localized: "The UR44 did not answer. Is dspMixFx or a DAW extension still connected to it?")
        case .unreadableState(let detail):
            logError("Unreadable state dump: \(detail)")
            return String(localized: "Could not read the mixer state from the UR44, so EasyMacDSP changes nothing on it. Copy Diagnostics (Help menu) has the details.")
        case .midi(let what, let status):
            let part: String
            switch what {
            case "client": part = String(localized: "client", comment: "CoreMIDI object that could not be created")
            case "output port": part = String(localized: "output port", comment: "CoreMIDI object that could not be created")
            case "input port": part = String(localized: "input port", comment: "CoreMIDI object that could not be created")
            case "connect": part = String(localized: "connection", comment: "CoreMIDI object that could not be created")
            default: logError("CoreMIDI failure: \(what) (\(status))"); part = String(localized: "setup", comment: "CoreMIDI step that failed with a system error")
            }
            return String(localized: "CoreMIDI \(part) failed (\(status)).")
        }
    }

    func usbChanged(_ change: USBChange) {
        if case .ur44Removed(let loc) = change, loc == nil || loc == location { sawRemoval = true }
        guard !hardwareCheckPending else { return }
        hardwareCheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in MainActor.assumeIsolated { self?.hardwareCheckPending = false; self?.hardwareChanged() } }
    }

    private func hardwareChanged() {
        let hardware = scan(), replugged = sawRemoval; sawRemoval = false; defer { lastHardware = hardware }
        let r = Self.react(to: hardware, connection: connection, last: lastHardware, location: location, replugged: replugged, hasDevice: device != nil)
        if r.dropSession { device?.linkLost(); device = nil; location = nil; firmware = ""; audioLost() }
        switch r.next {
        case .keep: break
        case .reconnect: connect()
        case .show: if case .none = hardware { connection = .noDevice } else if case .unsupported(let n) = hardware { connection = .unsupported(n) }
        }
    }

    static func react(to hardware: Hardware, connection: Connection, last: Hardware?, location: UInt32?, replugged: Bool, hasDevice: Bool) -> (dropSession: Bool, next: NextStep) {
        let next: NextStep = if case .ur44 = hardware { .reconnect } else { .show }
        switch connection {
        case .demo: return (false, .keep)
        case .ready, .connecting: if case .ur44(let loc) = hardware, loc == location, !replugged { return (false, .keep) }; return (true, next)
        case .idle, .noDevice, .unsupported: return (false, next)
        case .failed: return (hardware != last || replugged) ? (hasDevice, next) : (false, .keep)
        }
    }

    func disconnect() { device?.disconnect(); device = nil }
    private func audioReady() { audioStopped = false; onDeviceReady?() }
    private func audioLost() { if !audioStopped { audioStopped = true; onDeviceLost?() } }
    func bindAudio(streams: some SessionAudio, router: some RoutingAudio) { onDeviceLost = { streams.suspend(); router.suspend() }; onDeviceReady = { streams.resume(); router.resume() } }
    func resync() { device?.requestState() }
    private func scheduleResync(_ delay: Double = 0.3) { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.resync() } }

    private func apply(_ dump: StateDump) { state = Dictionary(uniqueKeysWithValues: dump.layout.map { ($0.id, dump.ints($0.id)) }); rebuildUserMutes() }

    private func loadDemo(_ path: String) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { connection = .failed(String(localized: "Demo file not readable")); return }
        guard let dump = try? StateDump(sysex: Hex.decode(text)) else { connection = .failed(String(localized: "Demo dump not parseable")); return }
        apply(dump)
        var m = [Int](repeating: 0, count: 44)
        for (idx, db) in [(0, -22.0), (1, -24.0), (4, -48.0), (5, -51.0), (6, -14.0), (7, -16.0), (8, -9.0), (9, -4.0)] {
            m[idx * 2] = Int(8192 + db * 102.4); m[idx * 2 + 1] = min(8192, m[idx * 2] + 400)
        }
        meterStore.update(m); firmware = "demo"; connection = .demo
    }

    // MARK: Parameters & per-mix lookup table

    func value(_ p: Param, _ index: Int = 0) -> Int {
        guard let v = state[p.rawValue], index >= 0, index < v.count else { return paramInfo[p.rawValue]?.defaultValue ?? 0 }
        return v[index]
    }
    func text(_ p: Param, _ index: Int = 0) -> String { parameterLabel(p, value(p, index)) }
    func range(_ p: Param) -> ClosedRange<Int> { paramInfo[p.rawValue].map { $0.min...max($0.min, $0.max) } ?? 0...1 }

    func set(_ p: Param, _ index: Int = 0, _ newValue: Int) {
        guard let info = paramInfo[p.rawValue], var v = state[p.rawValue], index >= 0, index < v.count else { return }
        let clamped = min(info.max, max(info.min, newValue)); guard v[index] != clamped else { return }
        v[index] = clamped; state[p.rawValue] = v; device?.set(p, index: index, value: clamped)
        if !fromController { lastTouched = (p, index) }
    }

    func setFromController(_ p: Param, _ index: Int, cc: Int) {
        guard let info = paramInfo[p.rawValue] else { return }
        fromController = true; defer { fromController = false }
        if info.max - info.min == 1 {
            guard cc >= 64 else { return }
            for m in 0..<2 {
                for src in Source.all where onParam(src, mix: m) == p && src.index == index {
                    userOn[m][src.slot] = 1 - userOn[m][src.slot]
                    if let q = partner(src) { userOn[m][q.slot] = userOn[m][src.slot] }
                    applyMutes(m); return
                }
            }
            if p == .haP48VOnf { return }
            set(p, index, value(p, index) == info.max ? info.min : info.max)
        } else {
            let v = info.min + Int((Double(cc) / 127 * Double(info.max - info.min)).rounded())
            set(p, index, v)
            if [.chSendMixBus1Level, .chSendMixBus2Level, .chSendFxBusLevel].contains(p) { mirrorLinked(p, index, value(p, index)) }
        }
    }

    private func mirrorLinked(_ p: Param, _ ch: Int, _ v: Int) { guard isLinked(ch), var a = state[p.rawValue], (ch ^ 1) < a.count else { return }; a[ch ^ 1] = v; state[p.rawValue] = a }
    func setLinked(_ p: Param, _ ch: Int, _ newValue: Int) { set(p, ch, newValue); mirrorLinked(p, ch, value(p, ch)) }
    func setAllInstances(_ p: Param, _ newValue: Int) { for i in 0..<(state[p.rawValue]?.count ?? 0) { set(p, i, newValue) } }
    func isLinked(_ ch: Int) -> Bool { value(.chPairOnf, ch) == 1 }
    func setPairLinked(_ pair: Int, _ linked: Bool) { set(.chPairOnf, pair * 2, linked ? 1 : 0); set(.chPairOnf, pair * 2 + 1, linked ? 1 : 0); scheduleResync() }

    private struct MixBus { let chLvl, dawLvl, chOn, dawOn, chSolo, dawSolo, chPan, dawBal, mLvl, mOn, mBal, revLvl, revOn: Param }
    private static let buses = [
        MixBus(chLvl: .chSendMixBus1Level, dawLvl: .dawSendMixBus1Level, chOn: .chSendMixBus1Onf, dawOn: .dawSendMixBus1Onf, chSolo: .chSendMixBus1SoloOnf, dawSolo: .dawSendMixBus1SoloOnf, chPan: .chSendMixBus1Pan, dawBal: .dawSendMixBus1Bal, mLvl: .masterMixBus1Level, mOn: .masterMixBus1Onf, mBal: .masterMixBus1Bal, revLvl: .fxRevBus1Level, revOn: .fxRevMixBus1Onf),
        MixBus(chLvl: .chSendMixBus2Level, dawLvl: .dawSendMixBus2Level, chOn: .chSendMixBus2Onf, dawOn: .dawSendMixBus2Onf, chSolo: .chSendMixBus2SoloOnf, dawSolo: .dawSendMixBus2SoloOnf, chPan: .chSendMixBus2Pan, dawBal: .dawSendMixBus2Bal, mLvl: .masterMixBus2Level, mOn: .masterMixBus2Onf, mBal: .masterMixBus2Bal, revLvl: .fxRevBus2Level, revOn: .fxRevMixBus2Onf),
    ]
    private func bus(_ m: Int? = nil) -> MixBus { Self.buses[(m ?? mix) == 0 ? 0 : 1] }
    func levelParam(_ s: Source) -> Param { if case .input = s { return bus().chLvl }; return bus().dawLvl }
    func onParam(_ s: Source, mix m: Int? = nil) -> Param { if case .input = s { return bus(m).chOn }; return bus(m).dawOn }
    func soloParam(_ s: Source, mix m: Int? = nil) -> Param { if case .input = s { return bus(m).chSolo }; return bus(m).dawSolo }
    func panParam(_ s: Source) -> Param { if case .input = s { return bus().chPan }; return bus().dawBal }
    var masterLevel: Param { bus().mLvl }; var masterOn: Param { bus().mOn }; var masterBal: Param { bus().mBal }
    var revReturn: Param { bus().revLvl }; var revOn: Param { bus().revOn }

    // MARK: Mute, solo & quick actions

    func isMuted(_ s: Source) -> Bool { userOn[mix][s.slot] == 0 }
    func isSoloed(_ s: Source) -> Bool { value(soloParam(s), s.index) == 1 }
    func anySolo(mix m: Int? = nil) -> Bool { Source.all.contains { value(soloParam($0, mix: m), $0.index) == 1 } }
    func isSilencedBySolo(_ s: Source) -> Bool { anySolo() && !isSoloed(s) }
    private func partner(_ s: Source) -> Source? { if case .input(let c) = s, isLinked(c) { return .input(c ^ 1) }; return nil }
    func isMutedInAllMixes(_ s: Source) -> Bool { userOn[0][s.slot] == 0 && userOn[1][s.slot] == 0 }
    func setMuted(_ s: Source, _ muted: Bool, inAllMixes: Bool) { for m in (inAllMixes ? [0, 1] : [mix]) { userOn[m][s.slot] = muted ? 0 : 1; applyMutes(m) } }
    func toggleMute(_ s: Source) { let n = 1 - userOn[mix][s.slot]; userOn[mix][s.slot] = n; if let p = partner(s) { userOn[mix][p.slot] = n }; applyMutes(mix) }
    func toggleSolo(_ s: Source) {
        let n = isSoloed(s) ? 0 : 1; set(soloParam(s), s.index, n)
        if let p = partner(s), var v = state[soloParam(p).rawValue], p.index < v.count { v[p.index] = n; state[soloParam(p).rawValue] = v }
        applyMutes(mix)
    }
    private func applyMutes(_ m: Int) {
        let solo = anySolo(mix: m)
        for s in Source.all { set(onParam(s, mix: m), s.index, solo ? (value(soloParam(s, mix: m), s.index) == 1 ? 1 : 0) : userOn[m][s.slot]) }
    }
    private func rebuildUserMutes() {
        for m in 0..<2 {
            let solo = anySolo(mix: m)
            for s in Source.all { let on = value(onParam(s, mix: m), s.index); userOn[m][s.slot] = solo ? (value(soloParam(s, mix: m), s.index) == 1 ? on : 1) : on }
        }
    }

    var micMuted: Bool { cachedMicInputs.allSatisfy { isMutedInAllMixes(.input($0)) } }
    func setMicMuted(_ muted: Bool) { cachedMicInputs.forEach { setMuted(.input($0), muted, inAllMixes: true) } }
    func toggleDim() {
        let d = UserDefaults.standard
        if let restore = dimRestoreLevel { set(.masterMixBus1Level, 0, restore); dimRestoreLevel = nil; isDimmed = false; d.removeObject(forKey: "dimRestoreLevel") }
        else { let now = value(.masterMixBus1Level); dimRestoreLevel = now; isDimmed = true; d.set(now, forKey: "dimRestoreLevel"); set(.masterMixBus1Level, 0, UR44Kit.Fader.value(dB: UR44Kit.Fader.dB(now) - 20)) }
    }
    func toggleLoopback() { set(.patchLoopbackMode, 0, 1 - value(.patchLoopbackMode)) }

    // MARK: Insert effects & scenes

    func strip(for ch: Int) -> (number: Int, post: Bool) { let pre = value(.chFxInsPrePatch, ch), post = value(.chFxInsPostPatch, ch); return pre > 0 ? (pre, false) : (post, post > 0) }
    func hasGuitarAmp(_ ch: Int) -> Bool { value(.chGtrFxInsPrePatch, ch) == 1 || value(.chGtrFxInsPostPatch, ch) == 1 }
    private func sendStripAssign(_ ch: Int, inserted: Bool, post: Bool) {
        guard let device else { return }; device.sendRaw(SysEx.releaseChannelStrip(channel: ch)); if inserted { device.sendRaw(SysEx.assignChannelStrip(channel: ch, post: post)) }
    }
    func setStrip(_ ch: Int, inserted: Bool, post: Bool) { sendStripAssign(ch, inserted: inserted, post: post); scheduleResync() }
    func setGuitarAmp(_ ch: Int, inserted: Bool) {
        guard let device else { return }
        for c in 0..<6 where hasGuitarAmp(c) { device.sendRaw(SysEx.releaseGuitarAmp(channel: c)) }
        if inserted { device.sendRaw(SysEx.assignGuitarAmp(channel: ch, post: false)) }
        scheduleResync()
    }
    func setFx(_ p: Param, strip n: Int, _ newValue: Int) {
        guard n >= 1 else { return }; set(p, n - 1, newValue)
        let other = (n - 1) ^ 1
        if value(.fxStereoLinkOnf, n - 1) == 1, value(.fxStereoLinkOnf, other) == 1,
           (0..<6).contains(where: { value(.chFxInsPrePatch, $0) == other + 1 || value(.chFxInsPostPatch, $0) == other + 1 }) { set(p, other, newValue) }
    }

    static let morphPairs: [(Param, Param)] = [
        (.fxCompAttack, .morphCompAttack), (.fxCompRelease, .morphCompRelease), (.fxCompRatio, .morphCompRatio), (.fxCompKnee, .morphCompKnee),
        (.fxCompThreshOfst, .morphCompThreshOfst), (.fxCompMakeupOfst, .morphCompMakeupOfst), (.fxCompScFreq, .morphCompScFreq),
        (.fxCompScGain, .morphCompScGain), (.fxCompScQual, .morphCompScQual), (.fxEqHsvFreq, .morphEqHsvFreq), (.fxEqHsvGain, .morphEqHsvGain),
        (.fxEqMidFreq, .morphEqMidFreq), (.fxEqMidGain, .morphEqMidGain), (.fxEqMidQual, .morphEqMidQual), (.fxEqLsvFreq, .morphEqLsvFreq),
        (.fxEqLsvGain, .morphEqLsvGain), (.fxEqPeqGain, .morphEqPeqGain)]

    func setMorph(strip n: Int, _ newValue: Int) {
        guard n >= 1 else { return }; setFx(.fxMorphValue, strip: n, newValue)
        let pos = Double(value(.fxMorphValue, n - 1)) / 120 * 8, lo = min(7, Int(pos)), frac = pos - Double(lo)
        for (fx, morph) in Self.morphPairs {
            let a = Double(value(morph, (n - 1) * 9 + lo)), b = Double(value(morph, (n - 1) * 9 + lo + 1))
            setFx(fx, strip: n, Int((fx == .fxCompKnee ? (frac < 0.5 ? a : b) : a + (b - a) * frac).rounded()))
        }
    }

    func meter(_ i: Int) -> (level: Double, peak: Double) { meterStore.reading(i) }

    private static let sceneExcluded: Set<Param> = Set([.haP48VOnf, .sysFsCode, .patchDawMeter, .patchMasterMeter, .sysSoloOnf, .morphSystemId, .morphSystemName, .chFxInsPrePatch, .chFxInsPostPatch, .chGtrFxInsPrePatch, .chGtrFxInsPostPatch] + morphPairs.map(\.1))
    func snapshot() -> [String: [Int]] { Dictionary(uniqueKeysWithValues: state.compactMap { id, v in paramInfo[id].map { ($0.name, v) } }) }

    @discardableResult
    func recall(_ values: [String: [Int]]) -> Int {
        var changed = 0
        if let pre = values["ChFxInsPrePatch"], let post = values["ChFxInsPostPatch"], pre.count == 6, post.count == 6, device != nil {
            for ch in 0..<6 where !(isLinked(ch) && ch % 2 == 1) {
                let want = pre[ch] > 0 ? (true, false) : (post[ch] > 0, true), have = strip(for: ch)
                if (have.number > 0) != want.0 || (want.0 && have.post != want.1) { sendStripAssign(ch, inserted: want.0, post: want.1); changed += 1 }
            }
        }
        for p in Param.allCases where !Self.sceneExcluded.contains(p) {
            guard let info = paramInfo[p.rawValue], let want = values[info.name], let have = state[p.rawValue] else { continue }
            for i in 0..<min(want.count, have.count) where want[i] != have[i] { set(p, i, want[i]); changed += 1 }
        }
        rebuildUserMutes(); scheduleResync(0.4); return changed
    }
}

@MainActor protocol SessionAudio: AnyObject { func suspend(); func resume() }
@MainActor protocol RoutingAudio: AnyObject { func suspend(); func resume() }
extension StreamMixes: SessionAudio {}
extension AppRouter: RoutingAudio {}
