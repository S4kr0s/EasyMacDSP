// ur44check: verifies UR44Kit against captured traffic, and can read a live device (read-only).
//   ur44check offline <traffic.log>     decode every message in a urspy log, compare encoders with what dspMixFx sent
//   ur44check live [seconds]            connect, read state + version + meters, change nothing, disconnect
import Foundation
import UR44Kit

func hexBytes(_ s: Substring) -> [UInt8] {
    var out: [UInt8] = []; var i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); out.append(UInt8(s[i..<j], radix: 16)!); i = j }
    return out
}
func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }

func offline(_ path: String) {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { print("cannot read \(path)"); exit(2) }
    var rx = SysExAssembler(), tx = SysExAssembler()
    var sets = 0, dumps = 0, meters = 0, others: [String: Int] = [:]
    var lastDump: StateDump?
    for line in text.split(separator: "\n") {
        let f = line.split(separator: " ")
        guard f.count >= 6, f[1] == "MIDI", f[2] == "TX" || f[2] == "RX" else { continue }
        let bytes = hexBytes(f[f.count - 1])
        if f[2] == "TX" {
            for m in tx.feed(bytes) {
                // Host messages have the same framing; re-encode parameter changes and compare.
                if case .paramChange(let id, let index, let value) = SysEx.parse(m) {
                    sets += 1
                    check(SysEx.setParam(id: id, index: index, value: value) == m, "re-encode \(hex(m))")
                    check(paramInfo[id] != nil, "unknown param id \(id)")
                    if let info = paramInfo[id] { check(value >= info.min && value <= info.max, "\(info.name)=\(value) outside \(info.min)...\(info.max)") }
                } else if m == SysEx.hello || m == SysEx.editorProbe || m == SysEx.editorProbeAck || m == SysEx.requestState
                            || m == SysEx.requestVersion || m == SysEx.metersOn || m == SysEx.metersOff || m == SysEx.identify() {
                    others["known host message", default: 0] += 1
                } else { others["UNKNOWN host \(hex(m))", default: 0] += 1; failures += 1 }
            }
        } else {
            for m in rx.feed(bytes) {
                switch SysEx.parse(m) {
                case .meters(let v): meters += 1; check(v.count == 44, "meter count \(v.count)")
                case .stateDump(let raw):
                    dumps += 1
                    do { lastDump = try StateDump(sysex: raw) } catch { check(false, "state dump: \(error)") }
                case .version(let b, let mn): others["version BOOT \(b) MAIN \(mn)", default: 0] += 1
                case .editorProbeReply: others["probe reply", default: 0] += 1
                case .paramChange: others["device param change", default: 0] += 1
                case .other(let o): others["UNKNOWN device \(hex(Array(o.prefix(12))))", default: 0] += 1; failures += 1
                }
            }
        }
    }
    print("param changes re-encoded: \(sets), state dumps: \(dumps), meter frames: \(meters)")
    for (k, v) in others.sorted(by: { $0.key < $1.key }) { print("  \(k): \(v)") }
    if let d = lastDump {
        print("state: \(d.layout.count) parameters; MIX1 levels \(d.ints(Param.chSendMixBus1Level.rawValue)), MIX2 master \(d.ints(Param.masterMixBus2Level.rawValue))")
        let missing = paramInfo.keys.filter { d.values[$0] == nil }.sorted().map { paramInfo[$0]!.name }
        print("table parameters not present in the dump: \(missing)")
        check(missing.count <= 3, "unexpectedly many parameters missing from dump")
        for (id, _) in d.layout { check(paramInfo[id] != nil, "dump param \(id) not in table") }
    }
    check(Meter.dBFS(8192) == 0 && abs(Meter.dBFS(2028) + 60.2) < 0.05, "meter scale")
    check(Fader.dB(103) == 0 && Fader.dB(83) == -5 && Fader.dB(53) == -15 && Fader.value(dB: 0) == 103, "fader table")
    check(SysEx.setParam(id: 0x10, index: 4, value: -1) == hexBytes("f043103e1401010000100000040f7f7f7f7ff7"), "negative value encoding")
}

func live(seconds: Double) {
    let dev = UR44Device()
    var frames = 0, peak = [Int](repeating: 0, count: 22)
    dev.onStatus = { print("status: \($0)") }
    dev.onVersion = { print("firmware: BOOT \($0) MAIN \($1)") }
    dev.onTraffic = { out, b in print(out ? "  TX" : "  RX", b.count > 24 ? "\(hex(Array(b.prefix(24))))… (\(b.count) bytes)" : hex(b)) }
    dev.onMeters = { v in frames += 1; for i in 0..<22 where v.count == 44 { peak[i] = max(peak[i], v[i * 2]) } }
    dev.onState = { d in
        print("state: \(d.layout.count) parameters")
        for p in [Param.chSendMixBus2Pan, .chSendMixBus1Level, .chSendMixBus2Level, .chSendMixBus1Onf, .chSendMixBus2Onf, .dawSendMixBus1Level, .dawSendMixBus2Level,
                  .dawSendMixBus2Onf, .masterMixBus1Level, .masterMixBus2Level, .masterMixBus2Onf, .patchLoopbackMode, .haP48VOnf] {
            print("  \(paramInfo[p.rawValue]!.name) = \(d.ints(p.rawValue))")
        }
    }
    dev.connect()
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        print("meter frames: \(frames); peak dBFS per meter: \(peak.map { $0 == 0 ? "-" : String(format: "%.0f", Meter.dBFS($0)) }.joined(separator: " "))")
        dev.disconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(frames > 0 ? 0 : 1) }
    }
    RunLoop.main.run()
}

