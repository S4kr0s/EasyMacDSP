import AppKit
import EasyKit
import EasyUpdater
import Observation
import SwiftUI

@main
struct EasyMacDSPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow; @Environment(\.openSettings) private var openSettings
    @State private var model = MixerModel(); @State private var scenes: SceneStore; @State private var rules = AutoRules()
    @State private var router = AppRouter(); @State private var streams = StreamMixes(); @State private var midi = MIDIControl()

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL.applicationSupportDirectory
        _scenes = State(initialValue: SceneStore(appSupport: AppMigration.run(support: support)))
    }
    private func withEnv<V: View>(_ v: V) -> some View { v.environment(model).environment(scenes).environment(rules).environment(router).environment(streams).environment(midi).environment(\.locale, MetricFormat.appLocale).monospacedDigit() }
    private func setVisible(_ v: Bool) { model.setMainVisible(v); streams.setWindowVisible(v); router.setWindowVisible(v) }

    var body: some Scene {
        Window("EasyMacDSP", id: "main") {
            withEnv(ContentView()).background(WindowVisibilityTracker { setVisible($0) })
                .onAppear {
                    setVisible(true); guard delegate.model == nil else { return }
                    delegate.configurePanel(model: model, scenes: scenes, open: { openWindow(id: "main") }, settings: { openSettings() })
                    delegate.model = model; delegate.router = router; delegate.streams = streams; delegate.midi = midi; delegate.rules = rules
                    streams.mixes.forEach { $0.router = router }; midi.model = model; rules.model = model; rules.scenes = scenes; HotKeys.shared.model = model
                    model.bindAudio(streams: streams, router: router)
                    Snapshot.scheduleIfRequested(settings: { openSettings() }, about: { AboutWindow.show(AppInfo.about(model: model)) })
                    Task { @MainActor in await Task.yield(); HotKeys.shared.apply(); model.connect(); midi.start(); streams.refreshAllOutputs(); if ProcessInfo.processInfo.environment["UR44_DEMO"] == nil { router.start() } }
                }
                .onDisappear { setVisible(false) }
                .onOpenURL { URLCommands.handle($0, model: model, scenes: scenes, streams: streams) }
        }
        .defaultSize(width: 1220, height: 840).windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) { Button("About EasyMacDSP") { AboutWindow.show(AppInfo.about(model: model)) }; CheckForUpdatesButton(delegate.updater) }
            CommandGroup(replacing: .help) { Button("Copy Diagnostics") { Task { _ = await Diagnostics.copyToClipboard(fields: AppInfo.diagnostics(model: model)) } }; Link("EasyMacDSP on GitHub", destination: AppInfo.repository) }
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Mixer") {
                Button("MIX 1") { model.mix = 0 }.keyboardShortcut("1"); Button("MIX 2") { model.mix = 1 }.keyboardShortcut("2"); Divider()
                Button("Read Settings from UR44") { model.resync() }.keyboardShortcut("r"); Button("Reconnect") { model.connect() }
            }
        }
        Settings { withEnv(SetupView(updater: delegate.updater)) }
    }
}

