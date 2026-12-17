import AppKit
import EasyKit

@MainActor enum AppInfo {
    static let repository = URL(string: "https://github.com/S4kr0s/EasyMacDSP") ?? URL(fileURLWithPath: "/")
    static let usbDriver = URL(string: "https://usa.yamaha.com/support/updates/yamaha-steinberg-usb-driver-v317-for-mac.html") ?? URL(fileURLWithPath: "/")

    static func about(model: MixerModel?) -> AboutInfo {
        AboutInfo(license: "GPL-3.0", repository: repository, support: [], disclaimer: String(localized: "Unofficial. Not affiliated with Steinberg or Yamaha."), diagnosticsFields: { diagnostics(model: model) })
    }

    static func diagnostics(model: MixerModel?) -> [DiagnosticsField] {
        var fields: [DiagnosticsField] = []
        if let model {
            fields.append(DiagnosticsField("UR44", model.connection.diagnosticText))
            fields.append(DiagnosticsField("UR44 firmware", model.firmware.isEmpty ? "unknown" : model.firmware)) // not shown
        }
        let devices: String = switch VirtualDevices().state {
        case .notInstalled: "not installed" // not shown
        case .installed(let v): "installed \(v.text)"
        case .updateAvailable(let i, let b): "installed \(i.text), app brings \(b.text)"
        }
        fields.append(DiagnosticsField("Virtual devices", devices))
        fields.append(DiagnosticsField("dspMixFx running", NSRunningApplication.runningApplications(withBundleIdentifier: MixerModel.stockEditorBundleID).isEmpty ? "no" : "yes")) // not shown
        return fields
    }
}

extension MixerModel.Connection {
    var diagnosticText: String {
        switch self {
        case .idle: "idle" // not shown
        case .connecting: "connecting" // not shown
        case .ready: "connected" // not shown
        case .demo: "demo" // not shown
        case .noDevice: "no UR44 on USB" // not shown
        case .unsupported(let name): "unsupported device: \(name)" // not shown
        case .failed(let why): "failed: \(why)" // not shown
        }
    }
}
