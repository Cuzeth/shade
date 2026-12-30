import AppKit
import ApplicationServices

// MARK: - Dock settings

/// The Dock's own preferences, read fresh: the Dock writes them from its process.
enum DockPrefs {
    private static let domain = "com.apple.dock" as CFString

    static func sync() { CFPreferencesAppSynchronize(domain) }
    static func string(_ key: String) -> String? { CFPreferencesCopyAppValue(key as CFString, domain) as? String }
    static func bool(_ key: String) -> Bool { (CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber)?.boolValue ?? false }
    static func double(_ key: String) -> Double { (CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber)?.doubleValue ?? 0 }
}

enum DockEdge: String {
    case bottom, left, right

    static var current: DockEdge { DockEdge(rawValue: DockPrefs.string("orientation") ?? "") ?? .bottom }
}

// MARK: - Permission

/// Shade only reads the Dock, but macOS 27.3 can't limit it to that. Its per-app access refuses Apple-signed apps
/// that have no Dock icon of their own as targets, the Dock included, even after the Dock is added to Shade's list in
/// System Settings. So Shade needs access to all apps.
enum Access {
    /// From macOS 27.3 the Accessibility list is called System & App Protection Override.
    static var isOverride: Bool {
        if #available(macOS 27.3, *) { true } else { false }
    }

    /// Not cached: access can change at any time.
    static var granted: Bool { check(prompt: false) }

    /// Before macOS 27.3 this shows the system's alert, which also adds Shade to the list in System Settings.
    /// From 27.3 macOS shows that alert only for assistive apps, so there the user turns Shade on by hand.
    static func request() { _ = check(prompt: true) }

    private static func check(prompt: Bool) -> Bool {
        var options: [String: Any] = [:]
        if prompt { options[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] = true }
        // From 27.3 the plain check is true once any single app is allowed, which never covers the Dock.
        if #available(macOS 27.3, *) {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = kAXTrustedCheckTargetAllApplications
        }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}

// MARK: - Reading the Dock

struct DockTile {
    let element: AXUIElement
    let path: String
    let copy: Int  // 0 for the first tile with this path, 1 for the next: each running copy of an app has its own tile
    var frame: CGRect  // Accessibility coordinates: origin at the top-left of the primary screen
    var badge: String?
    var leading = false  // the veil was last drawn ahead of `frame`, following a movement

    /// Tells this tile's veil apart from the veil of another copy of the same app.
    var key: String { copy == 0 ? path : "\(path)#\(copy)" }
}

@MainActor
enum DockAX {
    private static let childrenAttr = kAXChildrenAttribute as CFString
    private static let roleAttr = kAXRoleAttribute as CFString
    private static let posSizeAttrs = [kAXPositionAttribute as CFString, kAXSizeAttribute as CFString] as CFArray
    private static let posSizeBadgeAttrs = [
        kAXPositionAttribute as CFString, kAXSizeAttribute as CFString, "AXStatusLabel" as CFString
    ] as CFArray
    private static let identityAttrs = [
        kAXSubroleAttribute as CFString, kAXURLAttribute as CFString, "AXIsApplicationRunning" as CFString
    ] as CFArray
    private static var normalizedPathCache: [URL: String] = [:]

    /// The Dock didn't answer within the messaging timeout.
    struct Busy: Error {}

