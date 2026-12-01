import Foundation
import Testing
@testable import UR44Kit

/// Stands in for the CoreMIDI port: records what UR44Device sends and lets a test play the UR44.
final class FakeLink: MessageLink {
    var sent: [[UInt8]] = []
    var closed = false
    var deliver: ([UInt8]) -> Void = { _ in }
    func send(_ bytes: [UInt8]) { sent.append(bytes) }
    func close() { closed = true }
}

final class FakeFactory {
    var links: [FakeLink] = []
    var failuresLeft = 0
    var failure: Transport.TransportError = .controlPortNotFound(0)
    var opened: [UInt32?] = []
    var factory: UR44Device.LinkFactory {
        { [self] location, onMessage in
            opened.append(location)
            if failuresLeft > 0 { failuresLeft -= 1; throw failure }
            let l = FakeLink(); l.deliver = onMessage; links.append(l); return l
        }
    }
}

let probeReply = SysEx.message(type: 0x10, [0x03, 0x09, 0x01, 0x00])
let demoDump: [UInt8] = {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Scripts/demo_state.hex")
    let hex = (try? String(contentsOf: url, encoding: .utf8))?.filter(\.isHexDigit) ?? ""
    var out: [UInt8] = []; var i = hex.startIndex
    while let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex), i < hex.endIndex { out.append(UInt8(hex[i..<j], radix: 16)!); i = j }
    return out
}()
/// A dump with the right framing but a damaged body.
let badDump: [UInt8] = { var d = demoDump; for i in 20..<60 { d[i] = 0x7F }; return d }()
/// A dump that frames and parses but holds no parameter values: `format` is the F_All body (empty, or one
/// descriptor in a group of zero instances), D_All is empty, plus one trailing byte.
func dumpWithoutValues(format: [UInt8]) -> [UInt8] {
    let n = format.count
    var plain = Array("F_All".utf8) + [UInt8](repeating: 0, count: 23) + [0, 0, UInt8(n >> 8), UInt8(n & 0xFF)] + format
        + Array("D_All".utf8) + [UInt8](repeating: 0, count: 27) + [0]
    var packed: [UInt8] = []
    // 7-bit packing as the UR44 sends it: 7 data bytes without their top bits, then those bits (bit 6 = first).
    while plain.count >= 7 {
        let group = Array(plain.prefix(7)); plain.removeFirst(7)
        packed += group.map { $0 & 0x7F } + [group.enumerated().reduce(0) { $0 | (($1.element >> 7) << UInt8(6 - $1.offset)) }]
    }
    precondition(plain.allSatisfy { $0 < 0x80 })      // a short last group has no top-bit byte
    packed += plain
    precondition(packed.allSatisfy { $0 < 0x80 })
    let body = Array(demoDump[6..<14]) + packed
    return [0xF0, 0x43, 0x00, 0x3E, UInt8(body.count >> 7), UInt8(body.count & 0x7F)] + body + [0x00, 0xF7]
}
let emptyDump = dumpWithoutValues(format: [])
let zeroInstanceDump = dumpWithoutValues(format: [0x80, 0, 0, 0, 0x00, 0x01, 0x01, 0x01])
/// One instance of a parameter that is zero bytes wide: it parses to a value, but the dump carries no data.
let zeroWidthDump = dumpWithoutValues(format: [0x80, 0, 0, 1, 0x00, 0x01, 0x01, 0x00])

func settle(_ ms: Int = 60) async { try? await Task.sleep(for: .milliseconds(ms)) }
/// Waits until `done` holds (polling, up to `seconds`), so the tests don't depend on how busy the machine is.
@MainActor func waitUntil(_ seconds: Double = 10, _ done: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !done() && Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
}
func isFailed(_ s: UR44Device.Status?) -> Bool { if case .failed = s { return true }; return false }
func isParamWrite(_ m: [UInt8]) -> Bool { m.count > 6 && m[2] == 0x10 && m[5] == 0x01 && m[6] == 0x01 }

