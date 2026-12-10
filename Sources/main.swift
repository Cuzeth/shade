// Shade: dims the Dock icons of hidden apps, which macOS 27 stopped doing.
//
// It runs in the background with no menu bar icon and no Dock icon. Opening it again shows the settings window.
// It reads where Dock icons are through the Accessibility API and draws click-through veils over hidden apps.

import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

private let defaults = UserDefaults.standard
private let showSettingsNotification = Notification.Name("local.Shade.showSettings")

private enum Pref {
    static let enabled = "enabled"
    static let strength = "strength"
    static let launchedBefore = "launchedBefore"
}

private let defaultStrength = 0.55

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
}

enum DockAX {
    static func list() -> AXUIElement? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return nil
        }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        // Never let a busy Dock stall the main thread for the default six seconds.
        AXUIElementSetMessagingTimeout(app, 0.25)
        let children: [AXUIElement]? = value(app, kAXChildrenAttribute)
        return children?.first { (value($0, kAXRoleAttribute) as String?) == kAXListRole }
    }

    static func appTiles(in list: AXUIElement) -> [DockTile] {
        guard let items: [AXUIElement] = value(list, kAXChildrenAttribute) else { return [] }
        return items.compactMap { item in
            guard (value(item, kAXSubroleAttribute) as String?) == "AXApplicationDockItem",
                  let url: URL = value(item, kAXURLAttribute),
                  let frame = frame(of: item)
            else { return nil }
            return DockTile(element: item, path: normalize(url), frame: frame, badge: badge(of: item))
        }
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let p = axValue(element, kAXPositionAttribute), AXValueGetValue(p, .cgPoint, &origin),
              let s = axValue(element, kAXSizeAttribute), AXValueGetValue(s, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// The notification badge text, such as "3". Nil when the tile has no badge.
    static func badge(of element: AXUIElement) -> String? {
        let label: String? = value(element, "AXStatusLabel")
        return label?.isEmpty == false ? label : nil
    }

    static func normalize(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func value<T>(_ element: AXUIElement, _ name: String) -> T? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result as? T
    }

    private static func axValue(_ element: AXUIElement, _ name: String) -> AXValue? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success,
              let result, CFGetTypeID(result) == AXValueGetTypeID()
        else { return nil }
        return (result as! AXValue)
    }
}

// MARK: - Geometry

/// Where to draw the veil for one Dock tile, in Accessibility coordinates.
///
/// The Dock reports each tile's frame but not where it draws the artwork, dot, and badge inside it. A tile is the icon
/// plus 1pt on each side, plus a 12pt strip on the screen-edge side for the running dot.
struct VeilGeometry {
    let icon: CGRect
    let dot: CGRect
    let badge: CGRect?

    init(tile: CGRect, edge: DockEdge, badge label: String?) {
        let iconSize = min(tile.width, tile.height) - 2
        let art = iconSize * Calibration.artwork
        let shift: CGFloat = edge == .right ? Calibration.rightShift : 0
        let center = CGPoint(x: tile.midX + shift, y: tile.midY)
        let side = art + 2 * Calibration.overlap
        icon = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)

        let dotCenter: CGPoint
        switch edge {
        case .bottom: dotCenter = CGPoint(x: tile.midX, y: tile.maxY - Calibration.dotInset)
        case .left: dotCenter = CGPoint(x: tile.minX + Calibration.dotInset, y: tile.midY)
        case .right: dotCenter = CGPoint(x: tile.maxX - Calibration.dotInset + shift, y: tile.midY)
        }
        let dotSize = Calibration.dotVeil
        dot = CGRect(x: dotCenter.x - dotSize / 2, y: dotCenter.y - dotSize / 2, width: dotSize, height: dotSize)

        if let label {
            // The badge sits on the artwork's top-right corner. Longer labels widen it to the left.
            let d = art * 0.474 + 0.67
            let badgeCenter = CGPoint(x: center.x + art * 0.3585 + 0.68, y: center.y - art * 0.385)
            let width = Self.badgeWidth(label, height: d)
            badge = CGRect(x: badgeCenter.x + d / 2 - width, y: badgeCenter.y - d / 2, width: width, height: d)
                .insetBy(dx: -Calibration.badgeOverlap, dy: -Calibration.badgeOverlap)
        } else {
            badge = nil
        }
    }

    /// A badge is a circle until its label no longer fits, then a capsule as wide as the label plus padding.
    private static func badgeWidth(_ label: String, height d: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: d * Calibration.badgeFont, weight: .semibold)
        let text = (label as NSString).size(withAttributes: [.font: font]).width
        return max(d, text + 2 * d * Calibration.badgePadding)
    }
}

