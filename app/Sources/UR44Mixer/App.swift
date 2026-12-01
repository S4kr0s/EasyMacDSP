import EasyKit
import EasyUpdater
import AppKit
import SwiftUI

@main
struct EasyMacDSPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var model: MixerModel
    @State private var scenes: SceneStore
    @State private var rules: AutoRules
    @State private var router: AppRouter
    @State private var streams: StreamMixes
    @State private var midi: MIDIControl

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let sceneRoot = AppMigration.run(support: support)

        _model = State(initialValue: MixerModel())
        _scenes = State(initialValue: SceneStore(appSupport: sceneRoot))
        _rules = State(initialValue: AutoRules())
        _router = State(initialValue: AppRouter())
        _streams = State(initialValue: StreamMixes())
        _midi = State(initialValue: MIDIControl())
    }

    var body: some Scene {
        Window("EasyMacDSP", id: "main") {
            ContentView()
                .environment(model)
                .environment(scenes)
                .environment(rules)
                .environment(router)
                .environment(streams)
                .environment(midi)
                .environment(\.locale, MetricFormat.appLocale)
                .monospacedDigit()
                .onAppear {
                    guard delegate.model == nil else { return }
                    delegate.configurePanel(model: model, scenes: scenes,
                                            open: { openWindow(id: "main") }, settings: { openSettings() })
                    delegate.model = model; delegate.router = router; delegate.streams = streams; streams.mixes.forEach { $0.router = router }; midi.model = model; midi.start(); rules.model = model; rules.scenes = scenes
                    HotKeys.shared.model = model; HotKeys.shared.apply()
                    model.bindAudio(streams: streams, router: router)
                    model.connect()
                    Snapshot.scheduleIfRequested(settings: { openSettings() }, about: { AboutWindow.show(AppInfo.about(model: model)) })
                    if ProcessInfo.processInfo.environment["UR44_DEMO"] == nil { router.start() }
                }
                .onOpenURL { URLCommands.handle($0, model: model, scenes: scenes, streams: streams) }
        }
        .defaultSize(width: 1220, height: 840)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About EasyMacDSP") { AboutWindow.show(AppInfo.about(model: model)) }
                CheckForUpdatesButton(delegate.updater)
            }
            CommandGroup(replacing: .help) {
                Button("Copy Diagnostics") {
                    Task { _ = await Diagnostics.copyToClipboard(fields: AppInfo.diagnostics(model: model)) }
                }
                Link("EasyMacDSP on GitHub", destination: AppInfo.repository)
            }
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Mixer") {
                Button("MIX 1") { model.mix = 0 }.keyboardShortcut("1")
                Button("MIX 2") { model.mix = 1 }.keyboardShortcut("2")
                Divider()
                Button("Read Settings from UR44") { model.resync() }.keyboardShortcut("r")
                Button("Reconnect") { model.connect() }
            }
        }
        Settings {
            SetupView(updater: delegate.updater)
                .environment(model).environment(scenes).environment(rules).environment(midi).environment(streams).environment(router)
                .environment(\.locale, MetricFormat.appLocale)
                .monospacedDigit()
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: MixerModel?
    var router: AppRouter?
    var streams: StreamMixes?
    /// Sparkle updater; inactive in builds without SUFeedURL and SUPublicEDKey (debug and local builds).
    let updater = AppUpdater()

    private var item: NSStatusItem?
    private var panel: FloatingPanelController?

    func configurePanel(model: MixerModel, scenes: SceneStore,
                                   open: @escaping () -> Void, settings: @escaping () -> Void) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "EasyMacDSP")
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        self.item = item

        func present(_ action: @escaping () -> Void) {
            panel?.close()
            NSApp.activate(ignoringOtherApps: true)
            action()
        }
        let controller = FloatingPanelController {
            MiniMixer(open: { present(open) }, settings: { present(settings) },
                      maxBodyHeight: max(200, (item.button?.window?.screen?.visibleFrame.height ?? 600) - 150))
                .environment(model).environment(scenes)
                .environment(\.locale, MetricFormat.appLocale)
        }
        controller.onSettings = { present(settings) }
        panel = controller
    }

    @objc private func togglePanel() {
        if let button = item?.button { panel?.toggle(relativeTo: button) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if ProcessInfo.processInfo.environment["UR44_SNAPSHOT"] == nil { NSApp.activate(ignoringOtherApps: true) }
    }
    // The menu bar mixer keeps working after the main window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        streams?.stopAll(); router?.stopAll(); model?.disconnect()
    }
}

/// Development aid: UR44_SNAPSHOT=<path.png> renders the app's windows to PNG files after a delay
/// (UR44_SNAPSHOT_DELAY seconds, default 2) and quits. Used to check the UI without screen access.
/// UR44_SNAPSHOT_OPEN=setup,about also opens those windows first.
enum Snapshot {
    @MainActor static func scheduleIfRequested(settings: () -> Void, about: () -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["UR44_SNAPSHOT"] else { return }
        let delay = Double(env["UR44_SNAPSHOT_DELAY"] ?? "") ?? 2
        let open = (env["UR44_SNAPSHOT_OPEN"] ?? "").split(separator: ",")
        if open.contains("setup") { settings() }
        if open.contains("about") { about() }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            for (i, w) in NSApp.windows.filter({ $0.isVisible }).enumerated() {
                guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                let url = URL(fileURLWithPath: i == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(i).png"))
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
            NSApp.terminate(nil)
        }
    }
}
