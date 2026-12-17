import Foundation

/// Wire format of the UR44 editor protocol. See re/PROTOCOL.md.
public enum SysEx {
    static func message(type: UInt8, _ payload: [UInt8]) -> [UInt8] { [0xF0, 0x43, type, 0x3E, 0x14] + payload + [0xF7] }
    static func encode(_ value: UInt32, bytes: Int) -> [UInt8] { (0..<bytes).map { UInt8((value >> UInt32(7 * (bytes - 1 - $0))) & 0x7F) } }
    static func decode(_ bytes: ArraySlice<UInt8>) -> UInt32 { bytes.reduce(0) { ($0 << 7) | UInt32($1 & 0x7F) } }

    public static func setParam(id: UInt16, index: Int, value: Int) -> [UInt8] {
        message(type: 0x10, [0x01, 0x01] + encode(UInt32(id), bytes: 3) + encode(UInt32(clamping: index), bytes: 3) + encode(UInt32(bitPattern: Int32(clamping: value)), bytes: 5))
    }
    public static let hello = message(type: 0x10, [0x00, 0x04, 0x02])
    public static let editorProbe = message(type: 0x30, [0x03, 0x09, 0x01])
    public static let editorProbeAck = message(type: 0x10, [0x03, 0x09, 0x01, 0x00])
    public static let requestState = message(type: 0x20, [0x01, 0x01] + encode(3, bytes: 5))
    public static let requestVersion = message(type: 0x30, [0x00, 0x70, 0x02])
    public static let metersOn = message(type: 0x30, [0x02, 0x02, 0x32, 0x7F])
    public static let metersOff = message(type: 0x30, [0x02, 0x02, 0x32, 0x00])

    public static func identify(name: String = "EDITOR", version: String = "2.3.0") -> [UInt8] {
        message(type: 0x10, [0x00, 0x01] + Array(name.utf8) + [0] + Array(version.utf8) + [0])
    }
    private static func insertCmd(_ op: UInt8, _ kind: UInt8, _ ch: Int, post: Bool? = nil) -> [UInt8] {
        message(type: 0x10, [0x03, 0x08, op, kind] + encode(UInt32(clamping: ch), bytes: 3) + (post.map { [$0 ? 0x01 : 0x00] } ?? []))
    }
    public static func assignChannelStrip(channel: Int, post: Bool) -> [UInt8] { insertCmd(1, 0, channel, post: post) }
    public static func releaseChannelStrip(channel: Int) -> [UInt8] { insertCmd(2, 0, channel) }
    public static func assignGuitarAmp(channel: Int, post: Bool) -> [UInt8] { insertCmd(1, 1, channel, post: post) }
    public static func releaseGuitarAmp(channel: Int) -> [UInt8] { insertCmd(2, 1, channel) }

    public enum Incoming: Equatable {
        case editorProbeReply, meters([Int]), version(boot: String, main: String), stateDump([UInt8])
        case paramChange(id: UInt16, index: Int, value: Int), other([UInt8])
    }

    public static func parse(_ m: [UInt8]) -> Incoming {
        guard m.count >= 7, m[0] == 0xF0, m[1] == 0x43, m.last == 0xF7 else { return .other(m) }
        if m[2] == 0x00, m[3] == 0x3E { return .stateDump(m) }
        guard m[3] == 0x3E, m[4] == 0x14, m[2] == 0x10 else { return .other(m) }
        let p = m[5..<(m.count - 1)], b = p.startIndex
        if p.count >= 2, p[b] == 0x02, p[b + 1] == 0x02 {
            let body = p.dropFirst(2); var vals: [Int] = []; vals.reserveCapacity(body.count / 3); var i = body.startIndex
            while i + 2 < body.endIndex { vals.append(Int(decode(body[i..<(i + 3)]))); i += 3 }
            return .meters(vals)
        }
        if p.count == 4, p[b] == 0x03, p[b + 1] == 0x09, p[b + 2] == 0x01 { return .editorProbeReply }
        if p.count >= 4, p[b] == 0x00, p[b + 1] == 0x70, p[b + 2] == 0x02 {
            let strs = String(decoding: p.dropFirst(4), as: UTF8.self).split(whereSeparator: { $0 == "\0" }).map { $0.trimmingCharacters(in: .whitespaces) }
            var boot = "", main = ""
            for (k, s) in strs.enumerated() where k + 1 < strs.count { if s == "BOOT" { boot = strs[k + 1] } else if s == "MAIN" { main = strs[k + 1] } }
            return .version(boot: boot, main: main)
        }
        if p.count == 13, p[b] == 0x01, p[b + 1] == 0x01, let id = UInt16(exactly: decode(p[(b + 2)..<(b + 5)])) {
            return .paramChange(id: id, index: Int(decode(p[(b + 5)..<(b + 8)])), value: Int(Int32(bitPattern: decode(p[(b + 8)..<(b + 13)]))))
        }
        return .other(m)
    }
}

/// Reassembles complete SysEx messages from arbitrary MIDI byte chunks, capped at 64 KB.
public struct SysExAssembler {
    public static let maxMessageSize = 65_536
    private var buf: [UInt8] = [], active = false
    public init() {}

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

public enum Hex {
    public static func decode(_ s: some StringProtocol) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(s.utf8.count / 2)
        var hi: UInt8?
        for c in s.utf8 {
            let v: UInt8
            if c >= 48 && c <= 57 { v = c - 48 }
            else if c >= 65 && c <= 70 { v = c - 55 }
            else if c >= 97 && c <= 102 { v = c - 87 }
            else { continue }
            if let h = hi { out.append((h << 4) | v); hi = nil } else { hi = v }
        }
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
public let paramByLowerName: [String: Param] = Dictionary(uniqueKeysWithValues: Param.allCases.compactMap { p in paramInfo[p.rawValue].map { ($0.name.lowercased(), p) } })

private func displayEntry(_ id: UInt16, _ value: Int) -> (String, String)? {
    guard let t = paramDisplayTable[id], displayTables.indices.contains(t), displayTables[t].values.indices.contains(value) else { return nil }
    return (displayTables[t].values[value], displayTables[t].unit)
}
public func displayText(_ id: UInt16, _ value: Int) -> String {
    guard let (s, unit) = displayEntry(id, value), !s.isEmpty else { return String(value) }
    return unit.isEmpty || s.hasSuffix("k") && unit == "Hz" ? (s.hasSuffix("k") ? s + "Hz" : s) : "\(s) \(unit)"
}
public func displayNumber(_ id: UInt16, _ value: Int) -> Double? {
    guard var s = displayEntry(id, value)?.0 else { return nil }
    if s == "-INF" { return -.infinity }; if s == "INF" { return .infinity }
    var mul = 1.0; if s.hasSuffix("k") { mul = 1000; s.removeLast() }
    return Double(s).map { $0 * mul }
}