/// Measured from screenshots on macOS 27.2 with 45pt icons, Dock at the bottom: tiles are 47 x 59pt, the artwork is
/// 36pt and centered in the tile, and the ~4pt running dot is centered 6pt from the tile's bottom edge. The right-side
/// shift comes from DimHidden's measurements at 32pt.
///
/// Badge widths were measured with 52pt icons (20pt badges): "12" and "88" stay circles; "128" is 23pt, "100" 24,
/// "99+" and "New" 26, "1288" 29, "999+" 32. The Dock's label font isn't quite the system font, so the best system-font
/// fit is within about 0.85pt; the padding is set a little wide so the leftover error lands on glass, not on the badge.
enum Calibration {
    static let artwork: CGFloat = 0.80     // artwork side as a share of the icon size
    static let overlap: CGFloat = 0.25     // veil overhang past each artwork edge, to cover its anti-aliased rim
    static let badgeOverlap: CGFloat = 0.75 // veil overhang past the badge: a bright red sliver would stand out, and
                                            // the overhang lands on the artwork or on glass, where the veil barely shows
    static let badgeFont: CGFloat = 0.45    // label font size as a share of the badge's height
    static let badgePadding: CGFloat = 0.18 // space on each side of a long label, as a share of the badge's height
    static let dotInset: CGFloat = 6       // dot center from the tile's screen-edge side
    static let dotVeil: CGFloat = 5        // the dot plus 0.5pt on each side
    static let rightShift: CGFloat = 2.5   // right-side Docks draw artwork and dot this much closer to the edge
}

// MARK: - Wallpaper (glass color)

/// The veil takes the color of the Dock's glass, so a dimmed icon looks translucent, the way `showhidden` used to make
/// it, and the veil's edges blend into the glass around the icon. The glass is the wallpaper behind it, shifted:
///
/// - Dark Mode: wallpaper x 0.8 + 0.05. Fit on macOS 27.2 across 65 points between Dock icons over a magenta-to-black
///   wallpaper, within about 8/255 per channel.
/// - Light Mode: wallpaper x 0.88 + 0.12 (about 12% white), from DimHidden's measurement.
///
/// Reading the wallpaper file needs no permission, unlike reading the screen. Windows dragged behind the Dock aren't
/// accounted for.
@MainActor
final class Wallpaper {
    private struct Snapshot {
        let key: String
        let frame: CGRect  // top-left coordinates
        let width: Int
        let height: Int
        let pixels: [UInt8]  // RGBA, top row first
    }

    private let scale: CGFloat = 0.125
    private var snapshots: [Snapshot] = []
    private var dark = true

