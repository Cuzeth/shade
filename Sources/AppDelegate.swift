import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = Model()
    private let dimmer = Dimmer()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A second copy (launched with `open -n` or from Terminal) hands off to the running one and quits.
        let me = ProcessInfo.processInfo.processIdentifier
        if let id = Bundle.main.bundleIdentifier,
           let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
               .first(where: { $0.processIdentifier != me }) {
            NSApp.yieldActivation(to: running)
            DistributedNotificationCenter.default().postNotificationName(
                showSettingsNotification, object: nil, userInfo: nil, deliverImmediately: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
            return
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showSettingsFromElsewhere), name: showSettingsNotification, object: nil)
        installKeyboardShortcuts()

        model.dimmer = dimmer
        dimmer.onUpdate = { [weak self] in
            guard let self else { return }
            self.model.update(from: self.dimmer)
        }
        dimmer.start()

        let firstLaunch = !defaults.bool(forKey: Pref.launchedBefore)
        if firstLaunch {
            defaults.set(true, forKey: Pref.launchedBefore)
            try? SMAppService.mainApp.register()
            model.refreshLoginState()
        }
        if !AXIsProcessTrusted() {
            if firstLaunch { model.promptForAccess() }
            showSettings()
        } else if firstLaunch {
            showSettings()
        }
    }

    /// The wallpaper may have changed while the settings window was in the background.
    func applicationDidBecomeActive(_ notification: Notification) {
        if window?.isVisible == true { dimmer.checkWallpaper() }
    }

    /// Opening the app while it runs (double-click, Spotlight, `open`) lands here.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc private func showSettingsFromElsewhere() { showSettings() }

    private func showSettings() {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: model))
            hosting.sizingOptions = [.preferredContentSize]
            let window = NSWindow(contentViewController: hosting)
            window.title = "Shade"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        model.refreshLoginState()
        dimmer.refresh()
        dimmer.checkWallpaper()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    /// No menu bar shows for a background app, but ⌘W should still close the window.
    private func installKeyboardShortcuts() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appItem.submenu = appMenu
        main.addItem(appItem)
        NSApp.mainMenu = main
    }
}
