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

// MARK: - Reading the Dock

struct DockTile {
    let element: AXUIElement
    let path: String
    var frame: CGRect  // Accessibility coordinates: origin at the top-left of the primary screen
    var badge: String?
    var leading = false  // the veil was last drawn ahead of `frame`, following a movement
}

@MainActor
enum DockAX {
    private static let childrenAttr = kAXChildrenAttribute as CFString
    private static let roleAttr = kAXRoleAttribute as CFString
    private static let posSizeAttrs = [kAXPositionAttribute as CFString, kAXSizeAttribute as CFString] as CFArray
    private static let posSizeBadgeAttrs = [
        kAXPositionAttribute as CFString, kAXSizeAttribute as CFString, "AXStatusLabel" as CFString
    ] as CFArray
    private static let subroleURLAttrs = [kAXSubroleAttribute as CFString, kAXURLAttribute as CFString] as CFArray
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
    /// single batched IPC call only for tiles matching `predicate`. Returns nil if `list` is no longer valid, and
    /// throws `Busy` at the first timeout instead of waiting one out for every tile.
    static func matchingAppTiles(in list: AXUIElement, matching predicate: (String) -> Bool) throws -> [DockTile]? {
        guard let items: [AXUIElement] = try value(list, childrenAttr) else { return nil }
        var tiles: [DockTile] = []
        for item in items {
            guard let idValues = try multipleValues(item, subroleURLAttrs), CFArrayGetCount(idValues) == 2,
                  (elementAt(idValues, 0) as? String) == "AXApplicationDockItem",
                  let url = elementAt(idValues, 1) as? URL
            else { continue }
            let path = normalize(url)
            guard predicate(path), let state = try frameAndBadge(of: item) else { continue }
            tiles.append(DockTile(element: item, path: path, frame: state.frame, badge: state.badge))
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