@MainActor @Suite(.serialized) struct DeviceTests {
    @Test func demoDumpParses() throws { #expect(try !StateDump(sysex: demoDump).values.isEmpty) }
    @Test func emptyDumpParsesWithNoValues() throws {
        #expect(try StateDump(sysex: emptyDump).values.isEmpty)
        #expect(try StateDump(sysex: zeroInstanceDump).values == [1: []])
        #expect(try StateDump(sysex: zeroWidthDump).values == [1: [.int(0)]] && StateDump(sysex: zeroWidthDump).dataSize == 0)
    }

    @Test func noWritesBeforeFirstGoodDump() async {
        let f = FakeFactory()
        let dev = UR44Device(meterMix: 1, retryDelay: 0.05, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        let link = f.links[0]
        dev.set(.patchLoopbackMode, value: 1)
        link.deliver(probeReply); await waitUntil { link.sent.contains(SysEx.requestState) }
        dev.set(.patchLoopbackMode, value: 1)
        #expect(!link.sent.contains(where: isParamWrite), "nothing is written during the handshake")
        #expect(link.sent.contains(SysEx.requestState))
        link.deliver(demoDump); await waitUntil { statuses.last == .ready }
        #expect(statuses.last == .ready)
        // The meter-mix writes go out only after the dump parsed.
        #expect(link.sent.last == SysEx.setParam(id: Param.patchMasterMeter.rawValue, index: 0, value: 1))
        dev.set(.patchLoopbackMode, value: 1)
        #expect(link.sent.last == SysEx.setParam(id: Param.patchLoopbackMode.rawValue, index: 0, value: 1))
    }

    /// A meter-mix choice made while connecting is not lost: the first writes follow it.
    @Test func meterMixChosenWhileConnectingIsSentWhenReady() async {
        let f = FakeFactory()
        let dev = UR44Device(meterMix: 0, retryDelay: 0.05, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        let link = f.links[0]
        dev.setMeterMix(1)
        #expect(!link.sent.contains(where: isParamWrite))
        link.deliver(probeReply); link.deliver(demoDump); await waitUntil { statuses.last == .ready }
        #expect(link.sent.last == SysEx.setParam(id: Param.patchMasterMeter.rawValue, index: 0, value: 1))
        dev.disconnect()
    }

    /// A meter-mix choice made while an unreadable dump blocks writes is sent once a resync parses.
    @Test func meterMixChosenWhileBlockedIsSentAfterRecovery() async {
        let f = FakeFactory()
        let dev = UR44Device(meterMix: 0, retryDelay: 0.05, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        let link = f.links[0]
        link.deliver(probeReply); link.deliver(demoDump); await waitUntil { statuses.last == .ready }
        link.deliver(badDump); await waitUntil { isFailed(statuses.last) }
        dev.setMeterMix(1)
        #expect(link.sent.last == SysEx.setParam(id: Param.patchMasterMeter.rawValue, index: 0, value: 0))
        link.deliver(demoDump); await waitUntil { statuses.last == .ready }
        #expect(link.sent.last == SysEx.setParam(id: Param.patchMasterMeter.rawValue, index: 0, value: 1))
        dev.disconnect()
    }

    @Test func unreadableDumpBlocksWritesUntilAResyncParses() async {
        let f = FakeFactory()
        let dev = UR44Device(retryDelay: 0.05, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        let link = f.links[0]
        link.deliver(probeReply); link.deliver(demoDump); await waitUntil { dev.writable }
        #expect(dev.writable)
        link.deliver(badDump); await waitUntil { !dev.writable }
        #expect(!dev.writable)
        if case .failed(.unreadableState) = statuses.last {} else { Issue.record("expected unreadableState, got \(String(describing: statuses.last))") }
        let before = link.sent.count
        dev.set(.patchLoopbackMode, value: 1)
        #expect(link.sent.count == before)
        dev.requestState()
        #expect(link.sent.last == SysEx.requestState)
        link.deliver(demoDump); await waitUntil { dev.writable && statuses.last == .ready }
        #expect(dev.writable && statuses.last == .ready)
    }

    @Test func firstDumpUnreadableNeverWrites() async {
        let f = FakeFactory()
        let dev = UR44Device(retryDelay: 0.05, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        let link = f.links[0]
        link.deliver(probeReply); link.deliver(badDump); await waitUntil { isFailed(statuses.last) }
        #expect(isFailed(statuses.last))
        dev.set(.patchLoopbackMode, value: 1); dev.setMeterMix(1)
        dev.sendRaw(SysEx.setParam(id: Param.patchLoopbackMode.rawValue, index: 0, value: 1))
        #expect(isParamWrite(SysEx.setParam(id: Param.patchLoopbackMode.rawValue, index: 0, value: 1)))
        #expect(!link.sent.contains(where: isParamWrite))
    }

    /// A dump that frames correctly but carries no parameters never makes the device writable.
    @Test(arguments: [emptyDump, zeroInstanceDump, zeroWidthDump]) func emptyDumpNeverWrites(_ dump: [UInt8]) async {
        let f = FakeFactory()
        let dev = UR44Device(retryDelay: 0.05, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        let link = f.links[0]
        link.deliver(probeReply); link.deliver(dump); await waitUntil { isFailed(statuses.last) }
        #expect(isFailed(statuses.last) && !dev.writable)
        dev.set(.patchLoopbackMode, value: 1); dev.setMeterMix(1)
        #expect(!link.sent.contains(where: isParamWrite))
    }

    @Test func driverMissingAfterGracePeriod() async {
        let f = FakeFactory(); f.failuresLeft = 100
        let dev = UR44Device(retryDelay: 0.01, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        await waitUntil { isFailed(statuses.last) }
        #expect(f.opened.count == 13)                  // first try plus 12 retries
        #expect(statuses.last == .failed(.driverMissing))
    }

    @Test func controlPortAppearsDuringGracePeriod() async {
        let f = FakeFactory(); f.failuresLeft = 3
        let dev = UR44Device(retryDelay: 0.01, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        await waitUntil { f.links.count == 1 }
        #expect(f.links.count == 1)
        f.links.first?.deliver(probeReply); f.links.first?.deliver(demoDump); await waitUntil { statuses.last == .ready }
        #expect(statuses.last == .ready)
        #expect(!statuses.contains { if case .failed = $0 { return true }; return false })
    }

    @Test func staleRetriesAndMessagesFromAnOldSessionAreIgnored() async {
        let f = FakeFactory(); f.failuresLeft = 2
        let dev = UR44Device(retryDelay: 0.05, link: f.factory)
        var states = 0
        dev.onState = { _ in states += 1 }
        dev.connect()                // session 1 is retrying
        dev.linkLost()               // unplugged
        await settle(300)
        #expect(f.links.isEmpty, "a retry from the ended session must not reopen the port")
        #expect(f.opened.count == 1)
        f.failuresLeft = 0
        dev.connect()
        let link = f.links[0]
        link.deliver(probeReply); link.deliver(demoDump); await waitUntil { states == 1 }
        #expect(states == 1)
        let oldDeliver = link.deliver
        dev.linkLost()
        #expect(link.closed)
        oldDeliver(demoDump); await settle()
        #expect(states == 1, "messages from the closed session are dropped")
        let sentBefore = link.sent.count
        dev.set(.patchLoopbackMode, value: 1)
        #expect(link.sent.count == sentBefore)
    }

    @Test func missingStateDumpIsAskedAgainThenFails() async {
        let f = FakeFactory()
        let dev = UR44Device(retryDelay: 0.02, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        let link = f.links[0]
        link.deliver(probeReply)
        await waitUntil { isFailed(statuses.last) }
        #expect(statuses.last == .failed(.noAnswer), "no dump after the handshake must not leave it connecting")
        #expect(link.sent.filter { $0 == SysEx.requestState }.count > 1, "the state is requested again first")
        #expect(!link.sent.contains(where: isParamWrite))
    }

    @Test func noAnswerFailsAfterProbes() async {
        let f = FakeFactory()
        let dev = UR44Device(retryDelay: 0.02, link: f.factory)
        var statuses: [UR44Device.Status] = []
        dev.onStatus = { statuses.append($0) }
        dev.connect()
        await waitUntil { isFailed(statuses.last) }
        #expect(statuses.last == .failed(.noAnswer))
    }

    @Test func opensTheGivenLocation() {
        let f = FakeFactory()
        UR44Device(location: 0x1234_0000, link: f.factory).connect()
        #expect(f.opened == [0x1234_0000])
    }
}

@Suite struct HardwareTests {
    @Test func ur44IsPreferred() {
        let list = [SteinbergUSBDevice(location: 1, productID: 0x1234, name: "Steinberg UR22C"),
                    SteinbergUSBDevice(location: 2, productID: 0x150E, name: "Steinberg UR44")]
        #expect(USBScan.classify(list) == .ur44(location: 2))
    }
    @Test func otherURModelsAreUnsupported() {
        for name in ["Steinberg UR44C", "UR22C", "Steinberg UR-RT4", "UR816C", "steinberg ur12"] {
            #expect(USBScan.classify([.init(location: 1, productID: 0x1700, name: name)]) == .unsupported(name: name))
        }
    }
    @Test func otherYamahaDevicesAreIgnored() {
        let list = [SteinbergUSBDevice(location: 1, productID: 0x1600, name: "Yamaha USB-MIDI"),
                    SteinbergUSBDevice(location: 2, productID: 0x1601, name: "Steinberg CI2")]
        #expect(USBScan.classify(list) == .none)
        #expect(USBScan.classify([]) == .none)
    }
}
