import Foundation

/// Full device state as returned for `SysEx.requestState`. Layout is parsed from the dump's own `F_All` header.
public struct StateDump {
    public enum Value: Equatable { case int(Int), string(String) }
    public enum ParseError: Error { case malformed(String) }

    public private(set) var values: [UInt16: [Value]] = [:]
    public private(set) var dataSize = 0
    public private(set) var layout: [(id: UInt16, instances: Int)] = []

    public func ints(_ id: UInt16) -> [Int] { (values[id] ?? []).map { if case .int(let v) = $0 { return v } else { return 0 } } }

    static func unpack7(_ d: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(d.count); var i = d.startIndex
        while i < d.endIndex {
            let end = min(i + 8, d.endIndex), full = end - i == 8, msb = full ? d[end - 1] : 0, dataEnd = full ? end - 1 : end
            for (k, j) in (i..<dataEnd).enumerated() { out.append(d[j] | (((msb >> UInt8(6 - k)) & 1) << 7)) }
            i = end
        }
        return out
    }

    public init(sysex m: [UInt8]) throws {
        guard m.count > 16, m[0] == 0xF0, m[1] == 0x43, m[2] == 0x00, m[3] == 0x3E, m[4] < 0x80, m[5] < 0x80 else { throw ParseError.malformed("header") }
        let count = (Int(m[4]) << 7) | Int(m[5])
        guard count >= 8, m.count >= 8 + count else { throw ParseError.malformed("length") }
        let u = StateDump.unpack7(m[14..<(6 + count)])
        func u16(_ p: Int) throws -> Int { guard p >= 0, p + 2 <= u.count else { throw ParseError.malformed("oob u16 at \(p)") }; return (Int(u[p]) << 8) | Int(u[p + 1]) }
        func u32(_ p: Int) throws -> Int { guard p >= 0, p + 4 <= u.count else { throw ParseError.malformed("oob u32 at \(p)") }; return (Int(u[p]) << 24) | (Int(u[p + 1]) << 16) | (Int(u[p + 2]) << 8) | Int(u[p + 3]) }

        guard u.count >= 64, u[0..<5].elementsEqual("F_All".utf8) else { throw ParseError.malformed("F_All") }
        let fLen = try u32(28), (fEnd, fOv) = 32.addingReportingOverflow(fLen)
        guard !fOv, fLen >= 0, fEnd <= u.count - 32 else { throw ParseError.malformed("format length") }
        var p = 32, groups: [(Int, [(id: UInt16, type: UInt8, size: Int, length: Int)])] = []
        while p < fEnd {
            guard p + 4 <= fEnd, u[p] == 0x80 else { throw ParseError.malformed("group marker at \(p)") }
            let n = try u16(p + 2); p += 4
            var ents: [(id: UInt16, type: UInt8, size: Int, length: Int)] = []
            while p < fEnd, u[p] != 0x80 {
                guard p + 4 <= fEnd else { throw ParseError.malformed("entry at \(p)") }
                let id = UInt16(try u16(p)), type = u[p + 2], size = Int(u[p + 3]); p += 4
                var len = 1
                if type == 0x40 { guard p + 2 <= fEnd else { throw ParseError.malformed("string length at \(p)") }; len = try u16(p); p += 2 }
                ents.append((id, type, size, len))
            }
            groups.append((n, ents))
        }
        guard p == fEnd, p + 32 <= u.count, u[p..<(p + 5)].elementsEqual("D_All".utf8) else { throw ParseError.malformed("D_All") }
        let dLen = try u32(p + 28); p += 32
        guard dLen >= 0, dLen <= u.count - p else { throw ParseError.malformed("data length") }
        dataSize = dLen; let dStart = p
        for (n, ents) in groups {
            for e in ents {
                let (width, wOv) = e.size.multipliedReportingOverflow(by: e.length), (total, tOv) = n.multipliedReportingOverflow(by: width)
                guard !wOv, !tOv, width >= 0, total <= u.count - p, (width > 0 || n <= 1024) else { throw ParseError.malformed("data overrun") }
                if e.type != 0x40 { guard width <= 8 else { throw ParseError.malformed("int width \(width)") } }
                var vals: [Value] = []; vals.reserveCapacity(n)
                for _ in 0..<n {
                    let raw = u[p..<(p + width)]; p += width
                    if e.type == 0x40 {
                        vals.append(.string(String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)))
                    } else {
                        var uv: UInt64 = 0
                        for b in raw { uv = (uv << 8) | UInt64(b) }
                        if e.type == 0x00, width > 0, width < 8, let first = raw.first, first & 0x80 != 0 { uv |= ~((UInt64(1) << (8 * width)) - 1) }
                        vals.append(.int(Int(Int64(bitPattern: uv))))
                    }
                }
                values[e.id] = vals; layout.append((e.id, n))
            }
        }
        guard p - dStart == dLen else { throw ParseError.malformed("consumed \(p - dStart) of \(dLen)") }
    }
}
