import Foundation

/// Wire format of the UR44 editor protocol. See re/PROTOCOL.md.
public enum SysEx {
    static let head: [UInt8] = [0xF0, 0x43]
    static let model: [UInt8] = [0x3E, 0x14]

    static func message(type: UInt8, _ payload: [UInt8]) -> [UInt8] {
        head + [type] + model + payload + [0xF7]
    }

    /// 7 bits per byte, most significant first.
    static func encode(_ value: UInt32, bytes: Int) -> [UInt8] {
        (0..<bytes).map { UInt8((value >> UInt32(7 * (bytes - 1 - $0))) & 0x7F) }
    }

    static func decode(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.reduce(UInt32(0)) { ($0 << 7) | UInt32($1 & 0x7F) }
    }

    // MARK: Host -> device

    public static func setParam(id: UInt16, index: Int, value: Int) -> [UInt8] {
        message(type: 0x10, [0x01, 0x01]
            + encode(UInt32(id), bytes: 3)
            + encode(UInt32(index), bytes: 3)
            + encode(UInt32(bitPattern: Int32(value)), bytes: 5))
    }

    public static let hello: [UInt8] = message(type: 0x10, [0x00, 0x04, 0x02])
    public static let editorProbe: [UInt8] = message(type: 0x30, [0x03, 0x09, 0x01])
    public static let editorProbeAck: [UInt8] = message(type: 0x10, [0x03, 0x09, 0x01, 0x00])
    public static let requestState: [UInt8] = message(type: 0x20, [0x01, 0x01] + encode(3, bytes: 5))
    public static let requestVersion: [UInt8] = message(type: 0x30, [0x00, 0x70, 0x02])
    public static let metersOn: [UInt8] = message(type: 0x30, [0x02, 0x02, 0x32, 0x7F])
    public static let metersOff: [UInt8] = message(type: 0x30, [0x02, 0x02, 0x32, 0x00])

    public static func identify(name: String = "EDITOR", version: String = "2.3.0") -> [UInt8] {
        message(type: 0x10, [0x00, 0x01] + Array(name.utf8) + [0] + Array(version.utf8) + [0])
    }

    // MARK: Device -> host

    public enum Incoming: Equatable {
        case editorProbeReply
        case meters([Int])                    // 44 raw values: (level, peak hold) x 22
        case version(boot: String, main: String)
        case stateDump([UInt8])               // complete SysEx, parse with StateDump
        case paramChange(id: UInt16, index: Int, value: Int)
        case other([UInt8])
    }

    public static func parse(_ m: [UInt8]) -> Incoming {
        guard m.count >= 7, m[0] == 0xF0, m[1] == 0x43, m.last == 0xF7 else { return .other(m) }
        if m[2] == 0x00, m[3] == 0x3E { return .stateDump(m) }
        guard m[3] == 0x3E, m[4] == 0x14, m[2] == 0x10 else { return .other(m) }
        let p = Array(m[5..<(m.count - 1)])
        if p.count >= 2, p[0] == 0x02, p[1] == 0x02 {
            let body = p.dropFirst(2)
            var vals: [Int] = []; vals.reserveCapacity(body.count / 3)
            var i = body.startIndex
            while i + 2 < body.endIndex { vals.append(Int(decode(body[i..<(i + 3)]))); i += 3 }
            return .meters(vals)
        }
        if p.count == 4, p[0] == 0x03, p[1] == 0x09, p[2] == 0x01 { return .editorProbeReply }
        if p.count >= 4, p[0] == 0x00, p[1] == 0x70, p[2] == 0x02 {
            // 00 70 02 00 "BOOT\0\0\0\0" "V2.12 \0\0" "MAIN\0\0\0\0" "V2.12 \0\0"
            let strs = String(decoding: p.dropFirst(4), as: UTF8.self).split(whereSeparator: { $0 == "\0" }).map { $0.trimmingCharacters(in: .whitespaces) }
            var boot = "", main = ""
            for (k, s) in strs.enumerated() where k + 1 < strs.count {
                if s == "BOOT" { boot = strs[k + 1] } else if s == "MAIN" { main = strs[k + 1] }
            }
            return .version(boot: boot, main: main)
        }
        if p.count == 13, p[0] == 0x01, p[1] == 0x01 {
            let v = Int32(bitPattern: decode(p[8..<13]))
            return .paramChange(id: UInt16(decode(p[2..<5])), index: Int(decode(p[5..<8])), value: Int(v))
        }
        return .other(m)
    }
}

