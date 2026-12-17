import Foundation

public enum SysEx {
    static func message(type: UInt8, _ payload: [UInt8]) -> [UInt8] { [0xF0, 0x43, type, 0x3E, 0x14] + payload + [0xF7] }
    static func encode(_ value: UInt32, bytes: Int) -> [UInt8] { (0..<bytes).map { UInt8((value >> UInt32(7 * (bytes - 1 - $0))) & 0x7F) } }
    static func decode(_ bytes: ArraySlice<UInt8>) -> UInt32 { bytes.reduce(0) { ($0 << 7) | UInt32($1 & 0x7F) } }

    public static func setParam(id: UInt16, index: Int, value: Int) -> [UInt8] { message(type: 0x10, [0x01, 0x01] + encode(UInt32(id), bytes: 3) + encode(UInt32(clamping: index), bytes: 3) + encode(UInt32(bitPattern: Int32(clamping: value)), bytes: 5)) }
    public static let hello = message(type: 0x10, [0x00, 0x04, 0x02]), editorProbe = message(type: 0x30, [0x03, 0x09, 0x01]), editorProbeAck = message(type: 0x10, [0x03, 0x09, 0x01, 0x00])
    public static let requestState = message(type: 0x20, [0x01, 0x01] + encode(3, bytes: 5)), requestVersion = message(type: 0x30, [0x00, 0x70, 0x02]), metersOn = message(type: 0x30, [0x02, 0x02, 0x32, 0x7F]), metersOff = message(type: 0x30, [0x02, 0x02, 0x32, 0x00])
    public static func identify(name: String = "EDITOR", version: String = "2.3.0") -> [UInt8] { message(type: 0x10, [0x00, 0x01] + Array(name.utf8) + [0] + Array(version.utf8) + [0]) }
    private static func insertCmd(_ op: UInt8, _ kind: UInt8, _ ch: Int, post: Bool? = nil) -> [UInt8] { message(type: 0x10, [0x03, 0x08, op, kind] + encode(UInt32(clamping: ch), bytes: 3) + (post.map { [$0 ? 0x01 : 0x00] } ?? [])) }
    public static func assignChannelStrip(channel: Int, post: Bool) -> [UInt8] { insertCmd(1, 0, channel, post: post) }
    public static func releaseChannelStrip(channel: Int) -> [UInt8] { insertCmd(2, 0, channel) }
    public static func assignGuitarAmp(channel: Int, post: Bool) -> [UInt8] { insertCmd(1, 1, channel, post: post) }
    public static func releaseGuitarAmp(channel: Int) -> [UInt8] { insertCmd(2, 1, channel) }

    public enum Incoming: Equatable { case editorProbeReply, meters([Int]), version(boot: String, main: String), stateDump([UInt8]), paramChange(id: UInt16, index: Int, value: Int), other([UInt8]) }
    public static func parse(_ m: [UInt8]) -> Incoming {
        guard m.count >= 7, m[0] == 0xF0, m[1] == 0x43, m.last == 0xF7 else { return .other(m) }
        if m[2] == 0x00, m[3] == 0x3E { return .stateDump(m) }
        guard m[3] == 0x3E, m[4] == 0x14, m[2] == 0x10 else { return .other(m) }
        let p = m[5..<(m.count - 1)], b = p.startIndex
        if p.count >= 2, p[b] == 0x02, p[b + 1] == 0x02 { let body = p.dropFirst(2); return .meters(stride(from: body.startIndex, to: body.endIndex - 2, by: 3).map { Int(decode(body[$0..<($0 + 3)])) }) }
        if p.count == 4, p[b] == 0x03, p[b + 1] == 0x09, p[b + 2] == 0x01 { return .editorProbeReply }
        if p.count >= 4, p[b] == 0x00, p[b + 1] == 0x70, p[b + 2] == 0x02 {
            let s = String(decoding: p.dropFirst(4), as: UTF8.self).split(separator: "\0").map { $0.trimmingCharacters(in: .whitespaces) }
            let val: (String) -> String = { k in s.firstIndex(of: k).flatMap { $0 + 1 < s.count ? s[$0 + 1] : nil } ?? "" }; return .version(boot: val("BOOT"), main: val("MAIN"))
        }
        if p.count == 13, p[b] == 0x01, p[b + 1] == 0x01, let id = UInt16(exactly: decode(p[(b + 2)..<(b + 5)])) { return .paramChange(id: id, index: Int(decode(p[(b + 5)..<(b + 8)])), value: Int(Int32(bitPattern: decode(p[(b + 8)..<(b + 13)])))) }
        return .other(m)
    }
}