/// Write test on controls that are inaudible in the user's setup (input 5/6 in MIX 2, which are muted there):
/// change, read back from the device, restore, read back again.
func selftest() {
    let dev = UR44Device()
    var waiters: [(StateDump) -> Void] = []
    dev.onState = { d in let w = waiters; waiters = []; w.forEach { $0(d) } }
    dev.onStatus = { if case .failed(let why) = $0 { print("FAILED: \(why)"); exit(1) } }
    func read(_ then: @escaping (StateDump) -> Void) { waiters.append(then); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { dev.requestState() } }
    let pan = Param.chSendMixBus2Pan, lvl = Param.chSendMixBus2Level
    func finish() { dev.disconnect(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { print(failures == 0 ? "SELFTEST OK" : "SELFTEST: \(failures) FAILURE(S)"); exit(failures == 0 ? 0 : 1) } }
    waiters.append { d0 in
        let pan0 = d0.ints(pan.rawValue), lvl0 = d0.ints(lvl.rawValue), on0 = d0.ints(Param.chSendMixBus2Onf.rawValue), pair = d0.ints(Param.chPairOnf.rawValue)
        print("before: pan \(pan0) level \(lvl0) on \(on0) pair \(pair)")
        guard on0[4] == 0, on0[5] == 0 else { print("inputs 5/6 are not muted in MIX 2 - not touching anything"); finish(); return }
        dev.set(pan, index: 4, value: 5)
        dev.set(lvl, index: 4, value: 100)          // only channel 5: does the device move its linked partner?
        read { d1 in
            print("after change: pan \(d1.ints(pan.rawValue)) level \(d1.ints(lvl.rawValue))")
            check(d1.ints(pan.rawValue)[4] == 5, "pan write not read back")
            check(d1.ints(lvl.rawValue)[4] == 100, "level write not read back")
            print("device mirrors linked partner level: \(d1.ints(lvl.rawValue)[5] == 100)")
            dev.set(pan, index: 4, value: pan0[4])
            dev.set(lvl, index: 4, value: lvl0[4]); dev.set(lvl, index: 5, value: lvl0[5])
            read { d2 in
                print("after restore: pan \(d2.ints(pan.rawValue)) level \(d2.ints(lvl.rawValue))")
                check(d2.ints(pan.rawValue) == pan0 && d2.ints(lvl.rawValue) == lvl0, "restore mismatch")
                var diff: [String] = []
                for (id, _) in d0.layout where d0.values[id] != d2.values[id] { diff.append(paramInfo[id]?.name ?? "\(id)") }
                print("parameters differing from start: \(diff)")
                check(diff.isEmpty, "state differs after restore")
                finish()
            }
        }
    }
    dev.connect()
    DispatchQueue.main.asyncAfter(deadline: .now() + 12) { print("timeout"); exit(1) }
    RunLoop.main.run()
}

/// Send raw payloads (hex after "F0 43 10 3E 14", without F7) one at a time and print which parameters changed after each.
func raw(_ payloads: [String]) {
    let dev = UR44Device()
    var waiters: [(StateDump) -> Void] = []
    var extra: [[UInt8]] = []
    dev.onState = { d in let w = waiters; waiters = []; w.forEach { $0(d) } }
    dev.onTraffic = { out, b in if !out, b.count < 64, b.count > 10 || b[5] != 0x03 { extra.append(b) } }
    dev.onStatus = { if case .failed(let why) = $0 { print("FAILED: \(why)"); exit(1) } }
    func diff(_ a: StateDump, _ b: StateDump) -> String {
        var out: [String] = []
        for (id, _) in a.layout where a.values[id] != b.values[id] { out.append("\(paramInfo[id]?.name ?? "\(id)"): \(a.ints(id)) -> \(b.ints(id))") }
        return out.isEmpty ? "(no change)" : out.joined(separator: "; ")
    }
    func step(_ i: Int, _ prev: StateDump) {
        guard i < payloads.count else { dev.disconnect(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) }; return }
        let msg: [UInt8] = [0xF0, 0x43, 0x10, 0x3E, 0x14] + hexBytes(Substring(payloads[i])) + [0xF7]
        extra = []
        dev.sendRaw(msg)
        waiters.append { d in
            print("\(payloads[i]): \(diff(prev, d))" + (extra.isEmpty ? "" : "  | device said: " + extra.map(hex).joined(separator: " ")))
            step(i + 1, d)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { dev.requestState() }
    }
    waiters.append { d0 in step(0, d0) }
    dev.connect()
    DispatchQueue.main.asyncAfter(deadline: .now() + 6 + Double(payloads.count)) { print("timeout"); exit(1) }
    RunLoop.main.run()
}

let args = CommandLine.arguments
if args.count >= 3, args[1] == "offline" {
    offline(args[2])
    print(failures == 0 ? "OK" : "\(failures) FAILURE(S)")
    exit(failures == 0 ? 0 : 1)
} else if args.count >= 3, args[1] == "raw" {
    raw(Array(args.dropFirst(2)))
} else if args.count >= 2, args[1] == "selftest" {
    selftest()
} else if args.count >= 2, args[1] == "live" {
    live(seconds: args.count > 2 ? Double(args[2]) ?? 3 : 3)
} else {
    print("usage: ur44check offline <traffic.log> | live [seconds] | selftest"); exit(2)
}
