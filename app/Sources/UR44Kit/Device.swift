import CoreMIDI
import Foundation
import IOKit
import IOKit.usb
import Synchronization

public struct SteinbergUSBDevice: Equatable, Sendable { public let location: UInt32, productID: Int, name: String; public init(location: UInt32, productID: Int, name: String) { self.location = location; self.productID = productID; self.name = name } }
public enum Hardware: Equatable, Sendable { case none, ur44(location: UInt32), unsupported(name: String) }
public enum USBChange: Equatable, Sendable { case changed, ur44Removed(location: UInt32?) }

private func ioProp(_ s: io_registry_entry_t, _ k: String) -> Any? { IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
private func drainIO(_ it: io_iterator_t, _ body: (io_object_t) -> Void = { _ in }) { while case let s = IOIteratorNext(it), s != 0 { body(s); IOObjectRelease(s) } }

public enum USBScan {
    public static let vendorID = 0x0499, ur44ProductID = 0x150E
    public static func devices() -> [SteinbergUSBDevice] {
        var result: [SteinbergUSBDevice] = []
        for cls in ["IOUSBHostDevice", "IOUSBDevice"] where result.isEmpty {
            guard let match = IOServiceMatching(cls) as NSMutableDictionary? else { continue }
            match["idVendor"] = vendorID; var it = io_iterator_t(); guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { continue }; defer { IOObjectRelease(it) }
            drainIO(it) { dev in
                guard let loc = (ioProp(dev, "locationID") as? NSNumber)?.uint32Value, let pid = (ioProp(dev, "idProduct") as? NSNumber)?.intValue, !result.contains(where: { $0.location == loc }) else { return }
                result.append(.init(location: loc, productID: pid, name: (ioProp(dev, "USB Product Name") as? String) ?? (ioProp(dev, "kUSBProductString") as? String) ?? ""))
            }
        }
        return result
    }
    public static func classify(_ devices: [SteinbergUSBDevice]) -> Hardware {
        if let u = devices.first(where: { $0.productID == ur44ProductID }) { return .ur44(location: u.location) }
        if let o = devices.first(where: { isURModel($0.name) }) { return .unsupported(name: o.name) }
        return .none
    }
    static func isURModel(_ name: String) -> Bool { name.uppercased().replacingOccurrences(of: "STEINBERG", with: "").trimmingCharacters(in: .whitespaces).hasPrefix("UR") }
    public static func current() -> Hardware { classify(devices()) }
}

public final class USBWatcher {
    private var port: IONotificationPortRef?, iterators: [io_iterator_t] = []
    private let onChange: (USBChange) -> Void
    public init(onChange: @escaping (USBChange) -> Void) {
        self.onChange = onChange; guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port; IONotificationPortSetDispatchQueue(port, .main); let ctx = Unmanaged.passUnretained(self).toOpaque()
        let changed: IOServiceMatchingCallback = { ctx, it in drainIO(it); if let ctx { Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue().onChange(.changed) } }
        let removed: IOServiceMatchingCallback = { ctx, it in var locs: [UInt32?] = []; drainIO(it) { locs.append((ioProp($0, "locationID") as? NSNumber)?.uint32Value) }; if let ctx { let w = Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue(); locs.forEach { w.onChange(.ur44Removed(location: $0)) } } }
        for (type, pid, cb) in [(kIOFirstMatchNotification, nil as Int?, changed), (kIOTerminatedNotification, nil, changed), (kIOTerminatedNotification, USBScan.ur44ProductID, removed)] {
            guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { continue }
            match["idVendor"] = USBScan.vendorID; if let pid { match["idProduct"] = pid }; var it = io_iterator_t()
            if IOServiceAddMatchingNotification(port, type, match, cb, ctx, &it) == KERN_SUCCESS { drainIO(it); iterators.append(it) }
        }
    }
    deinit { iterators.forEach { IOObjectRelease($0) }; if let port { IONotificationPortDestroy(port) } }
}

public extension UnsafePointer where Pointee == MIDIPacketList {
    func forEachPacketBytes(_ body: (UnsafeBufferPointer<UInt8>) -> Void) {
        guard let offset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data) else { return }
        for p in unsafeSequence() where p.pointee.length > 0 { body(UnsafeBufferPointer(start: UnsafeRawPointer(p).advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: Int(p.pointee.length))) }
    }
}

public protocol MessageLink: AnyObject { func send(_ bytes: [UInt8]); func close() }

