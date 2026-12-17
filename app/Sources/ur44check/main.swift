// ur44check: verifies UR44Kit against captured traffic, and can read a live device (read-only).
import Foundation
import UR44Kit

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }
func quitAfter(_ dev: UR44Device, _ code: Int32) { dev.disconnect(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(code) } }
func diffNames(_ a: StateDump, _ b: StateDump, values: Bool = false) -> [String] { a.layout.compactMap { a.values[$0.id] != b.values[$0.id] ? (values ? "\(paramInfo[$0.id]?.name ?? "\($0.id)"): \(a.ints($0.id)) -> \(b.ints($0.id))" : (paramInfo[$0.id]?.name ?? "\($0.id)")) : nil } }

func offline(_ path: String) {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { print("cannot read \(path)"); exit(2) }
    var rx = SysExAssembler(), tx = SysExAssembler(), sets = 0, dumps = 0, meters = 0, others: [String: Int] = [:], lastDump: StateDump?
    let knownHost: Set<[UInt8]> = [SysEx.hello, SysEx.editorProbe, SysEx.editorProbeAck, SysEx.requestState, SysEx.requestVersion, SysEx.metersOn, SysEx.metersOff, SysEx.identify()]
    for line in text.split(separator: "\n") {
        let f = line.split(separator: " "); guard f.count >= 6, f[1] == "MIDI", f[2] == "TX" || f[2] == "RX", let last = f.last else { continue }; let bytes = Hex.decode(last)
        if f[2] == "TX" {
            tx.feed(bytes) { m in
                if case .paramChange(let id, let idx, let val) = SysEx.parse(m) {
                    sets += 1; check(SysEx.setParam(id: id, index: idx, value: val) == m, "re-encode \(hex(m))"); check(paramInfo[id] != nil, "unknown param id \(id)")
                    if let info = paramInfo[id] { check(val >= info.min && val <= info.max, "\(info.name)=\(val) outside \(info.min)...\(info.max)") }
                } else if knownHost.contains(m) { others["known host message", default: 0] += 1 } else { others["UNKNOWN host \(hex(m))", default: 0] += 1; failures += 1 }
            }
        } else {
            rx.feed(bytes) { m in
                switch SysEx.parse(m) {
                case .meters(let v): meters += 1; check(v.count == 44, "meter count \(v.count)")
                case .stateDump(let raw): dumps += 1; do { lastDump = try StateDump(sysex: raw) } catch { check(false, "state dump: \(error)") }
                case .version(let b, let mn): others["version BOOT \(b) MAIN \(mn)", default: 0] += 1
                case .editorProbeReply: others["probe reply", default: 0] += 1; case .paramChange: others["device param change", default: 0] += 1
                case .other(let o): others["UNKNOWN device \(hex(Array(o.prefix(12))))", default: 0] += 1; failures += 1
                }
            }
        }
    }
    print("param changes re-encoded: \(sets), state dumps: \(dumps), meter frames: \(meters)"); others.sorted { $0.key < $1.key }.forEach { print("  \($0.key): \($0.value)") }
    if let d = lastDump {
        print("state: \(d.layout.count) parameters; MIX1 levels \(d.ints(Param.chSendMixBus1Level.rawValue)), MIX2 master \(d.ints(Param.masterMixBus2Level.rawValue))")
        let missing = paramInfo.keys.filter { d.values[$0] == nil }.sorted().compactMap { paramInfo[$0]?.name }
        print("table parameters not present in the dump: \(missing)"); check(missing.count <= 3, "unexpectedly many parameters missing from dump")
        d.layout.forEach { check(paramInfo[$0.id] != nil, "dump param \($0.id) not in table") }
    }
    check(Meter.dBFS(8192) == 0 && abs(Meter.dBFS(2028) + 60.2) < 0.05, "meter scale")
    check(Fader.dB(103) == 0 && Fader.dB(83) == -5 && Fader.dB(53) == -15 && Fader.value(dB: 0) == 103, "fader table")
    check(SysEx.setParam(id: 0x10, index: 4, value: -1) == Hex.decode("f043103e1401010000100000040f7f7f7f7ff7"), "negative value encoding")
}

