import Foundation

let defaults = UserDefaults.standard
let showSettingsNotification = Notification.Name("local.Shade.showSettings")

enum Pref {
    static let enabled = "enabled"
    static let strength = "strength"
    static let launchedBefore = "launchedBefore"
    static let darkDock = "darkDock"  // how the Dock looks, as chosen for wallpapers Shade can't read
}

let defaultStrength = 0.55