public final class Transport: MessageLink {
    public enum TransportError: Error, CustomStringConvertible {
        case deviceNotFound, controlPortNotFound(Int32), midi(String, OSStatus)
        public var description: String { switch self { case .deviceNotFound: "No Steinberg UR44 found on USB."; case .controlPortNotFound(let uid): "UR44 control port (MIDI unique ID \(uid)) not found. Is the Yamaha Steinberg USB driver installed?"; case .midi(let w, let s): "CoreMIDI \(w) failed (\(s))." } }
    }
    public static let vendorID = 0x0499, productID = 0x150E, portsGone = Notification.Name("UR44TransportPortsGone")
    private var client = MIDIClientRef(), inPort = MIDIPortRef(), outPort = MIDIPortRef(), source = MIDIEndpointRef(), destination = MIDIEndpointRef(), assembler = SysExAssembler()
    private let gone = Atomic<Bool>(false), onMessage: ([UInt8]) -> Void
    public static func usbLocations() -> [UInt32] { USBScan.devices().filter { $0.productID == productID }.map(\.location) }

    public init(location: UInt32? = nil, onMessage: @escaping ([UInt8]) -> Void) throws {
        self.onMessage = onMessage; guard let location = location ?? Transport.usbLocations().first else { throw TransportError.deviceNotFound }
        let deviceUID = Int32(bitPattern: location &+ 0x400)
        func find(_ uid: Int32) -> MIDIObjectRef? { var o = MIDIObjectRef(), t = MIDIObjectType.other; return MIDIObjectFindByUniqueID(uid, &o, &t) == noErr && o != 0 ? o : nil }
        func check(_ s: OSStatus, _ w: String) throws { guard s == noErr else { throw TransportError.midi(w, s) } }
        try check(MIDIClientCreateWithBlock("EasyMacDSP" as CFString, &client) { [weak self] note in
            guard note.pointee.messageID == .msgSetupChanged || note.pointee.messageID == .msgObjectRemoved, let self, self.source != 0, find(deviceUID + 0x11) != self.source || find(deviceUID + 0x12) != self.destination, !self.gone.exchange(true, ordering: .acquiringAndReleasing) else { return }
            DispatchQueue.main.async { NotificationCenter.default.post(name: Transport.portsGone, object: nil, userInfo: ["location": location]) }
        }, "client")
        guard let src = find(deviceUID + 0x11), let dst = find(deviceUID + 0x12) else { MIDIClientDispose(client); client = 0; throw TransportError.controlPortNotFound(deviceUID) }
        source = src; destination = dst
        try check(MIDIOutputPortCreate(client, "out" as CFString, &outPort), "output port")
        try check(MIDIInputPortCreateWithBlock(client, "in" as CFString, &inPort) { [weak self] list, _ in guard let self else { return }; list.forEachPacketBytes { self.assembler.feed($0, onMessage: self.onMessage) } }, "input port")
        try check(MIDIPortConnectSource(inPort, source, nil), "connect")
    }
    public func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, outPort != 0, destination != 0, bytes.count <= SysExAssembler.maxMessageSize else { return }
        let cap = max(MemoryLayout<MIDIPacketList>.size, bytes.count + 64)
        withUnsafeTemporaryAllocation(byteCount: cap, alignment: MemoryLayout<MIDIPacketList>.alignment) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: MIDIPacketList.self) else { return }
            _ = MIDIPacketListAdd(base, cap, MIDIPacketListInit(base), 0, bytes.count, bytes); MIDISend(outPort, destination, base)
        }
    }
    public func close() { if inPort != 0 && source != 0 { MIDIPortDisconnectSource(inPort, source) }; if client != 0 { MIDIClientDispose(client); client = 0 }; inPort = 0; outPort = 0; source = 0; destination = 0 }
    deinit { close() }
}

enum StateDumpError: Error, CustomStringConvertible { case empty; var description: String { "state dump holds no parameters" } }

public final class UR44Device {
    public enum Failure: Equatable, Sendable { case deviceNotFound, driverMissing, noAnswer, unreadableState(String), midi(String, Int32) }
    public enum Status: Equatable, Sendable { case connecting, ready, failed(Failure) }
    public static let testedFirmware: Set<String> = ["V2.12"]
    public var onStatus: ((Status) -> Void)?, onState: ((StateDump) -> Void)?, onMeters: (([Int]) -> Void)?, onVersion: ((String, String) -> Void)?, onTraffic: ((_ outgoing: Bool, _ bytes: [UInt8]) -> Void)?
    public typealias LinkFactory = (_ location: UInt32?, _ onMessage: @escaping ([UInt8]) -> Void) throws -> MessageLink

