import Foundation

/// Full device state as returned for `SysEx.requestState`.
/// The dump carries its own format description, so nothing about the layout is hard-coded here.
public struct StateDump {
    public enum Value: Equatable { case int(Int), string(String) }
    public enum ParseError: Error { case malformed(String) }

    /// Values per parameter ID, one entry per instance (e.g. 6 for per-input parameters).
    public private(set) var values: [UInt16: [Value]] = [:]
    /// Bytes of parameter data in the dump (0: no parameter carries a value, whatever the format lists).
    public private(set) var dataSize = 0
    /// Parameter IDs in dump order with their instance count.
    public private(set) var layout: [(id: UInt16, instances: Int)] = []

    public func ints(_ id: UInt16) -> [Int] {
        (values[id] ?? []).map { if case .int(let v) = $0 { return v } else { return 0 } }
    }

    /// Groups of 8 bytes: 7 data bytes followed by one byte holding their top bits (bit 6 = first byte).
    static func unpack7(_ d: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(d.count)
        var i = d.startIndex
        while i < d.endIndex {
            let end = min(i + 8, d.endIndex)
            let full = end - i == 8
            let msb = full ? d[end - 1] : 0
            let dataEnd = full ? end - 1 : end
            for (k, j) in (i..<dataEnd).enumerated() { out.append(d[j] | (((msb >> UInt8(6 - k)) & 1) << 7)) }
            i = end
        }
        return out
    }

    public init(sysex m: [UInt8]) throws {
        guard m.count > 16, m[0] == 0xF0, m[1] == 0x43, m[2] == 0x00, m[3] == 0x3E else { throw ParseError.malformed("header") }
        let count = (Int(m[4]) << 7) | Int(m[5])
        guard m.count >= 6 + count + 2 else { throw ParseError.malformed("length") }
        let body = m[6..<(6 + count)]
        let u = StateDump.unpack7(body.dropFirst(8))
        func u16(_ p: Int) -> Int { (Int(u[p]) << 8) | Int(u[p + 1]) }
        func u32(_ p: Int) -> Int { (u16(p) << 16) | u16(p + 2) }
        guard u.count > 64, Array(u[0..<5]) == Array("F_All".utf8) else { throw ParseError.malformed("F_All") }
        var p = 32
        let fEnd = 32 + u32(28)
        guard fEnd + 32 <= u.count else { throw ParseError.malformed("format length") }

        struct Entry { let id: UInt16; let type: UInt8; let size: Int; let length: Int }
        var groups: [(Int, [Entry])] = []
        while p < fEnd {
            guard u[p] == 0x80 else { throw ParseError.malformed("group marker at \(p)") }
            let n = u16(p + 2); p += 4
            var ents: [Entry] = []
            while p < fEnd, u[p] != 0x80 {
                let id = UInt16(u16(p)), type = u[p + 2], size = Int(u[p + 3]); p += 4
                var len = 1
                if type == 0x40 { len = u16(p); p += 2 }
                ents.append(Entry(id: id, type: type, size: size, length: len))
            }
            groups.append((n, ents))
        }
        guard Array(u[p..<(p + 5)]) == Array("D_All".utf8) else { throw ParseError.malformed("D_All") }
        let dLen = u32(p + 28); p += 32
        dataSize = dLen
        let dStart = p
        for (n, ents) in groups {
            for e in ents {
                var vals: [Value] = []
                for _ in 0..<n {
                    let width = e.size * e.length
                    guard p + width <= u.count else { throw ParseError.malformed("data overrun") }
                    let raw = u[p..<(p + width)]; p += width
                    if e.type == 0x40 {
                        vals.append(.string(String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)))
                    } else {
                        var v = raw.reduce(0) { ($0 << 8) | Int($1) }
                        if e.type == 0x00, let first = raw.first, first & 0x80 != 0 { v -= 1 << (8 * width) }
                        vals.append(.int(v))
                    }
                }
                values[e.id] = vals
                layout.append((e.id, n))
            }
        }
        guard p - dStart == dLen else { throw ParseError.malformed("consumed \(p - dStart) of \(dLen)") }
    }
}
