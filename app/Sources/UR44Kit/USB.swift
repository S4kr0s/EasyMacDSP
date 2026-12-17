import Foundation
import IOKit
import IOKit.usb

public struct SteinbergUSBDevice: Equatable, Sendable {
    public let location: UInt32, productID: Int, name: String
    public init(location: UInt32, productID: Int, name: String) { self.location = location; self.productID = productID; self.name = name }
}

public enum Hardware: Equatable, Sendable { case none, ur44(location: UInt32), unsupported(name: String) }
public enum USBChange: Equatable, Sendable { case changed, ur44Removed(location: UInt32?) }

public enum USBScan {
    public static let vendorID = 0x0499, ur44ProductID = 0x150E

    public static func devices() -> [SteinbergUSBDevice] {
        var result: [SteinbergUSBDevice] = []
        for cls in ["IOUSBHostDevice", "IOUSBDevice"] {
            guard let match = IOServiceMatching(cls) as NSMutableDictionary? else { continue }
            match["idVendor"] = vendorID; var it = io_iterator_t()
            guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(it) }
            while case let dev = IOIteratorNext(it), dev != 0 {
                defer { IOObjectRelease(dev) }
                func prop(_ k: String) -> Any? { IORegistryEntryCreateCFProperty(dev, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
                guard let loc = (prop("locationID") as? NSNumber)?.uint32Value, let pid = (prop("idProduct") as? NSNumber)?.intValue,
                      !result.contains(where: { $0.location == loc }) else { continue }
                result.append(.init(location: loc, productID: pid, name: (prop("USB Product Name") as? String) ?? (prop("kUSBProductString") as? String) ?? ""))
            }
            if !result.isEmpty { break }
        }
        return result
    }

    public static func classify(_ devices: [SteinbergUSBDevice]) -> Hardware {
        if let ur44 = devices.first(where: { $0.productID == ur44ProductID }) { return .ur44(location: ur44.location) }
        if let other = devices.first(where: { isURModel($0.name) }) { return .unsupported(name: other.name) }
        return .none
    }
    static func isURModel(_ name: String) -> Bool { name.uppercased().replacingOccurrences(of: "STEINBERG", with: "").trimmingCharacters(in: .whitespaces).hasPrefix("UR") }
    public static func current() -> Hardware { classify(devices()) }
}

public final class USBWatcher {
    private var port: IONotificationPortRef?, iterators: [io_iterator_t] = []
    private let onChange: (USBChange) -> Void

    public init(onChange: @escaping (USBChange) -> Void) {
        self.onChange = onChange
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port; IONotificationPortSetDispatchQueue(port, .main)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let changed: IOServiceMatchingCallback = { ctx, it in
            while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }
            if let ctx { Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue().onChange(.changed) }
        }
        let ur44Removed: IOServiceMatchingCallback = { ctx, it in
            var locs: [UInt32?] = []
            while case let s = IOIteratorNext(it), s != 0 {
                locs.append((IORegistryEntryCreateCFProperty(s, "locationID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.uint32Value)
                IOObjectRelease(s)
            }
            if let ctx { let w = Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue(); locs.forEach { w.onChange(.ur44Removed(location: $0)) } }
        }
        for (type, product, cb) in [(kIOFirstMatchNotification, nil as Int?, changed), (kIOTerminatedNotification, nil, changed), (kIOTerminatedNotification, USBScan.ur44ProductID, ur44Removed)] {
            guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { continue }
            match["idVendor"] = USBScan.vendorID; if let product { match["idProduct"] = product }
            var it = io_iterator_t()
            if IOServiceAddMatchingNotification(port, type, match, cb, ctx, &it) == KERN_SUCCESS {
                while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }; iterators.append(it)
            }
        }
    }
    deinit { iterators.forEach { IOObjectRelease($0) }; if let port { IONotificationPortDestroy(port) } }
}