    func reload(dark: Bool) {
        self.dark = dark
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        snapshots = NSScreen.screens.compactMap { screen in
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
            let options = NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:]
            let frame = CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
                               width: screen.frame.width, height: screen.frame.height)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let key = "\(url.path)|\(modified?.timeIntervalSince1970 ?? 0)|\(options.count)|\(frame)|\(dark)"
            if let old = snapshots.first(where: { $0.key == key }) { return old }
            return render(url: url, options: options, frame: frame, key: key)
        }
    }

    func glassColor(under rect: CGRect) -> NSColor? {
        guard let s = snapshots.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) else { return nil }
        func clamp(_ v: CGFloat, _ upper: Int) -> Int { min(max(Int(v), 0), upper) }
        let x0 = clamp((rect.minX - s.frame.minX) * scale, s.width - 1)
        let x1 = clamp(((rect.maxX - s.frame.minX) * scale).rounded(.up), s.width)
        let y0 = clamp((rect.minY - s.frame.minY) * scale, s.height - 1)
        let y1 = clamp(((rect.maxY - s.frame.minY) * scale).rounded(.up), s.height)
        var r = 0, g = 0, b = 0, count = 0
        for y in y0..<max(y1, y0 + 1) {
            for x in x0..<max(x1, x0 + 1) {
                let i = (y * s.width + x) * 4
                r += Int(s.pixels[i]); g += Int(s.pixels[i + 1]); b += Int(s.pixels[i + 2])
                count += 1
            }
        }
        let n = CGFloat(count * 255)
        let (gain, lift): (CGFloat, CGFloat) = dark ? (0.8, 0.05) : (0.88, 0.12)
        func glass(_ channel: Int) -> CGFloat { min(CGFloat(channel) / n * gain + lift, 1) }
        return NSColor(srgbRed: glass(r), green: glass(g), blue: glass(b), alpha: 1)
    }

    private func render(url: URL, options: [NSWorkspace.DesktopImageOptionKey: Any], frame: CGRect, key: String) -> Snapshot? {
        let width = max(Int(frame.width * scale), 1), height = max(Int(frame.height * scale), 1)
        // Decode a small thumbnail: full-size HEIC wallpapers take seconds and hundreds of megabytes.
        let thumbOptions: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                             kCGImageSourceCreateThumbnailWithTransform: true,
                                             kCGImageSourceThumbnailMaxPixelSize: 2 * max(width, height)]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, imageIndex(in: source),
                                                              thumbOptions as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let cg = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            let canvas = CGSize(width: width, height: height)
            cg.setFillColor((options[.fillColor] as? NSColor ?? .black).cgColor)
            cg.fill(CGRect(origin: .zero, size: canvas))
            cg.interpolationQuality = .medium
            let imageSize = CGSize(width: image.width, height: image.height)
            let fit = min(canvas.width / imageSize.width, canvas.height / imageSize.height)
            let fill = max(canvas.width / imageSize.width, canvas.height / imageSize.height)
            let scaling = (options[.imageScaling] as? NSNumber).flatMap { NSImageScaling(rawValue: $0.uintValue) }
            let clips = (options[.allowClipping] as? NSNumber)?.boolValue ?? true
            if scaling == .scaleAxesIndependently {
                cg.draw(image, in: CGRect(origin: .zero, size: canvas))
            } else {
                let factor = clips ? fill : fit
                let size = CGSize(width: imageSize.width * factor, height: imageSize.height * factor)
                cg.draw(image, in: CGRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2,
                                          width: size.width, height: size.height))
            }
            return true
        }
        guard drawn else { return nil }
        // A bitmap context's first row in memory is the top of the picture, matching Accessibility coordinates.
        return Snapshot(key: key, frame: frame, width: width, height: height, pixels: pixels)
    }

    /// Wallpapers can hold a light and a dark picture. Their apple_desktop metadata says which is which: `apr` maps
    /// "l" and "d" to image indices, and time-based ones (`solar`, `h24`) carry the same map under "ap".
    private func imageIndex(in source: CGImageSource) -> Int {
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, primary, nil) else { return primary }
        for name in ["apr", "solar", "h24"] {
            guard let encoded = CGImageMetadataCopyStringValueWithPath(metadata, nil, "apple_desktop:\(name)" as CFString),
                  let data = Data(base64Encoded: encoded as String),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            let map = plist["ap"] as? [String: Any] ?? plist
            if let index = (map[dark ? "d" : "l"] as? NSNumber)?.intValue, index < CGImageSourceGetCount(source) {
                return index
            }
        }
        return primary
    }
}

// MARK: - Veil window

/// One click-through window per dimmed tile, just above the Dock.
final class VeilWindow: NSWindow {
    /// Holds the icon and badge veils. They're drawn opaque and faded together, so where the badge overlaps the
    /// artwork it isn't dimmed twice.
    private let veilLayer = CALayer()
    private let iconLayer = CALayer()
    private let badgeLayer = CALayer()
    private let dotLayer = CALayer()
    private var lastGeometry: [CGRect?] = []