public struct SysExAssembler {
    public static let maxMessageSize = 65_536; private var buf: [UInt8] = [], active = false; public init() {}
    public mutating func feed(_ bytes: some Sequence<UInt8>, onMessage: ([UInt8]) -> Void) {
        for b in bytes {
            if b == 0xF0 { buf.removeAll(keepingCapacity: true); buf.append(b); active = true }
            else if b == 0xF7 { if active { buf.append(b); onMessage(buf); buf.removeAll(keepingCapacity: true); active = false } }
            else if b >= 0xF8 { continue }
            else if active { if buf.count >= Self.maxMessageSize { buf.removeAll(keepingCapacity: true); active = false } else { buf.append(b) } }
        }
    }
    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [[UInt8]] { var out: [[UInt8]] = []; feed(bytes) { out.append($0) }; return out }
}

public struct StateDump {
    public enum Value: Equatable { case int(Int), string(String) }
    public enum ParseError: Error { case malformed(String) }
    public private(set) var values: [UInt16: [Value]] = [:], dataSize = 0, layout: [(id: UInt16, instances: Int)] = []
    public func ints(_ id: UInt16) -> [Int] { (values[id] ?? []).map { if case .int(let v) = $0 { return v } else { return 0 } } }

    static func unpack7(_ d: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = [], i = d.startIndex; out.reserveCapacity(d.count)
        while i < d.endIndex {
            let end = min(i + 8, d.endIndex), full = end - i == 8, msb = full ? d[end - 1] : 0
            for (k, j) in (i..<(full ? end - 1 : end)).enumerated() { out.append(d[j] | (((msb >> UInt8(6 - k)) & 1) << 7)) }; i = end
        }
        return out
    }
    public init(sysex m: [UInt8]) throws {
        guard m.count > 16, m[0] == 0xF0, m[1] == 0x43, m[2] == 0x00, m[3] == 0x3E, m[4] < 0x80, m[5] < 0x80 else { throw ParseError.malformed("header") }
        let count = (Int(m[4]) << 7) | Int(m[5]); guard count >= 8, m.count >= 8 + count else { throw ParseError.malformed("length") }
        let u = Self.unpack7(m[14..<(6 + count)])
        func be(_ p: Int, _ n: Int) throws -> Int { guard p >= 0, p + n <= u.count else { throw ParseError.malformed("oob") }; return u[p..<(p + n)].reduce(0) { ($0 << 8) | Int($1) } }
        guard u.count >= 64, u[0..<5].elementsEqual("F_All".utf8) else { throw ParseError.malformed("F_All") }
        let fLen = try be(28, 4), (fEnd, fOv) = 32.addingReportingOverflow(fLen); guard !fOv, fLen >= 0, fEnd <= u.count - 32 else { throw ParseError.malformed("format length") }
        var p = 32, groups: [(Int, [(id: UInt16, type: UInt8, size: Int, len: Int)])] = []
        while p < fEnd {
            guard p + 4 <= fEnd, u[p] == 0x80 else { throw ParseError.malformed("group") }
            let n = try be(p + 2, 2); p += 4; var ents: [(UInt16, UInt8, Int, Int)] = []
            while p < fEnd, u[p] != 0x80 {
                guard p + 4 <= fEnd else { throw ParseError.malformed("entry") }
                let id = UInt16(try be(p, 2)), type = u[p + 2], size = Int(u[p + 3]); p += 4
                var len = 1; if type == 0x40 { guard p + 2 <= fEnd else { throw ParseError.malformed("str len") }; len = try be(p, 2); p += 2 }
                ents.append((id, type, size, len))
            }
            groups.append((n, ents))
        }
        guard p == fEnd, p + 32 <= u.count, u[p..<(p + 5)].elementsEqual("D_All".utf8) else { throw ParseError.malformed("D_All") }
        let dLen = try be(p + 28, 4); p += 32; guard dLen >= 0, dLen <= u.count - p else { throw ParseError.malformed("data length") }
        dataSize = dLen; let dStart = p
        for (n, ents) in groups {
            for e in ents {
                let (w, wOv) = e.size.multipliedReportingOverflow(by: e.len), (tot, tOv) = n.multipliedReportingOverflow(by: w)
                guard !wOv, !tOv, w >= 0, tot <= u.count - p, (w > 0 || n <= 1024), (e.type == 0x40 || w <= 8) else { throw ParseError.malformed("data overrun") }
                var vals: [Value] = []; vals.reserveCapacity(n)
                for _ in 0..<n {
                    let raw = u[p..<(p + w)]; p += w
                    if e.type == 0x40 { vals.append(.string(String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self))) }
                    else { var uv = raw.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }; if e.type == 0x00, w > 0, w < 8, let first = raw.first, first & 0x80 != 0 { uv |= ~((UInt64(1) << (8 * w)) - 1) }; vals.append(.int(Int(Int64(bitPattern: uv)))) }
                }
                values[e.id] = vals; layout.append((e.id, n))
            }
        }
        guard p - dStart == dLen else { throw ParseError.malformed("consumed \(p - dStart) of \(dLen)") }
    }
}

