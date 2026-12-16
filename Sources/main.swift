// Shade: dims the Dock icons of hidden apps, which macOS 27 stopped doing.
//
// It runs in the background with no menu bar icon and no Dock icon. Opening it again shows the settings window.
// It reads where Dock icons are through the Accessibility API and draws click-through veils over hidden apps.

import AppKit

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
