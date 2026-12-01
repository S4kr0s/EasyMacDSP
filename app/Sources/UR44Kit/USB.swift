import Foundation
import IOKit
import IOKit.usb

/// A USB device from Yamaha/Steinberg (vendor 0x0499).
public struct SteinbergUSBDevice: Equatable, Sendable {
    public let location: UInt32
    public let productID: Int
    public let name: String
    public init(location: UInt32, productID: Int, name: String) { self.location = location; self.productID = productID; self.name = name }
}

/// What is plugged in, as far as EasyMacDSP is concerned.
public enum Hardware: Equatable, Sendable {
    case none
    /// The original Steinberg UR44 (USB product 0x150E), the only supported model.
    case ur44(location: UInt32)
    /// Another Steinberg UR interface (UR22C, UR44C, UR-RT …). It is never opened or sent anything.
    case unsupported(name: String)
}

public enum USBScan {
    public static let vendorID = 0x0499
    public static let ur44ProductID = 0x150E

    /// All connected devices with the Yamaha/Steinberg vendor ID.
    public static func devices() -> [SteinbergUSBDevice] {
        var result: [SteinbergUSBDevice] = []
        for cls in ["IOUSBHostDevice", "IOUSBDevice"] {
            guard let match = IOServiceMatching(cls) as NSMutableDictionary? else { continue }
            match["idVendor"] = vendorID
            var it = io_iterator_t()
            guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(it) }
            while case let dev = IOIteratorNext(it), dev != 0 {
                defer { IOObjectRelease(dev) }
                func prop(_ key: String) -> Any? { IORegistryEntryCreateCFProperty(dev, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
                guard let loc = (prop("locationID") as? NSNumber)?.uint32Value,
                      let pid = (prop("idProduct") as? NSNumber)?.intValue,
                      !result.contains(where: { $0.location == loc }) else { continue }
                let name = (prop("USB Product Name") as? String) ?? (prop("kUSBProductString") as? String) ?? ""
                result.append(SteinbergUSBDevice(location: loc, productID: pid, name: name))
            }
            if !result.isEmpty { break }
        }
        return result
    }

    /// Picks the UR44 if there is one; otherwise names a Steinberg UR model that is not supported.
    /// Other Yamaha USB devices (keyboards, mixers) are ignored.
    public static func classify(_ devices: [SteinbergUSBDevice]) -> Hardware {
        if let ur44 = devices.first(where: { $0.productID == ur44ProductID }) { return .ur44(location: ur44.location) }
        if let other = devices.first(where: { isURModel($0.name) }) { return .unsupported(name: other.name) }
        return .none
    }

    static func isURModel(_ name: String) -> Bool {
        let n = name.uppercased().replacingOccurrences(of: "STEINBERG", with: "").trimmingCharacters(in: .whitespaces)
        return n.hasPrefix("UR")
    }

    public static func current() -> Hardware { classify(devices()) }
}

/// Calls `onChange` on the main queue whenever a Yamaha/Steinberg USB device appears or goes away.
/// What USBWatcher saw: some Steinberg/Yamaha device came or went, or a UR44 went away from a port
/// (nil when its port could not be read).
public enum USBChange: Equatable, Sendable {
    case changed
    case ur44Removed(location: UInt32?)
}

public final class USBWatcher {
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private let onChange: (USBChange) -> Void

    public init(onChange: @escaping (USBChange) -> Void) {
        self.onChange = onChange
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let changed: IOServiceMatchingCallback = { ctx, it in
            while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }
            guard let ctx else { return }
            Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue().onChange(.changed)
        }
        let ur44Removed: IOServiceMatchingCallback = { ctx, it in
            var locations: [UInt32?] = []
            while case let s = IOIteratorNext(it), s != 0 {
                let loc = IORegistryEntryCreateCFProperty(s, "locationID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
                locations.append(loc?.uint32Value)
                IOObjectRelease(s)
            }
            guard let ctx else { return }
            let watcher = Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue()
            locations.forEach { watcher.onChange(.ur44Removed(location: $0)) }
        }
        // Any device of the vendor appearing or going away is a change; a UR44 going away is reported with its port.
        let watches: [(String, Int?, IOServiceMatchingCallback)] = [
            (kIOFirstMatchNotification, nil, changed), (kIOTerminatedNotification, nil, changed),
            (kIOTerminatedNotification, USBScan.ur44ProductID, ur44Removed)]
        for (type, product, callback) in watches {
            guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { continue }
            match["idVendor"] = USBScan.vendorID
            if let product { match["idProduct"] = product }
            var it = io_iterator_t()
            if IOServiceAddMatchingNotification(port, type, match, callback, ctx, &it) == KERN_SUCCESS {
                while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }   // arm the notification
                iterators.append(it)
            }
        }
    }

    deinit {
        iterators.forEach { IOObjectRelease($0) }
        if let port { IONotificationPortDestroy(port) }
    }
}