    init() {
        super.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        // No .fullScreenAuxiliary: full-screen spaces hide the Dock, so veils stay off them too.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        let view = NSView()
        view.wantsLayer = true
        iconLayer.cornerCurve = .continuous
        veilLayer.allowsGroupOpacity = true
        veilLayer.addSublayer(iconLayer)
        veilLayer.addSublayer(badgeLayer)
        view.layer?.addSublayer(veilLayer)
        view.layer?.addSublayer(dotLayer)
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func apply(_ g: VeilGeometry, primaryHeight: CGFloat, iconColor: NSColor, dotColor: NSColor) {
        let union = [g.icon, g.dot, g.badge].compactMap { $0 }.reduce(CGRect.null) { $0.union($1) }
        let frame = CGRect(x: union.minX, y: primaryHeight - union.maxY, width: union.width, height: union.height)
        func local(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX - union.minX, y: union.maxY - r.maxY, width: r.width, height: r.height)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if self.frame != frame { setFrame(frame, display: false) }
        veilLayer.opacity = Float(iconColor.alphaComponent)
        iconLayer.backgroundColor = iconColor.withAlphaComponent(1).cgColor
        badgeLayer.backgroundColor = iconLayer.backgroundColor
        dotLayer.backgroundColor = dotColor.cgColor
        let geometry: [CGRect?] = [g.icon, g.dot, g.badge]
        if geometry != lastGeometry {
            lastGeometry = geometry
            veilLayer.frame = CGRect(origin: .zero, size: union.size)
            let iconFrame = local(g.icon)
            iconLayer.frame = iconFrame
            iconLayer.cornerRadius = iconFrame.width * 0.225
            dotLayer.frame = local(g.dot)
            dotLayer.cornerRadius = g.dot.width / 2
            if let badge = g.badge {
                let b = local(badge)
                badgeLayer.frame = b
                badgeLayer.cornerRadius = b.height / 2
                badgeLayer.isHidden = false
            } else {
                badgeLayer.isHidden = true
            }
        }
        CATransaction.commit()
    }
}

// MARK: - Dimmer

@MainActor
final class Dimmer: NSObject {
    var onUpdate: (() -> Void)?
    private(set) var trusted = AXIsProcessTrusted()
    private(set) var hiddenCount = 0
    private(set) var dimmedCount = 0

    private var windows: [String: VeilWindow] = [:]
    private var tiles: [DockTile] = []
    private var dockList: AXUIElement?
    private var hoverZone: CGRect = .null
    private var idleTimer: Timer?
    private var displayLink: CADisplayLink?
    private var mouseMonitor: Any?
    private var lastFullRefresh = Date.distantPast
    private var lastMovement = Date.distantPast
    private var followUntil = Date.distantPast
    private var dockObserver: AXObserver?
    private var observedDockPID: pid_t = 0
    private var pointerWasInZone = false
    private var edge = DockEdge.bottom
    private var autohide = false
    private var lightMode = false
    private let wallpaper = Wallpaper()
    private var bundleIDCache: [String: String] = [:]

    var enabled: Bool { defaults.object(forKey: Pref.enabled) as? Bool ?? true }
    var strength: Double { defaults.object(forKey: Pref.strength) as? Double ?? defaultStrength }