func runLive(_ timeout: Double? = nil, setup: (UR44Device, @escaping (@escaping (StateDump) -> Void) -> Void) -> Void) {
    let dev = UR44Device(); var waiters: [(StateDump) -> Void] = []
    dev.onState = { d in let w = waiters; waiters = []; w.forEach { $0(d) } }; dev.onStatus = { if case .failed(let why) = $0 { print("FAILED: \(why)"); exit(1) } }
    setup(dev) { waiters.append($0) }; dev.connect(); if let t = timeout { DispatchQueue.main.asyncAfter(deadline: .now() + t) { print("timeout"); exit(1) } }; RunLoop.main.run()
}
func live(seconds: Double) {
    var frames = 0, peak = [Int](repeating: 0, count: 22)
    runLive { dev, _ in
        dev.onStatus = { print("status: \($0)") }; dev.onVersion = { print("firmware: BOOT \($0) MAIN \($1)") }
        dev.onTraffic = { out, b in print(out ? "  TX" : "  RX", b.count > 24 ? "\(hex(Array(b.prefix(24))))… (\(b.count) bytes)" : hex(b)) }
        dev.onMeters = { v in frames += 1; for i in 0..<22 where v.count == 44 { peak[i] = max(peak[i], v[i * 2]) } }
        dev.onState = { d in
            print("state: \(d.layout.count) parameters")
            for p in [Param.chSendMixBus2Pan, .chSendMixBus1Level, .chSendMixBus2Level, .chSendMixBus1Onf, .chSendMixBus2Onf, .dawSendMixBus1Level, .dawSendMixBus2Level, .dawSendMixBus2Onf, .masterMixBus1Level, .masterMixBus2Level, .masterMixBus2Onf, .patchLoopbackMode, .haP48VOnf] { print("  \(paramInfo[p.rawValue]?.name ?? "\(p.rawValue)") = \(d.ints(p.rawValue))") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { print("meter frames: \(frames); peak dBFS per meter: \(peak.map { $0 == 0 ? "-" : String(format: "%.0f", Meter.dBFS($0)) }.joined(separator: " "))"); quitAfter(dev, frames > 0 ? 0 : 1) }
    }
}
func selftest() {
    runLive(12) { dev, wait in
        func read(_ then: @escaping (StateDump) -> Void) { wait(then); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { dev.requestState() } }
        func finish() { print(failures == 0 ? "SELFTEST OK" : "SELFTEST: \(failures) FAILURE(S)"); quitAfter(dev, failures == 0 ? 0 : 1) }
        let pan = Param.chSendMixBus2Pan, lvl = Param.chSendMixBus2Level
        wait { d0 in
            let pan0 = d0.ints(pan.rawValue), lvl0 = d0.ints(lvl.rawValue), on0 = d0.ints(Param.chSendMixBus2Onf.rawValue)
            print("before: pan \(pan0) level \(lvl0) on \(on0) pair \(d0.ints(Param.chPairOnf.rawValue))")
            guard on0.count > 5, pan0.count > 4, lvl0.count > 5, on0[4] == 0, on0[5] == 0 else { print("inputs 5/6 are not muted in MIX 2 - not touching anything"); finish(); return }
            dev.set(pan, index: 4, value: 5); dev.set(lvl, index: 4, value: 100)
            read { d1 in
                let p1 = d1.ints(pan.rawValue), l1 = d1.ints(lvl.rawValue)
                print("after change: pan \(p1) level \(l1)"); check(p1.count > 4 && p1[4] == 5, "pan write not read back"); check(l1.count > 4 && l1[4] == 100, "level write not read back"); print("device mirrors linked partner level: \(l1.count > 5 && l1[5] == 100)")
                dev.set(pan, index: 4, value: pan0[4]); dev.set(lvl, index: 4, value: lvl0[4]); dev.set(lvl, index: 5, value: lvl0[5])
                read { d2 in
                    print("after restore: pan \(d2.ints(pan.rawValue)) level \(d2.ints(lvl.rawValue))"); check(d2.ints(pan.rawValue) == pan0 && d2.ints(lvl.rawValue) == lvl0, "restore mismatch")
                    let diff = diffNames(d0, d2); print("parameters differing from start: \(diff)"); check(diff.isEmpty, "state differs after restore"); finish()
                }
            }
        }
    }
}
func raw(_ payloads: [String]) {
    var extra: [[UInt8]] = []
    runLive(6 + Double(payloads.count)) { dev, wait in
        dev.onTraffic = { out, b in if !out, b.count < 64, b.count > 10 || (b.count > 5 && b[5] != 0x03) { extra.append(b) } }
        func step(_ i: Int, _ prev: StateDump) {
            guard i < payloads.count else { quitAfter(dev, 0); return }
            extra = []; dev.sendRaw([0xF0, 0x43, 0x10, 0x3E, 0x14] + Hex.decode(payloads[i]) + [0xF7])
            wait { d in let diff = diffNames(prev, d, values: true); print("\(payloads[i]): \(diff.isEmpty ? "(no change)" : diff.joined(separator: "; "))" + (extra.isEmpty ? "" : "  | device said: " + extra.map(hex).joined(separator: " "))); step(i + 1, d) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { dev.requestState() }
        }
        wait { step(0, $0) }
    }
}

let args = CommandLine.arguments
switch (args.count > 1 ? args[1] : "", args.count) {
case ("offline", 3...): offline(args[2]); print(failures == 0 ? "OK" : "\(failures) FAILURE(S)"); exit(failures == 0 ? 0 : 1)
case ("raw", 3...): raw(Array(args.dropFirst(2)))
case ("selftest", 2...): selftest()
case ("live", 2...): live(seconds: args.count > 2 ? Double(args[2]) ?? 3 : 3)
default: print("usage: ur44check offline <traffic.log> | live [seconds] | selftest"); exit(2)
}
