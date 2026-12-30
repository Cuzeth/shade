import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

// MARK: - Settings

@MainActor
final class Model: ObservableObject {
    @Published var trusted = Access.granted
    @Published var hiddenCount = 0
    @Published var dimmedCount = 0
    @Published var wallpaperUnreadable = false
    @Published var darkDock = false
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Pref.enabled); dimmer?.refresh() }
    }
    @Published var strength: Double {
        didSet { defaults.set(strength, forKey: Pref.strength); dimmer?.restyle() }
    }
    weak var dimmer: Dimmer?

    init() {
        enabled = defaults.object(forKey: Pref.enabled) as? Bool ?? true
        strength = defaults.object(forKey: Pref.strength) as? Double ?? defaultStrength
    }

    func update(from dimmer: Dimmer) {
        if trusted != dimmer.trusted { trusted = dimmer.trusted }
        if hiddenCount != dimmer.hiddenCount { hiddenCount = dimmer.hiddenCount }
        if dimmedCount != dimmer.dimmedCount { dimmedCount = dimmer.dimmedCount }
        if wallpaperUnreadable != dimmer.wallpaperUnreadable { wallpaperUnreadable = dimmer.wallpaperUnreadable }
        if darkDock != dimmer.darkDock { darkDock = dimmer.darkDock }
    }

    /// Saved only when you choose, so until then the guess keeps following Light and Dark Mode.
    func setDarkDock(_ dark: Bool) {
        defaults.set(dark, forKey: Pref.darkDock)
        darkDock = dark
        dimmer?.recolor()
    }

    func refreshLoginState() {
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            SMAppService.openSystemSettingsLoginItems()
        }
        refreshLoginState()
    }

    func promptForAccess() { Access.request() }

    func requestAccess() {
        promptForAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: Model

    var body: some View {
        Form {
            Section {
                if model.trusted {
                    HStack(spacing: 10) {
                        Image(systemName: model.enabled ? "checkmark.circle.fill" : "pause.circle.fill")
                            .font(.title2)
                            .foregroundStyle(model.enabled ? Color.green : Color.secondary)
                        Text(statusText)
                    }
                } else {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "hand.raised.fill")
                            .font(.title2)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Access.isOverride ? "Allow Shade to read the Dock" : "Allow Accessibility access")
                                .fontWeight(.semibold)
                            Text(Access.isOverride
                                ? "Shade needs it to see where your Dock icons are. In Privacy & Security > System & App Protection Override, turn on Shade and click Override System Protections. macOS can't limit Shade to the Dock."
                                : "Shade needs it to see where your Dock icons are. Turn on Shade in Privacy & Security > Accessibility.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button("Open Settings…") { model.requestAccess() }
                    }
                }
            }

            Section {
                Toggle("Dim hidden apps in the Dock", isOn: $model.enabled)
                LabeledContent("Strength") {
                    HStack(spacing: 8) {
                        Text("Light").font(.callout).foregroundStyle(.secondary)
                        Slider(value: $model.strength, in: 0.3...0.85)
                            .frame(width: 170)
                        Text("Strong").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .disabled(!model.enabled)
                if model.wallpaperUnreadable {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Dock color", selection: Binding(get: { model.darkDock }, set: { model.setDarkDock($0) })) {
                            Text("Light").tag(false)
                            Text("Dark").tag(true)
                        }
                        .pickerStyle(.segmented)
                        Text("Shade can't read this wallpaper, so it can't match your Dock exactly. Choose the closer color.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(!model.enabled)
                }
                Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
            }

            Section {
                HStack {
                    Text("Shade has no menu bar or Dock icon. Open it again to get back here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button("Quit Shade") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var statusText: String {
        guard model.enabled else { return "Paused. Hidden apps look the same as other apps." }
        switch model.dimmedCount {
        case 0 where model.hiddenCount == 0: return "Running. Hide an app with ⌘H and its Dock icon dims."
        case 0: return "Running. No hidden app has a Dock icon right now."
        case 1: return "Running. Dimming 1 hidden app."
        default: return "Running. Dimming \(model.dimmedCount) hidden apps."
        }
    }
}
