import CoreMIDI
import Foundation
import IOKit

/// CoreMIDI connection to the UR44's hidden control port ("Steinberg UR44 2" / Port1).
/// Something UR44Device can talk through: the real CoreMIDI port, or a fake in tests.
public protocol MessageLink: AnyObject {
    func send(_ bytes: [UInt8])
    func close()
}

public final class Transport: MessageLink {
    public enum TransportError: Error, CustomStringConvertible {
        case deviceNotFound, controlPortNotFound(Int32), midi(String, OSStatus)
        public var description: String {
            switch self {
            case .deviceNotFound: return "No Steinberg UR44 found on USB."
            case .controlPortNotFound(let uid): return "UR44 control port (MIDI unique ID \(uid)) not found. Is the Yamaha Steinberg USB driver installed?"
            case .midi(let what, let s): return "CoreMIDI \(what) failed (\(s))."
            }
        }
    }

    public static let vendorID = 0x0499, productID = 0x150E

    private var client = MIDIClientRef(), inPort = MIDIPortRef(), outPort = MIDIPortRef()
    private var source = MIDIEndpointRef(), destination = MIDIEndpointRef()
    private var assembler = SysExAssembler()
    private var gone = false
    /// Posted on the main queue when an open UR44's control ports disappear from CoreMIDI;
    /// `userInfo["location"]` is its USB location (UInt32).
    public static let portsGone = Notification.Name("UR44TransportPortsGone")
    private let onMessage: ([UInt8]) -> Void

    /// USB location IDs of all connected UR44s.
    public static func usbLocations() -> [UInt32] {
        USBScan.devices().filter { $0.productID == productID }.map(\.location)
    }

    /// `onMessage` is called on a CoreMIDI thread with each complete SysEx message.
    /// Opens the UR44 at `location`, or the first one found.
    public init(location: UInt32? = nil, onMessage: @escaping ([UInt8]) -> Void) throws {
        self.onMessage = onMessage
        guard let location = location ?? Transport.usbLocations().first else { throw TransportError.deviceNotFound }
        // The Yamaha MIDI driver derives unique IDs from the USB location: device +0x400, then
        // entity +0x10, source +0x11, destination +0x12.
        let deviceUID = Int32(bitPattern: location &+ 0x400)
        func find(_ uid: Int32) -> MIDIObjectRef? {
            var obj = MIDIObjectRef(); var type = MIDIObjectType.other
            return MIDIObjectFindByUniqueID(uid, &obj, &type) == noErr && obj != 0 ? obj : nil
        }
        // The MIDI server can drop the control ports while USB stays up (driver reload, MIDI server restart):
        // say so, so the app ends the session and reconnects as after an unplug.
        var s = MIDIClientCreateWithBlock("EasyMacDSP" as CFString, &client) { [weak self] note in
            let id = note.pointee.messageID
            guard id == .msgSetupChanged || id == .msgObjectRemoved, let self, !self.gone, self.source != 0,
                  find(deviceUID + 0x11) != self.source || find(deviceUID + 0x12) != self.destination else { return }
            self.gone = true
            DispatchQueue.main.async { NotificationCenter.default.post(name: Transport.portsGone, object: nil, userInfo: ["location": location]) }
        }
        guard s == noErr else { throw TransportError.midi("client", s) }
        guard let src = find(deviceUID + 0x11), let dst = find(deviceUID + 0x12) else { MIDIClientDispose(client); client = 0; throw TransportError.controlPortNotFound(deviceUID) }
        source = src; destination = dst

        s = MIDIOutputPortCreate(client, "out" as CFString, &outPort)
        guard s == noErr else { throw TransportError.midi("output port", s) }
        s = MIDIInputPortCreateWithBlock(client, "in" as CFString, &inPort) { [weak self] list, _ in
            guard let self else { return }
            for packet in list.unsafeSequence() {
                let bytes = Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(packet).advanced(by: MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!), count: Int(packet.pointee.length)))
                for m in self.assembler.feed(bytes) { self.onMessage(m) }
            }
        }
        guard s == noErr else { throw TransportError.midi("input port", s) }
        s = MIDIPortConnectSource(inPort, source, nil)
        guard s == noErr else { throw TransportError.midi("connect", s) }
    }

    public func send(_ bytes: [UInt8]) {
        precondition(bytes.count <= 256, "host messages are short")
        var list = MIDIPacketList()
        let p = MIDIPacketListInit(&list)
        _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, p, 0, bytes.count, bytes)
        MIDISend(outPort, destination, &list)
    }

    public func close() {
        if inPort != 0 { MIDIPortDisconnectSource(inPort, source) }
        if client != 0 { MIDIClientDispose(client); client = 0 }
    }

    deinit { close() }
}
