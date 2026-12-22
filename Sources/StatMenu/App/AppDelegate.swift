import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let settings = AppSettings()
    private let store = SystemStore()
    private let sampler = Sampler()
    private var controllers: [ItemContent: StatusItemController] = [:]
    private var settingsWindow: NSWindow?
    private var appliedInterval: Double = 0
    private var saveTimer: Timer?
    private var displayAsleep = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppActions.shared.openSettingsHandler = { [weak self] in self?.showSettings() }
        AppActions.shared.updater.start()

        store.longTerm.load()
        store.dataUsage.load()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.longTerm.save()
                self?.store.dataUsage.save()
            }
        }
        saveTimer?.tolerance = 120

        sampler.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            self.store.apply(snapshot)
            if !self.displayAsleep { self.controllers.values.forEach { $0.refresh() } }
        }
        observeDisplaySleep()
        sampler.setNetworkInterface(settings.networkInterface)
        sampler.setDiskSelection(settings.diskSelection)
        restartSampler()

        syncStatusItems()
        settings.onChange = { [weak self] in self?.settingsChanged() }

        let firstRunKey = "didConfigureLaunchAtLogin"
        if !UserDefaults.standard.bool(forKey: firstRunKey) {
            UserDefaults.standard.set(true, forKey: firstRunKey)
            LoginItem.setEnabled(true)
        }

        // QA hook: `--open <module>` opens that module's dropdown shortly after launch.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--open"), i + 1 < args.count, let module = Module(rawValue: args[i + 1]) {
            UserDefaults.standard.set(module.rawValue, forKey: "selectedTab")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                (self?.controllers[.single(module)] ?? self?.controllers[.combined])?.open()
            }
            // `--switch <module>` then changes tab, to check the panel re-anchors correctly.
            if let j = args.firstIndex(of: "--switch"), j + 1 < args.count, let next = Module(rawValue: args[j + 1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    UserDefaults.standard.set(next.rawValue, forKey: "selectedTab")
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.longTerm.save(synchronously: true)
        store.dataUsage.save(synchronously: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    private func restartSampler() {
        appliedInterval = settings.updateInterval
        sampler.start(interval: displayAsleep ? 30 : settings.updateInterval)
    }

    /// With the display off nobody is looking, so only sample every 30 s to keep the history, energy and
    /// data totals going. (Energy ignores gaps over a minute, so don't go slower than that.)
    private func observeDisplaySleep() {
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.displayAsleep != asleep else { return }
                    self.displayAsleep = asleep
                    if asleep { self.controllers.values.forEach { $0.close() } }
                    self.restartSampler()
                }
            }
        }
    }

    private func settingsChanged() {
        if settings.updateInterval != appliedInterval { restartSampler() }
        sampler.setNetworkInterface(settings.networkInterface)
        sampler.setDiskSelection(settings.diskSelection)
        syncStatusItems()
        controllers.values.forEach { $0.refresh(force: true) }
    }

    /// Creates/removes status items to match settings. Separate items are created right-to-left so the
    /// default order in the menu bar matches `Module.allCases`.
    private func syncStatusItems() {
        let wanted: [ItemContent] = settings.enabledModules.isEmpty ? [] :
            (settings.combined ? [.combined] : Module.allCases.reversed().filter(settings.isEnabled).map { .single($0) })
        for (content, controller) in controllers where !wanted.contains(content) {
            controller.remove()
            controllers[content] = nil
        }
        for content in wanted where controllers[content] == nil {
            let controller = StatusItemController(content: content, store: store, settings: settings, sampler: sampler)
            controller.onOpen = { [weak self] opened in
                self?.controllers.values.filter { $0 !== opened }.forEach { $0.close() }
            }
            controllers[content] = controller
        }
    }

    private func showSettings() {
        controllers.values.forEach { $0.close() }
        if settingsWindow == nil {
            let hosting = NSHostingController(rootView: SettingsView(settings: settings, store: store))
            let window = NSWindow(contentViewController: hosting)
            window.title = "StatMenu Settings"
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            hosting.sizingOptions = [.minSize]
            window.setContentSize(NSSize(width: 760, height: 560))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Lets go of the settings window, which would otherwise stay in memory and keep updating unseen.
    func windowWillClose(_ notification: Notification) {
        let closing = settingsWindow
        settingsWindow = nil
        DispatchQueue.main.async { _ = closing }   // keep it alive until AppKit has finished closing it
    }
}