    /// Never let a busy Dock stall the main thread for the default six seconds.
    /// Setting the timeout on the system-wide element applies to every AXUIElement in this process.
    static func configureTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
    }

    static func dockApplication() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.dock" && !$0.isTerminated }
    }

    static func list(for pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        let children: [AXUIElement]? = try? value(app, childrenAttr)
        return children?.first { (try? value($0, roleAttr) as String?) == kAXListRole }
    }

    /// Reads only the attributes needed to identify each Dock tile, then fetches position, size, and badge in a
    /// single batched IPC call only for tiles matching `predicate`. The predicate gets a tile's path, which copy of
    /// the app it is (0 for the first tile with that path), and how many tiles share the path. Returns nil if `list`
    /// is no longer valid, and throws `Busy` at the first timeout instead of waiting one out for every tile.
    static func matchingAppTiles(
        in list: AXUIElement, matching predicate: (_ path: String, _ copy: Int, _ tileCount: Int) -> Bool
    ) throws -> [DockTile]? {
        guard let items: [AXUIElement] = try value(list, childrenAttr) else { return nil }
        var running: [(item: AXUIElement, path: String, copy: Int)] = []
        var tileCounts: [String: Int] = [:]
        for item in items {
            // A pinned app that isn't running has a tile too, but it can't be hidden. A tile that doesn't say
            // whether its app is running counts as running.
            guard let idValues = try multipleValues(item, identityAttrs), CFArrayGetCount(idValues) == 3,
                  (elementAt(idValues, 0) as? String) == "AXApplicationDockItem",
                  let url = elementAt(idValues, 1) as? URL,
                  (elementAt(idValues, 2) as? Bool) != false
            else { continue }
            let path = normalize(url)
            let copy = tileCounts[path, default: 0]
            tileCounts[path] = copy + 1
            running.append((item, path, copy))
        }
        var tiles: [DockTile] = []
        for (item, path, copy) in running {
            guard predicate(path, copy, tileCounts[path] ?? 1), let state = try frameAndBadge(of: item) else { continue }
            tiles.append(DockTile(element: item, path: path, copy: copy, frame: state.frame, badge: state.badge))
        }
        return tiles
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let values = try? multipleValues(element, posSizeAttrs), CFArrayGetCount(values) == 2,
              let origin = cgPoint(from: elementAt(values, 0)),
              let size = cgSize(from: elementAt(values, 1))
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    static func frameAndBadge(of element: AXUIElement) throws -> (frame: CGRect, badge: String?)? {
        guard let values = try multipleValues(element, posSizeBadgeAttrs), CFArrayGetCount(values) == 3,
              let origin = cgPoint(from: elementAt(values, 0)),
              let size = cgSize(from: elementAt(values, 1))
        else { return nil }
        return (CGRect(origin: origin, size: size), badgeString(from: elementAt(values, 2)))
    }

    static func normalize(_ url: URL) -> String {
        if let cached = normalizedPathCache[url] { return cached }
        var path = url.resolvingSymlinksInPath().path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if normalizedPathCache.count >= 512 { normalizedPathCache.removeAll(keepingCapacity: true) }
        normalizedPathCache[url] = path
        return path
    }

    private static func value<T>(_ element: AXUIElement, _ name: CFString) throws -> T? {
        var result: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name, &result)
        if error == .cannotComplete { throw Busy() }
        return error == .success ? result as? T : nil
    }

    private static func multipleValues(_ element: AXUIElement, _ attributes: CFArray) throws -> CFArray? {
        var result: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, attributes, [], &result)
        if error == .cannotComplete { throw Busy() }
        return error == .success ? result : nil
    }

    private static func elementAt(_ array: CFArray, _ index: CFIndex) -> CFTypeRef {
        Unmanaged<CFTypeRef>.fromOpaque(CFArrayGetValueAtIndex(array, index)).takeUnretainedValue()
    }

    private static func cgPoint(from ref: CFTypeRef) -> CGPoint? {
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        return AXValueGetValue(ref as! AXValue, .cgPoint, &origin) ? origin : nil
    }

    private static func cgSize(from ref: CFTypeRef) -> CGSize? {
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(ref as! AXValue, .cgSize, &size) ? size : nil
    }

    /// The notification badge text, such as "3". Nil when the tile has no badge (or returns an AXError sentinel).
    private static func badgeString(from ref: CFTypeRef) -> String? {
        guard let label = ref as? String, !label.isEmpty else { return nil }
        return label
    }
}