/// Reassembles complete SysEx messages from arbitrary MIDI byte chunks.
public struct SysExAssembler {
    private var buf: [UInt8] = []
    public init() {}

    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [[UInt8]] {
        var out: [[UInt8]] = []
        for b in bytes {
            if b == 0xF0 { buf = [b] }
            else if b == 0xF7 { if !buf.isEmpty { buf.append(b); out.append(buf); buf = [] } }
            else if b >= 0xF8 { continue }               // real-time bytes may interleave
            else if !buf.isEmpty { buf.append(b) }
        }
        return out
    }
}

/// Meter value conversion: 8192 = 0 dBFS, 102.4 units per dB, 0 = -80 dBFS or below.
public enum Meter {
    public static func dBFS(_ raw: Int) -> Double { raw <= 0 ? -.infinity : (Double(raw) - 8192) / 102.4 }
}

public enum Fader {
    public static func dB(_ value: Int) -> Double { faderDB[max(0, min(127, value))] }
    public static func label(_ value: Int) -> String {
        value <= 0 ? "-∞" : String(format: "%.2f", dB(value))
    }
    /// Nearest fader value for a gain in dB.
    public static func value(dB: Double) -> Int {
        if dB == -.infinity { return 0 }
        return (1...127).min(by: { abs(faderDB[$0] - dB) < abs(faderDB[$1] - dB) }) ?? 103
    }
}

public extension SysEx {
    /// Insert a channel strip on an input (the device picks the strip; a linked pair gets two).
    /// `post` selects the insert position stored in ChFxInsPostPatch instead of ChFxInsPrePatch.
    static func assignChannelStrip(channel: Int, post: Bool) -> [UInt8] {
        message(type: 0x10, [0x03, 0x08, 0x01, 0x00] + encode(UInt32(channel), bytes: 3) + [post ? 0x01 : 0x00])
    }
    static func releaseChannelStrip(channel: Int) -> [UInt8] {
        message(type: 0x10, [0x03, 0x08, 0x02, 0x00] + encode(UInt32(channel), bytes: 3))
    }
}

/// Text for a parameter value the way dspMixFx shows it (with unit), or the plain number if unknown.
public func displayText(_ id: UInt16, _ value: Int) -> String {
    guard let t = paramDisplayTable[id], value >= 0, value < displayTables[t].values.count else { return String(value) }
    let s = displayTables[t].values[value], unit = displayTables[t].unit
    if s.isEmpty { return String(value) }
    return unit.isEmpty || s.hasSuffix("k") && unit == "Hz" ? (s.hasSuffix("k") ? s + "Hz" : s) : "\(s) \(unit)"
}

/// Numeric reading of a display string ("19.0k" -> 19000, "-INF" -> -infinity), for drawing curves.
public func displayNumber(_ id: UInt16, _ value: Int) -> Double? {
    guard let t = paramDisplayTable[id], value >= 0, value < displayTables[t].values.count else { return nil }
    var s = displayTables[t].values[value]
    if s == "-INF" { return -.infinity }; if s == "INF" { return .infinity }
    var mul = 1.0
    if s.hasSuffix("k") { mul = 1000; s.removeLast() }
    return Double(s).map { $0 * mul }
}

public extension SysEx {
    /// Insert the guitar amp on an input. The UR44 only accepts this on an input that is not stereo-linked.
    static func assignGuitarAmp(channel: Int, post: Bool) -> [UInt8] {
        message(type: 0x10, [0x03, 0x08, 0x01, 0x01] + encode(UInt32(channel), bytes: 3) + [post ? 0x01 : 0x00])
    }
    static func releaseGuitarAmp(channel: Int) -> [UInt8] {
        message(type: 0x10, [0x03, 0x08, 0x02, 0x01] + encode(UInt32(channel), bytes: 3))
    }
}
