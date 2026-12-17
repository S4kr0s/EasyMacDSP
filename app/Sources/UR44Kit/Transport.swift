import CoreMIDI
import Foundation
import IOKit
import Synchronization

public extension UnsafePointer where Pointee == MIDIPacketList {
    /// Iterates each packet's raw bytes without heap allocation or force-unwrapped field offsets.
    func forEachPacketBytes(_ body: (UnsafeBufferPointer<UInt8>) -> Void) {
        guard let offset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data) else { return }
        for packet in unsafeSequence() {
            let count = Int(packet.pointee.length); guard count > 0 else { continue }
            body(UnsafeBufferPointer(start: UnsafeRawPointer(packet).advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: count))
        }
    }
}

public protocol MessageLink: AnyObject { func send(_ bytes: [UInt8]); func close() }

/// CoreMIDI connection to the UR44's hidden control port ("Steinberg UR44 2" / Port1).
public final class Transport: MessageLink {
    public enum TransportError: Error, CustomStringConvertible {
        case deviceNotFound, controlPortNotFound(Int32), midi(String, OSStatus)
        public var description: String {
            switch self {
            case .deviceNotFound: "No Steinberg UR44 found on USB."
            case .controlPortNotFound(let uid): "UR44 control port (MIDI unique ID \(uid)) not found. Is the Yamaha Steinberg USB driver installed?"
            case .midi(let what, let s): "CoreMIDI \(what) failed (\(s))."
            }
        }
    }

    public static let vendorID = 0x0499, productID = 0x150E
    public static let portsGone = Notification.Name("UR44TransportPortsGone")

    private var client = MIDIClientRef(), inPort = MIDIPortRef(), outPort = MIDIPortRef(), source = MIDIEndpointRef(), destination = MIDIEndpointRef()
    private var assembler = SysExAssembler()
    private let gone = Atomic<Bool>(false)
    private let onMessage: ([UInt8]) -> Void

    public static func usbLocations() -> [UInt32] { USBScan.devices().filter { $0.productID == productID }.map(\.location) }

    public init(location: UInt32? = nil, onMessage: @escaping ([UInt8]) -> Void) throws {
        self.onMessage = onMessage
        guard let location = location ?? Transport.usbLocations().first else { throw TransportError.deviceNotFound }
        let deviceUID = Int32(bitPattern: location &+ 0x400)
        func find(_ uid: Int32) -> MIDIObjectRef? {
            var obj = MIDIObjectRef(), type = MIDIObjectType.other
            return MIDIObjectFindByUniqueID(uid, &obj, &type) == noErr && obj != 0 ? obj : nil
        }
        var s = MIDIClientCreateWithBlock("EasyMacDSP" as CFString, &client) { [weak self] note in
            let id = note.pointee.messageID
            guard id == .msgSetupChanged || id == .msgObjectRemoved, let self, self.source != 0,
                  find(deviceUID + 0x11) != self.source || find(deviceUID + 0x12) != self.destination,
                  !self.gone.exchange(true, ordering: .acquiringAndReleasing) else { return }
            DispatchQueue.main.async { NotificationCenter.default.post(name: Transport.portsGone, object: nil, userInfo: ["location": location]) }
        }
        guard s == noErr else { throw TransportError.midi("client", s) }
        guard let src = find(deviceUID + 0x11), let dst = find(deviceUID + 0x12) else { MIDIClientDispose(client); client = 0; throw TransportError.controlPortNotFound(deviceUID) }
        source = src; destination = dst
        s = MIDIOutputPortCreate(client, "out" as CFString, &outPort); guard s == noErr else { throw TransportError.midi("output port", s) }
        s = MIDIInputPortCreateWithBlock(client, "in" as CFString, &inPort) { [weak self] list, _ in
            guard let self else { return }
            list.forEachPacketBytes { self.assembler.feed($0, onMessage: self.onMessage) }
        }
        guard s == noErr else { throw TransportError.midi("input port", s) }
        s = MIDIPortConnectSource(inPort, source, nil); guard s == noErr else { throw TransportError.midi("connect", s) }
    }

    public func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, outPort != 0, destination != 0, bytes.count <= SysExAssembler.maxMessageSize else { return }
        if bytes.count <= 256 {
            var list = MIDIPacketList(); let p = MIDIPacketListInit(&list)
            _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, p, 0, bytes.count, bytes)
            MIDISend(outPort, destination, &list)
        } else {
            let cap = bytes.count + 64, raw = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: MemoryLayout<MIDIPacketList>.alignment)
            defer { raw.deallocate() }
            let list = raw.assumingMemoryBound(to: MIDIPacketList.self)
            _ = MIDIPacketListAdd(list, cap, MIDIPacketListInit(list), 0, bytes.count, bytes)
            MIDISend(outPort, destination, list)
        }
    }

    public func close() {
        if inPort != 0 && source != 0 { MIDIPortDisconnectSource(inPort, source) }
        if client != 0 { MIDIClientDispose(client); client = 0 }
        inPort = 0; outPort = 0; source = 0; destination = 0
    }
    deinit { close() }
}