private struct WindowVisibilityTracker: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void
    final class ProbeView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?; nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []; private var last: Bool?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); clearObservers(); guard let w = window else { emit(false); return }; let nc = NotificationCenter.default
            for (obj, names) in [(w as AnyObject, [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification]), (NSApp as AnyObject, [NSApplication.didHideNotification, NSApplication.didUnhideNotification])] {
                for name in names { tokens.append(nc.addObserver(forName: name, object: obj, queue: .main) { [weak self] n in let c = n.name == NSWindow.willCloseNotification; MainActor.assumeIsolated { self?.evaluate(closing: c) } }) }
            }
            evaluate(closing: false)
        }
        @MainActor private func evaluate(closing: Bool) { guard !closing, let w = window else { emit(false); return }; emit(!NSApp.isHidden && w.isVisible && !w.isMiniaturized && w.occlusionState.contains(.visible)) }
        @MainActor private func emit(_ v: Bool) { guard v != last else { return }; last = v; onChange?(v) }
        private func clearObservers() { let nc = NotificationCenter.default; tokens.forEach { nc.removeObserver($0) }; tokens = [] }
        deinit { clearObservers() }
    }
    func makeNSView(context: Context) -> ProbeView { let v = ProbeView(); v.onChange = onChange; return v }
    func updateNSView(_ v: ProbeView, context: Context) { v.onChange = onChange }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: MixerModel?, router: AppRouter?, streams: StreamMixes?, midi: MIDIControl?, rules: AutoRules?
    let updater = AppUpdater(); private var item: NSStatusItem?, panel: FloatingPanelController?

    func configurePanel(model: MixerModel, scenes: SceneStore, open: @escaping () -> Void, settings: @escaping () -> Void) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "EasyMacDSP"); item.button?.target = self; item.button?.action = #selector(togglePanel); self.item = item
        func present(_ action: @escaping () -> Void) { panel?.close(); NSApp.activate(ignoringOtherApps: true); action() }
        let c = FloatingPanelController { MiniMixer(open: { present(open) }, settings: { present(settings) }, maxBodyHeight: max(200, (item.button?.window?.screen?.visibleFrame.height ?? 600) - 150)).environment(model).environment(scenes).environment(\.locale, MetricFormat.appLocale) }
        c.onSettings = { present(settings) }; c.onClose = { [weak model] in model?.setMiniVisible(false) }; panel = c
    }
    @objc private func togglePanel() { if let b = item?.button { panel?.toggle(relativeTo: b) } }
    func applicationDidFinishLaunching(_ notification: Notification) { NSApp.setActivationPolicy(.regular); if ProcessInfo.processInfo.environment["UR44_SNAPSHOT"] == nil { NSApp.activate(ignoringOtherApps: true) } }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { streams?.flushAll(); router?.flush(); midi?.flush(); rules?.flush(); streams?.stopAll(); router?.stopAll(); midi?.stop(); model?.disconnect() }
}

enum Snapshot {
    @MainActor static func scheduleIfRequested(settings: () -> Void, about: () -> Void) {
        let env = ProcessInfo.processInfo.environment; guard let path = env["UR44_SNAPSHOT"] else { return }
        let open = (env["UR44_SNAPSHOT_OPEN"] ?? "").split(separator: ","); if open.contains("setup") { settings() }; if open.contains("about") { about() }
        DispatchQueue.main.asyncAfter(deadline: .now() + (Double(env["UR44_SNAPSHOT_DELAY"] ?? "") ?? 2)) {
            for (i, w) in NSApp.windows.filter(\.isVisible).enumerated() {
                guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }; v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: i == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(i).png")))
            }
            NSApp.terminate(nil)
        }
    }
}

@MainActor enum AppInfo {
    static let repository = URL(string: "https://github.com/S4kr0s/EasyMacDSP") ?? URL(fileURLWithPath: "/")
    static let usbDriver = URL(string: "https://usa.yamaha.com/support/updates/yamaha-steinberg-usb-driver-v317-for-mac.html") ?? URL(fileURLWithPath: "/")
    static func about(model: MixerModel?) -> AboutInfo { AboutInfo(license: "GPL-3.0", repository: repository, support: [], disclaimer: String(localized: "Unofficial. Not affiliated with Steinberg or Yamaha."), diagnosticsFields: { diagnostics(model: model) }) }
    static func diagnostics(model: MixerModel?) -> [DiagnosticsField] {
        var fields: [DiagnosticsField] = []; if let model { fields += [DiagnosticsField("UR44", model.connection.diagnosticText), DiagnosticsField("UR44 firmware", model.firmware.isEmpty ? "unknown" : model.firmware)] } // not shown
        let dev: String = switch VirtualDevices().state { case .notInstalled: "not installed"; case .installed(let v): "installed \(v.text)"; case .updateAvailable(let i, let b): "installed \(i.text), app brings \(b.text)" } // not shown
        return fields + [DiagnosticsField("Virtual devices", dev), DiagnosticsField("dspMixFx running", NSRunningApplication.runningApplications(withBundleIdentifier: MixerModel.stockEditorBundleID).isEmpty ? "no" : "yes")] // not shown
    }
}
extension MixerModel.Connection {
    var diagnosticText: String { switch self { case .idle: "idle"; case .connecting: "connecting"; case .ready: "connected"; case .demo: "demo"; case .noDevice: "no UR44 on USB"; case .unsupported(let n): "unsupported device: \(n)"; case .failed(let w): "failed: \(w)" } } // not shown
}

