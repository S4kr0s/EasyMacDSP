import AppKit
import EasyKit
import EasyUpdater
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
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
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
                .environment(model).environment(scenes).environment(rules).environment(router).environment(streams).environment(midi)
                .environment(\.locale, MetricFormat.appLocale)
                .monospacedDigit()
                .background(WindowVisibilityTracker { visible in
                    model.setMainVisible(visible)
                    streams.setWindowVisible(visible)
                    router.setWindowVisible(visible)
                })
                .onAppear {
                    model.setMainVisible(true); streams.setWindowVisible(true); router.setWindowVisible(true)
                    guard delegate.model == nil else { return }
                    delegate.configurePanel(model: model, scenes: scenes,
                                            open: { openWindow(id: "main") }, settings: { openSettings() })
                    delegate.model = model; delegate.router = router; delegate.streams = streams
                    delegate.midi = midi; delegate.rules = rules
                    streams.mixes.forEach { $0.router = router }
                    midi.model = model; rules.model = model; rules.scenes = scenes; HotKeys.shared.model = model
                    model.bindAudio(streams: streams, router: router)
                    Snapshot.scheduleIfRequested(settings: { openSettings() }, about: { AboutWindow.show(AppInfo.about(model: model)) })
                    // Defer hardware/MIDI/CoreAudio probing past first frame for instant startup.
                    Task { @MainActor in
                        await Task.yield()
                        HotKeys.shared.apply()
                        model.connect()
                        midi.start()
                        streams.refreshAllOutputs()
                        if ProcessInfo.processInfo.environment["UR44_DEMO"] == nil { router.start() }
                    }
                }
                .onDisappear {
                    model.setMainVisible(false); streams.setWindowVisible(false); router.setWindowVisible(false)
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
                Button("Copy Diagnostics") { Task { _ = await Diagnostics.copyToClipboard(fields: AppInfo.diagnostics(model: model)) } }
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

/// Reports real window visibility (occlusion, miniaturize, close, app hide) so background windows incur 0% UI CPU.
private struct WindowVisibilityTracker: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    final class ProbeView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []
        private var last: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clearObservers()
            guard let w = window else { emit(false); return }
            let nc = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
                tokens.append(nc.addObserver(forName: name, object: w, queue: .main) { [weak self] n in
                    let closing = n.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated { self?.evaluate(closing: closing) }
                })
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                tokens.append(nc.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.evaluate(closing: false) }
                })
            }
            evaluate(closing: false)
        }

        @MainActor private func evaluate(closing: Bool) {
            guard !closing, let w = window else { emit(false); return }
            let visible = !NSApp.isHidden && w.isVisible && !w.isMiniaturized && w.occlusionState.contains(.visible)
            emit(visible)
        }

        @MainActor private func emit(_ visible: Bool) {
            guard visible != last else { return }
            last = visible; onChange?(visible)
        }

        private func clearObservers() {
            let nc = NotificationCenter.default
            tokens.forEach { nc.removeObserver($0) }; tokens = []
        }

        deinit { clearObservers() }
    }

    func makeNSView(context: Context) -> ProbeView { let v = ProbeView(); v.onChange = onChange; return v }
    func updateNSView(_ v: ProbeView, context: Context) { v.onChange = onChange }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: MixerModel?, router: AppRouter?, streams: StreamMixes?, midi: MIDIControl?, rules: AutoRules?
    let updater = AppUpdater()
    private var item: NSStatusItem?
    private var panel: FloatingPanelController?

    func configurePanel(model: MixerModel, scenes: SceneStore, open: @escaping () -> Void, settings: @escaping () -> Void) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "EasyMacDSP")
        item.button?.target = self; item.button?.action = #selector(togglePanel)
        self.item = item

        func present(_ action: @escaping () -> Void) { panel?.close(); NSApp.activate(ignoringOtherApps: true); action() }
        let controller = FloatingPanelController {
            MiniMixer(open: { present(open) }, settings: { present(settings) },
                      maxBodyHeight: max(200, (item.button?.window?.screen?.visibleFrame.height ?? 600) - 150))
                .environment(model).environment(scenes).environment(\.locale, MetricFormat.appLocale)
        }
        controller.onSettings = { present(settings) }
        controller.onClose = { [weak model] in model?.setMiniVisible(false) }
        panel = controller
    }

    @objc private func togglePanel() { if let button = item?.button { panel?.toggle(relativeTo: button) } }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if ProcessInfo.processInfo.environment["UR44_SNAPSHOT"] == nil { NSApp.activate(ignoringOtherApps: true) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        streams?.flushAll(); router?.flush(); midi?.flush(); rules?.flush()
        streams?.stopAll(); router?.stopAll(); midi?.stop(); model?.disconnect()
    }
}

enum Snapshot {
    @MainActor static func scheduleIfRequested(settings: () -> Void, about: () -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["UR44_SNAPSHOT"] else { return }
        let delay = Double(env["UR44_SNAPSHOT_DELAY"] ?? "") ?? 2
        let open = (env["UR44_SNAPSHOT_OPEN"] ?? "").split(separator: ",")
        if open.contains("setup") { settings() }
        if open.contains("about") { about() }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            for (i, w) in NSApp.windows.filter(\.isVisible).enumerated() {
                guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                let url = URL(fileURLWithPath: i == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(i).png"))
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
            NSApp.terminate(nil)
        }
    }
}