    func start() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didWakeNotification] {
            workspace.addObserver(self, selector: #selector(changed), name: name, object: nil)
        }
        // Launching and quitting add and remove Dock tiles, and the Dock slides the others over.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(tilesChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(changed),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(changed),
                                                            name: .init("AppleInterfaceThemeChangedNotification"), object: nil)
        refresh()
    }

    @objc private func changed() {
        // The Dock rearranges its tiles a moment after these notifications arrive.
        refresh()
        for delay in [0.15, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refresh() }
        }
    }

    @objc private func tilesChanged() {
        changed()
        followDockAnimation()
    }

    /// When a tile appears or disappears, the Dock slides the other tiles over for about 0.7 s and reports their
    /// in-between positions, so follow them frame by frame until they settle.
    fileprivate func followDockAnimation() {
        guard !tiles.isEmpty else { return }
        followUntil = Date().addingTimeInterval(1)
        startDisplayLink()
    }

    /// The Dock posts created and destroyed events for its tiles: apps launching and quitting, and also windows
    /// minimized into the Dock, which no workspace notification covers. "Created" arrives about 0.1 s before the
    /// launch notification.
    private func observeDock() {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
              dock.processIdentifier != observedDockPID else { return }
        if let old = dockObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .commonModes)
        }
        dockObserver = nil
        var observer: AXObserver?
        let created = AXObserverCreate(dock.processIdentifier, { _, _, _, refcon in
            guard let refcon else { return }
            let dimmer = Unmanaged<Dimmer>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { dimmer.followDockAnimation() }
        }, &observer)
        guard created == .success, let observer else { return }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXCreatedNotification, kAXUIElementDestroyedNotification] {
            AXObserverAddNotification(observer, app, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        dockObserver = observer
        observedDockPID = dock.processIdentifier
    }

    /// Redraws with the current strength, without re-reading the Dock.
    func restyle() { draw() }

    /// Re-reads the whole Dock and rebuilds the veils.
    func refresh() {
        trusted = AXIsProcessTrusted()
        let hidden = NSWorkspace.shared.runningApplications.filter {
            $0.isHidden && !$0.isTerminated && $0.activationPolicy == .regular
        }
        hiddenCount = hidden.count
        lastFullRefresh = Date()
        defer { onUpdate?() }

        let wanted = trusted && enabled && !hidden.isEmpty
        guard wanted, let list = DockAX.list() else {
            tiles = []
            dockList = nil
            dimmedCount = 0
            draw()
            setTracking(false)
            // Nothing to do while no app is hidden: notifications wake us. Without access, check for it each second.
            scheduleIdle(after: !trusted ? 1 : (wanted ? 0.5 : nil))
            return
        }

        observeDock()
        DockPrefs.sync()
        edge = .current
        autohide = DockPrefs.bool("autohide")
        lightMode = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .darkAqua
        wallpaper.reload(dark: !lightMode)

        let hiddenPaths = Set(hidden.compactMap { $0.bundleURL.map(DockAX.normalize) })
        let hiddenIDs = Set(hidden.compactMap(\.bundleIdentifier))
        dockList = list
        tiles = DockAX.appTiles(in: list).filter {
            hiddenPaths.contains($0.path) || bundleID(for: $0.path).map(hiddenIDs.contains) == true
        }
        dimmedCount = tiles.count
        updateHoverZone()
        draw()
        setTracking(true)
        if pointerInHoverZone() { startDisplayLink() }
        scheduleIdle(after: 0.5)
    }

    private func draw() {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let alpha = CGFloat(strength)
        let dotAlpha = min(alpha + 0.15, 1)
        // If the wallpaper can't be read (some moving wallpapers), fall back to a typical glass gray.
        let base = lightMode ? NSColor(white: 0.5, alpha: 1) : NSColor(white: 0.13, alpha: 1)
        var shown = Set<String>()
        for tile in tiles {
            let window = windows[tile.path] ?? VeilWindow()
            windows[tile.path] = window
            let g = VeilGeometry(tile: tile.frame, edge: edge, badge: tile.badge)
            let iconColor = wallpaper.glassColor(under: g.icon) ?? base
            // The dot sits on glass a few points from the icon, so sample a little around it.
            let dotColor = wallpaper.glassColor(under: g.dot.insetBy(dx: -4, dy: -4)) ?? base
            window.apply(g, primaryHeight: primaryHeight, iconColor: iconColor.withAlphaComponent(alpha),
                         dotColor: dotColor.withAlphaComponent(dotAlpha))
            if !window.isVisible { window.orderFrontRegardless() }
            shown.insert(tile.path)
        }
        for (path, window) in windows where !shown.contains(path) {
            window.orderOut(nil)
            windows[path] = nil
        }
    }

    // MARK: Following magnification, resizing, and auto-hide

    /// Where the pointer makes the Dock move: the Dock itself, extended by the magnified icon size. With auto-hide on,
    /// the whole screen edge counts, since the Dock slides in from there.
    private func updateHoverZone() {
        guard let list = dockList, let frame = DockAX.frame(of: list) else { hoverZone = .null; return }
        let magnified = DockPrefs.bool("magnification")
        let reach = magnified ? max(CGFloat(DockPrefs.double("largesize")), 64) : 16
        var zone: CGRect
        switch edge {
        case .bottom: zone = CGRect(x: frame.minX - reach, y: frame.minY - reach,
                                    width: frame.width + 2 * reach, height: frame.height + reach)
        case .left: zone = CGRect(x: frame.minX, y: frame.minY - reach,
                                  width: frame.width + reach, height: frame.height + 2 * reach)
        case .right: zone = CGRect(x: frame.minX - reach, y: frame.minY - reach,
                                   width: frame.width + reach, height: frame.height + 2 * reach)
        }
        if autohide {
            let depth = max(CGFloat(DockPrefs.double("tilesize")), 48) + reach + 32
            for s in screensTopLeft() {
                switch edge {
                case .bottom: zone = zone.union(CGRect(x: s.minX, y: s.maxY - depth, width: s.width, height: depth))
                case .left: zone = zone.union(CGRect(x: s.minX, y: s.minY, width: depth, height: s.height))
                case .right: zone = zone.union(CGRect(x: s.maxX - depth, y: s.minY, width: depth, height: s.height))
                }
            }
        }
        hoverZone = zone
    }

    private func screensTopLeft() -> [CGRect] {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSScreen.screens.map {
            CGRect(x: $0.frame.minX, y: primaryHeight - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
        }
    }

    private func pointerInHoverZone() -> Bool {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let mouse = NSEvent.mouseLocation
        return hoverZone.contains(CGPoint(x: mouse.x, y: primaryHeight - mouse.y))
    }

    /// Watches the pointer only while some app is hidden.
    private func setTracking(_ on: Bool) {
        if on, mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
                MainActor.assumeIsolated { self?.pointerMoved() }
            }
        } else if !on {
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
            pointerWasInZone = false
            stopDisplayLink()
        }
    }

    private func pointerMoved() {
        let inZone = pointerInHoverZone()
        // Leaving the zone matters too: the Dock shrinks back, or slides away with auto-hide.
        if inZone || pointerWasInZone { startDisplayLink() }
        pointerWasInZone = inZone
    }

    private func startDisplayLink() {
        lastMovement = Date()
        guard displayLink == nil, let screen = NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(displayFrame))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayFrame() {
        guard !tiles.isEmpty else { stopDisplayLink(); return }
        var moved = false
        for i in tiles.indices {
            guard let frame = DockAX.frame(of: tiles[i].element) else {
                refresh()  // the tile went away: Dock restarted or the app quit
                return
            }
            if frame != tiles[i].frame {
                tiles[i].frame = frame
                moved = true
            }
        }
        if moved {
            draw()
            lastMovement = Date()
        }
        // Tiles move in response to the pointer or to tiles coming and going, so stop once they settle. Auto-hide
        // waits before sliding away, so keep watching longer.
        let settled = Date().timeIntervalSince(lastMovement) > (autohide ? 1.5 : 0.35)
        if settled && Date() > followUntil { stopDisplayLink() }
    }

    // MARK: Idle checks

    private func scheduleIdle(after interval: TimeInterval?) {
        idleTimer?.invalidate()
        idleTimer = nil
        guard let interval else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleTick() }
        }
    }

    /// Badges, icon size, and Dock position change without notifications, so check the dimmed tiles twice a second,
    /// and re-read the whole Dock every few seconds.
    private func idleTick() {
        if !trusted || dockList == nil || Date().timeIntervalSince(lastFullRefresh) > 5 {
            refresh()
            return
        }
        var changed = false
        for i in tiles.indices {
            guard let frame = DockAX.frame(of: tiles[i].element) else { refresh(); return }
            let badge = DockAX.badge(of: tiles[i].element)
            if frame != tiles[i].frame || badge != tiles[i].badge {
                tiles[i].frame = frame
                tiles[i].badge = badge
                changed = true
            }
        }
        if changed {
            updateHoverZone()
            draw()
        }
        scheduleIdle(after: 0.5)
    }

    private func bundleID(for path: String) -> String? {
        if let cached = bundleIDCache[path] { return cached.isEmpty ? nil : cached }
        let id = Bundle(path: path)?.bundleIdentifier
        bundleIDCache[path] = id ?? ""
        return id
    }
}

// MARK: - Settings

@MainActor
final class Model: ObservableObject {
    @Published var trusted = AXIsProcessTrusted()
    @Published var hiddenCount = 0
    @Published var dimmedCount = 0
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

    /// Shows the system's Accessibility alert, which also adds Shade to the list in System Settings.
    func promptForAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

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
                            Text("Allow Accessibility access").fontWeight(.semibold)
                            Text("Shade needs it to see where your Dock icons are. Turn on Shade in Privacy & Security > Accessibility.")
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

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