@MainActor enum AppMigration {
    nonisolated static let current = "de.sakros.EasyMacDSP"
    nonisolated static let sources: [(domain: String, marker: String)] = [("com.s4kr0s.EasyMacDSP", "EasyMacDSP.migrated.com.s4kr0s"), ("local.ur44mixer", "EasyMacDSP.migrated.local.ur44mixer")]
    @discardableResult static func run(support: URL, currentDomain: String = current, sources: [(domain: String, marker: String)] = sources) -> URL {
        let legacy = support.appendingPathComponent("UR44 Mixer", isDirectory: true), target = support.appendingPathComponent("EasyMacDSP", isDirectory: true); var failed = false
        if FileManager.default.fileExists(atPath: target.path) { merge(legacy, into: target, clashes: support.appendingPathComponent("UR44 Mixer (not imported)", isDirectory: true)) }
        for s in sources { do { try LegacyMigration.run(oldDomain: s.domain, newDomain: currentDomain, folders: [.init(from: legacy, to: target)], marker: s.marker) } catch { NSLog("EasyMacDSP migration from %@ failed: %@", s.domain, error.localizedDescription); failed = true } }
        return sceneRoot(target: target, legacy: legacy, failed: failed)
    }
    static func merge(_ from: URL, into: URL, clashes: URL) {
        let fm = FileManager.default; guard let items = try? fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent, dest = into.appendingPathComponent(name); var isDir: ObjCBool = false, destIsDir: ObjCBool = false; fm.fileExists(atPath: item.path, isDirectory: &isDir)
            if !fm.fileExists(atPath: dest.path, isDirectory: &destIsDir) { try? fm.moveItem(at: item, to: dest) }
            else if isDir.boolValue && destIsDir.boolValue { merge(item, into: dest, clashes: clashes.appendingPathComponent(name, isDirectory: true)) }
            else if (try? fm.createDirectory(at: clashes, withIntermediateDirectories: true)) != nil, !fm.fileExists(atPath: clashes.appendingPathComponent(name).path) { try? fm.moveItem(at: item, to: clashes.appendingPathComponent(name)) }
        }
        rmdir(from.path)
    }
    static func sceneRoot(target: URL, legacy: URL, failed: Bool) -> URL { let fm = FileManager.default; return failed && !fm.fileExists(atPath: target.path) && fm.fileExists(atPath: legacy.path) ? legacy : target }
}

@MainActor @Observable final class SceneStore {
    struct Entry: Identifiable, Equatable { let id: URL; let name: String; let values: [String: [Int]] }
    private struct File: Codable { var name: String; var saved: Date; var values: [String: [Int]] }
    private(set) var entries: [Entry] = []
    let directory: URL
    init(appSupport: URL) { directory = appSupport.appendingPathComponent("Scenes", isDirectory: true); try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); reload() }
    func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [], dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        entries = urls.filter { $0.pathExtension == "json" }.compactMap { url in guard let d = try? Data(contentsOf: url), let f = try? dec.decode(File.self, from: d) else { return nil }; return Entry(id: url, name: f.name, values: f.values) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    func save(name rawName: String, values: [String: [Int]]) {
        let typed = rawName.trimmingCharacters(in: .whitespacesAndNewlines), name = typed.isEmpty ? unusedDefaultName() : typed, url = directory.appendingPathComponent(Self.fileName(name) + ".json")
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(File(name: name, saved: Date(), values: values)), (try? data.write(to: url, options: .atomic)) != nil else { return }
        entries.removeAll { $0.id == url }; entries.append(Entry(id: url, name: name, values: values)); entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private static func fileName(_ n: String) -> String { n.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") }
    private func unusedDefaultName() -> String {
        var n = entries.count + 1
        while true { let name = String(localized: "Scene \(n)"), f = directory.appendingPathComponent(Self.fileName(name) + ".json"); if !entries.contains(where: { $0.name == name }) && !FileManager.default.fileExists(atPath: f.path) { return name }; n += 1 }
    }
    func delete(_ e: Entry) { try? FileManager.default.trashItem(at: e.id, resultingItemURL: nil); entries.removeAll { $0.id == e.id } }
    func reveal() { NSWorkspace.shared.activateFileViewerSelecting([directory]) }
}