    private let makeLink: LinkFactory, retryDelay: TimeInterval, location: UInt32?
    private var link: MessageLink?, probeTimer: DispatchSourceTimer?, connectAttempts = 0, session = 0, meterMix: Int, handshakeDone = false, gotState = false
    public private(set) var writable = false, metersEnabled = true

    public init(meterMix: Int = 0, location: UInt32? = nil, retryDelay: TimeInterval = 0.5, link: @escaping LinkFactory = { try Transport(location: $0, onMessage: $1) }) { self.meterMix = meterMix; self.location = location; self.retryDelay = retryDelay; makeLink = link }
    public func connect() { reset(); onStatus?(.connecting); openLink(session) }
    public func disconnect() { if link != nil && handshakeDone && metersEnabled { send(SysEx.metersOff) }; reset() }
    public func linkLost() { reset() }

    private func openLink(_ s: Int) {
        guard s == session else { return }
        do { link = try makeLink(location) { [weak self] m in DispatchQueue.main.async { guard let self, self.session == s else { return }; self.receive(m) } } }
        catch Transport.TransportError.controlPortNotFound where connectAttempts < 12 { connectAttempts += 1; DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.openLink(s) }; return }
        catch let e as Transport.TransportError { onStatus?(.failed(e.asFailure)); return }
        catch { onStatus?(.failed(.midi("\(error)", 0))); return }
        send(SysEx.hello); poll(after: retryDelay, every: retryDelay / 2, max: 20, session: s, done: { self.handshakeDone }, message: SysEx.editorProbe)
    }
    private func poll(after: TimeInterval, every: TimeInterval, max limit: Int, session s: Int, done: @escaping () -> Bool, message: [UInt8]) {
        stopTimer(); var tries = 0; let t = DispatchSource.makeTimerSource(queue: .main); t.schedule(deadline: .now() + after, repeating: every)
        t.setEventHandler { [weak self] in guard let self, self.session == s else { return }; if done() { self.stopTimer(); return }; tries += 1; if tries > limit { self.stopTimer(); self.onStatus?(.failed(.noAnswer)); return }; self.send(message) }
        t.resume(); probeTimer = t
    }
    private func stopTimer() { probeTimer?.cancel(); probeTimer = nil }
    private func reset() { session += 1; stopTimer(); link?.close(); link = nil; connectAttempts = 0; handshakeDone = false; gotState = false; writable = false }

    public func setMetersEnabled(_ enabled: Bool) { guard enabled != metersEnabled else { return }; metersEnabled = enabled; if handshakeDone { send(enabled ? SysEx.metersOn : SysEx.metersOff) } }
    public func set(_ param: Param, index: Int = 0, value: Int) { guard writable else { return }; send(SysEx.setParam(id: param.rawValue, index: index, value: value)) }
    public func sendRaw(_ bytes: [UInt8]) { if writable { send(bytes) } }; public func requestState() { if handshakeDone { send(SysEx.requestState) } }
    public func setMeterMix(_ mix: Int) { meterMix = mix; set(.patchDawMeter, value: mix); set(.patchMasterMeter, value: mix) }
    private func send(_ bytes: [UInt8]) { guard let link else { return }; onTraffic?(true, bytes); link.send(bytes) }

    private func receive(_ m: [UInt8]) {
        let msg = SysEx.parse(m); if case .meters = msg {} else { onTraffic?(false, m) }
        switch msg {
        case .editorProbeReply:
            guard !handshakeDone else { return }; handshakeDone = true; stopTimer()
            [SysEx.editorProbeAck, SysEx.identify(), SysEx.requestState, SysEx.requestVersion].forEach(send)
            if metersEnabled { send(SysEx.metersOn) }
            poll(after: retryDelay * 2, every: retryDelay * 2, max: 4, session: session, done: { self.gotState }, message: SysEx.requestState)
        case .stateDump(let raw):
            guard handshakeDone else { return }; stopTimer()
            do {
                let dump = try StateDump(sysex: raw); guard dump.dataSize > 0, dump.values.values.contains(where: { !$0.isEmpty }) else { throw StateDumpError.empty }
                let wasWritable = writable; writable = true; onState?(dump); gotState = true; if !wasWritable { setMeterMix(meterMix); onStatus?(.ready) }
            } catch { writable = false; onStatus?(.failed(.unreadableState("\(error)"))) }
        case .meters(let v): if metersEnabled { onMeters?(v) }; case .version(let b, let mn): onVersion?(b, mn); case .paramChange, .other: break
        }
    }
}
private extension Transport.TransportError { var asFailure: UR44Device.Failure { switch self { case .deviceNotFound: .deviceNotFound; case .controlPortNotFound: .driverMissing; case .midi(let w, let s): .midi(w, s) } } }