public enum Hex {
    public static func decode(_ s: some StringProtocol) -> [UInt8] {
        var out: [UInt8] = [], hi: UInt8?; out.reserveCapacity(s.utf8.count / 2)
        for c in s.utf8 { let v: UInt8 = c >= 48 && c <= 57 ? c - 48 : c >= 65 && c <= 70 ? c - 55 : c >= 97 && c <= 102 ? c - 87 : 255; guard v < 16 else { continue }; if let h = hi { out.append((h << 4) | v); hi = nil } else { hi = v } }
        return out
    }
}
public enum Meter { public static func dBFS(_ raw: Int) -> Double { raw <= 0 ? -.infinity : (Double(raw) - 8192) / 102.4 } }
public enum Fader {
    public static func dB(_ value: Int) -> Double { faderDB[max(0, min(127, value))] }
    public static func label(_ value: Int) -> String { value <= 0 ? "-∞" : String(format: "%.2f", dB(value)) }
    public static func value(dB: Double) -> Int { dB == -.infinity ? 0 : ((1...127).min { abs(faderDB[$0] - dB) < abs(faderDB[$1] - dB) } ?? 103) }
}
public let paramByName: [String: Param] = Dictionary(uniqueKeysWithValues: Param.allCases.compactMap { p in paramInfo[p.rawValue].map { ($0.name, p) } })
public let paramByLowerName: [String: Param] = Dictionary(uniqueKeysWithValues: paramByName.map { ($0.key.lowercased(), $0.value) })

private func displayEntry(_ id: UInt16, _ value: Int) -> (String, String)? { guard let t = paramDisplayTable[id], displayTables.indices.contains(t), displayTables[t].values.indices.contains(value) else { return nil }; return (displayTables[t].values[value], displayTables[t].unit) }
public func displayText(_ id: UInt16, _ value: Int) -> String { guard let (s, u) = displayEntry(id, value), !s.isEmpty else { return String(value) }; return u.isEmpty || (s.hasSuffix("k") && u == "Hz") ? (s.hasSuffix("k") ? s + "Hz" : s) : "\(s) \(u)" }
public func displayNumber(_ id: UInt16, _ value: Int) -> Double? {
    guard var s = displayEntry(id, value)?.0 else { return nil }; if s == "-INF" { return -.infinity }; if s == "INF" { return .infinity }
    var mul = 1.0; if s.hasSuffix("k") { mul = 1000; s.removeLast() }; return Double(s).map { $0 * mul }
}
