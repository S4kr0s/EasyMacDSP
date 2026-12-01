import EasyKit
import AppKit

/// About and diagnostics content for EasyMacDSP.
@MainActor enum AppInfo {
    static let repository = URL(string: "https://github.com/S4kr0s/EasyMacDSP")!
    /// Yamaha's download page for the macOS driver the UR44 needs.
    static let usbDriver = URL(string: "https://usa.yamaha.com/support/updates/yamaha-steinberg-usb-driver-v317-for-mac.html")!

    /// Support links stay empty until the GitHub Sponsors and Ko-fi handles exist (`.githubSponsors(…)`, `.kofi(…)`).
    static func about(model: MixerModel?) -> AboutInfo {
        AboutInfo(license: "GPL-3.0", repository: repository, support: [],
                  disclaimer: String(localized: "Unofficial. Not affiliated with Steinberg or Yamaha."),
                  diagnosticsFields: { diagnostics(model: model) })
    }

    /// Fields for "Copy Diagnostics" (English on purpose: they go into bug reports).
    static func diagnostics(model: MixerModel?) -> [DiagnosticsField] {
        var fields: [DiagnosticsField] = []
        if let model {
            fields.append(DiagnosticsField("UR44", model.connection.diagnosticText))
            fields.append(DiagnosticsField("UR44 firmware", model.firmware.isEmpty ? "unknown" : model.firmware))
        }
        let devices: String
        switch VirtualDevices().state {
        case .notInstalled: devices = "not installed"   // not shown (diagnostics)
        case .installed(let v): devices = "installed \(v.text)"
        case .updateAvailable(let installed, let bundled): devices = "installed \(installed.text), app brings \(bundled.text)"
        }
        fields.append(DiagnosticsField("Virtual devices", devices))
        let editor = !NSRunningApplication.runningApplications(withBundleIdentifier: MixerModel.stockEditorBundleID).isEmpty
        fields.append(DiagnosticsField("dspMixFx running", editor ? "yes" : "no"))
        return fields
    }
}

extension MixerModel.Connection {
    /// English status for diagnostics and the log.
    var diagnosticText: String {
        switch self {
        case .idle: "idle"
        case .connecting: "connecting"
        case .ready: "connected"
        case .demo: "demo"
        case .noDevice: "no UR44 on USB"
        case .unsupported(let name): "unsupported device: \(name)"   // not shown (diagnostics)
        case .failed(let why): "failed: \(why)"
        }
    }
}
