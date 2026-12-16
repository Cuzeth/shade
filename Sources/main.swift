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
    static let darkDock = "darkDock"  // how the Dock looks, as chosen for wallpapers Shade can't read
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

// MARK: - Geometry

/// Where to draw the veil for one Dock tile, in Accessibility coordinates.
///
/// The Dock reports each tile's frame but not where it draws the artwork, dot, and badge inside it. A tile is the icon
/// plus a margin on each side, plus a strip on the screen-edge side for the running dot. Small icons (45pt and under)
/// get a 1pt margin and a 12pt strip; larger ones (51pt and up) get 2pt and 16pt. The strip tells the two apart.
struct VeilGeometry {
    let icon: CGRect
    let dot: CGRect
    let badge: CGRect?

    private struct BadgeWidthKey: Hashable {
        let label: String
        let heightTenths: Int
    }

    @MainActor private static var badgeWidthCache: [BadgeWidthKey: CGFloat] = [:]

    @MainActor
    init(tile: CGRect, edge: DockEdge, badge label: String?) {
        let strip = abs(tile.height - tile.width)
        let iconSize = min(tile.width, tile.height) - (strip > 14 ? 4 : 2)
        let art = iconSize * Calibration.artwork
        let shift: CGFloat = edge == .right ? Calibration.rightShift : 0
        // Tiles can sit at fractions of a point, but the Dock draws resting icons and dots on whole points. A fractional
        // size means the icon is mid-magnification, so follow the tile exactly.
        let resting = abs(iconSize - iconSize.rounded()) < 0.01
        func snap(_ middle: CGFloat) -> CGFloat { resting ? (middle - iconSize / 2).rounded() + iconSize / 2 : middle }
        let middle = CGPoint(x: snap(tile.midX), y: snap(tile.midY))
        let center = CGPoint(x: middle.x + shift, y: middle.y)
        let side = art + 2 * Calibration.overlap
        icon = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)

        let dotCenter: CGPoint
        switch edge {
        case .bottom: dotCenter = CGPoint(x: middle.x, y: tile.maxY - Calibration.dotInset)
        case .left: dotCenter = CGPoint(x: tile.minX + Calibration.dotInset, y: middle.y)
        case .right: dotCenter = CGPoint(x: tile.maxX - Calibration.dotInset + shift, y: middle.y)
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
    @MainActor
    private static func badgeWidth(_ label: String, height d: CGFloat) -> CGFloat {
        let key = BadgeWidthKey(label: label, heightTenths: Int((d * 10).rounded()))
        if let cached = badgeWidthCache[key] { return cached }
        let font = NSFont.systemFont(ofSize: d * Calibration.badgeFont, weight: .semibold)
        let text = (label as NSString).size(withAttributes: [.font: font]).width
        let width = max(d, text + 2 * d * Calibration.badgePadding)
        if badgeWidthCache.count >= 256 { badgeWidthCache.removeAll(keepingCapacity: true) }
        badgeWidthCache[key] = width
        return width
    }
}

/// Measured from screenshots on macOS 27.2 and 27.3 with the Dock at the bottom and icons from 32 to 70pt: the artwork
/// is centered in the tile and 0.805 of the icon size, and the ~4pt running dot is centered 6pt from the tile's bottom
/// edge. The right-side shift comes from DimHidden's measurements at 32pt.
///
/// Badge widths were measured with 52pt icons (20pt badges): "12" and "88" stay circles; "128" is 23pt, "100" 24,
/// "99+" and "New" 26, "1288" 29, "999+" 32. The Dock's label font isn't quite the system font, so the best system-font
/// fit is within about 0.85pt; the padding is set a little wide so the leftover error lands on glass, not on the badge.
enum Calibration {
    static let artwork: CGFloat = 0.805    // artwork side as a share of the icon size
    static let overlap: CGFloat = 0.3      // veil overhang past each artwork edge, to cover its anti-aliased rim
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
struct RGB: Equatable, Sendable {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
}

@MainActor
final class Wallpaper {
    private struct ScreenRequest: Sendable {
        let url: URL
        let frame: CGRect
        let dark: Bool
        let scalingRaw: UInt?
        let allowClipping: Bool
        let fillR: CGFloat
        let fillG: CGFloat
        let fillB: CGFloat
        let fillA: CGFloat
        let optionsCount: Int
    }

    private struct SnapshotKey: Equatable, Sendable {
        let path: String
        let modified: TimeInterval
        let optionsCount: Int
        let scalingRaw: UInt?
        let allowClipping: Bool
        let fillR: CGFloat
        let fillG: CGFloat
        let fillB: CGFloat
        let fillA: CGFloat
        let frame: CGRect
        let dark: Bool
    }

    private struct Snapshot: Sendable {
        let key: SnapshotKey
        let frame: CGRect  // top-left coordinates
        let width: Int
        let height: Int
        let stride: Int
        // 2D summed-area tables (width + 1) x (height + 1) for O(1) glass-color area averaging.
        let satR: [UInt32]
        let satG: [UInt32]
        let satB: [UInt32]
    }

    private final class Worker: @unchecked Sendable {
        private var cache: [Snapshot] = []

        func load(requests: [ScreenRequest], scale: CGFloat) -> [Snapshot] {
            var updated: [Snapshot] = []
            updated.reserveCapacity(requests.count)

            for req in requests {
                let modified = (try? req.url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate?.timeIntervalSince1970 ?? 0
                let key = SnapshotKey(
                    path: req.url.path, modified: modified, optionsCount: req.optionsCount,
                    scalingRaw: req.scalingRaw, allowClipping: req.allowClipping,
                    fillR: req.fillR, fillG: req.fillG, fillB: req.fillB, fillA: req.fillA,
                    frame: req.frame, dark: req.dark
                )
                if let old = cache.first(where: { $0.key == key }) {
                    updated.append(old)
                } else if let rendered = Wallpaper.render(request: req, key: key, scale: scale) {
                    updated.append(rendered)
                }
            }
            cache = updated
            return updated
        }

        func clear() { cache.removeAll() }
    }

    nonisolated private static let scale: CGFloat = 0.125
    private static let decodeQueue = DispatchQueue(label: "local.Shade.wallpaper", qos: .userInitiated)
    private let worker = Worker()
    private var snapshots: [Snapshot] = []
    private(set) var dark = true
    /// True when some screen's picture can't be read: macOS keeps pictures set from Photos private to Photos, and some
    /// moving wallpapers have no picture.
    private(set) var unreadable = false
    private var generation: UInt64 = 0

    func reload(dark: Bool, onChange: @escaping @MainActor () -> Void) {
        self.dark = dark
        let screens = NSScreen.screens
        let primaryHeight = screens.first?.frame.height ?? 0
        let requests: [ScreenRequest] = screens.compactMap { screen in
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
            let options = NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:]
            let frame = CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
                               width: screen.frame.width, height: screen.frame.height)
            let scalingRaw = (options[.imageScaling] as? NSNumber)?.uintValue
            let allowClipping = (options[.allowClipping] as? NSNumber)?.boolValue ?? true
            let fill = (options[.fillColor] as? NSColor)?.usingColorSpace(.sRGB)
            return ScreenRequest(
                url: url, frame: frame, dark: dark, scalingRaw: scalingRaw, allowClipping: allowClipping,
                fillR: fill?.redComponent ?? 0, fillG: fill?.greenComponent ?? 0,
                fillB: fill?.blueComponent ?? 0, fillA: fill?.alphaComponent ?? 1,
                optionsCount: options.count
            )
        }

        generation &+= 1
        let gen = generation
        let worker = self.worker
        if requests.isEmpty {
            Self.decodeQueue.async { worker.clear() }
            if !snapshots.isEmpty || unreadable == screens.isEmpty {
                snapshots = []
                unreadable = !screens.isEmpty
                onChange()
            }
            return
        }

        let screenCount = screens.count
        Self.decodeQueue.async { [weak self] in
            let loaded = worker.load(requests: requests, scale: Self.scale)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Compare with what's in use, not the worker's cache: a superseded load fills that cache too.
                    guard let self, self.generation == gen else { return }
                    let unreadable = loaded.count < screenCount
                    guard unreadable != self.unreadable || loaded.map(\.key) != self.snapshots.map(\.key) else { return }
                    self.unreadable = unreadable
                    self.snapshots = loaded
                    onChange()
                }
            }
        }
    }

    func glassColor(under rect: CGRect) -> RGB? {
        guard let s = snapshots.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) else { return nil }
        func clamp(_ v: CGFloat, _ upper: Int) -> Int { min(max(Int(v), 0), upper) }
        let x0 = clamp((rect.minX - s.frame.minX) * Self.scale, s.width - 1)
        let x1 = max(clamp(((rect.maxX - s.frame.minX) * Self.scale).rounded(.up), s.width), x0 + 1)
        let y0 = clamp((rect.minY - s.frame.minY) * Self.scale, s.height - 1)
        let y1 = max(clamp(((rect.maxY - s.frame.minY) * Self.scale).rounded(.up), s.height), y0 + 1)

        let a = y0 * s.stride + x0
        let b = y0 * s.stride + x1
        let c = y1 * s.stride + x0
        let d = y1 * s.stride + x1
        let r = Int(s.satR[d]) - Int(s.satR[b]) - Int(s.satR[c]) + Int(s.satR[a])
        let g = Int(s.satG[d]) - Int(s.satG[b]) - Int(s.satG[c]) + Int(s.satG[a])
        let bl = Int(s.satB[d]) - Int(s.satB[b]) - Int(s.satB[c]) + Int(s.satB[a])

        let n = CGFloat((x1 - x0) * (y1 - y0) * 255)
        let (gain, lift): (CGFloat, CGFloat) = dark ? (0.8, 0.05) : (0.88, 0.12)
        func glass(_ channel: Int) -> CGFloat { min(CGFloat(channel) / n * gain + lift, 1) }
        return RGB(r: glass(r), g: glass(g), b: glass(bl))
    }

    private nonisolated static func render(request req: ScreenRequest, key: SnapshotKey, scale: CGFloat) -> Snapshot? {
        let width = max(Int(req.frame.width * scale), 1), height = max(Int(req.frame.height * scale), 1)
        // Decode a small thumbnail: full-size HEIC wallpapers take seconds and hundreds of megabytes.
        let thumbOptions: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                             kCGImageSourceCreateThumbnailWithTransform: true,
                                             kCGImageSourceThumbnailMaxPixelSize: 2 * max(width, height)]
        guard let source = CGImageSourceCreateWithURL(req.url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, imageIndex(in: source, dark: req.dark),
                                                              thumbOptions as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let cg = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            let canvas = CGSize(width: width, height: height)
            if let fillColor = CGColor(colorSpace: space, components: [req.fillR, req.fillG, req.fillB, req.fillA]) {
                cg.setFillColor(fillColor)
            }
            cg.fill(CGRect(origin: .zero, size: canvas))
            cg.interpolationQuality = .medium
            let imageSize = CGSize(width: image.width, height: image.height)
            let fit = min(canvas.width / imageSize.width, canvas.height / imageSize.height)
            let fill = max(canvas.width / imageSize.width, canvas.height / imageSize.height)
            let scaling = req.scalingRaw.flatMap(NSImageScaling.init(rawValue:))
            if scaling == .scaleAxesIndependently {
                cg.draw(image, in: CGRect(origin: .zero, size: canvas))
            } else {
                let factor = req.allowClipping ? fill : fit
                let size = CGSize(width: imageSize.width * factor, height: imageSize.height * factor)
                cg.draw(image, in: CGRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2,
                                          width: size.width, height: size.height))
            }
            return true
        }
        guard drawn else { return nil }

        // A bitmap context's first row in memory is the top of the picture, matching Accessibility coordinates.
        let stride = width + 1
        let tableCount = stride * (height + 1)
        var satR = [UInt32](repeating: 0, count: tableCount)
        var satG = [UInt32](repeating: 0, count: tableCount)
        var satB = [UInt32](repeating: 0, count: tableCount)
        pixels.withUnsafeBufferPointer { px in
            for y in 0..<height {
                var rowR: UInt32 = 0, rowG: UInt32 = 0, rowB: UInt32 = 0
                let dstRow = (y + 1) * stride
                let prevRow = y * stride
                let pixRow = y * width * 4
                for x in 0..<width {
                    let i = pixRow + x * 4
                    rowR &+= UInt32(px[i])
                    rowG &+= UInt32(px[i + 1])
                    rowB &+= UInt32(px[i + 2])
                    satR[dstRow + x + 1] = satR[prevRow + x + 1] &+ rowR
                    satG[dstRow + x + 1] = satG[prevRow + x + 1] &+ rowG
                    satB[dstRow + x + 1] = satB[prevRow + x + 1] &+ rowB
                }
            }
        }
        return Snapshot(key: key, frame: req.frame, width: width, height: height, stride: stride,
                        satR: satR, satG: satG, satB: satB)
    }

    /// Wallpapers can hold a light and a dark picture. Their apple_desktop metadata says which is which: `apr` maps
    /// "l" and "d" to image indices, and time-based ones (`solar`, `h24`) carry the same map under "ap".
    private nonisolated static func imageIndex(in source: CGImageSource, dark: Bool) -> Int {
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
    /// Holds the icon and badge veils. When a badge is present, both are drawn opaque and faded together via group
    /// opacity so the overlap isn't dimmed twice; without a badge, group opacity is off to avoid an offscreen pass.
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let veilLayer = CALayer()
    private let iconLayer = CALayer()
    private let badgeLayer = CALayer()
    private let dotLayer = CALayer()
    private var lastIconLocal: CGRect = .null
    private var lastDotLocal: CGRect = .null
    private var lastBadgeLocal: CGRect?
    private var lastHasBadge = false
    private var lastIconRGB: RGB?
    private var lastIconAlpha: CGFloat = -1
    private var lastDotRGB: RGB?
    private var lastDotAlpha: CGFloat = -1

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
        veilLayer.allowsGroupOpacity = false
        badgeLayer.isHidden = true
        veilLayer.addSublayer(iconLayer)
        veilLayer.addSublayer(badgeLayer)
        view.layer?.addSublayer(veilLayer)
        view.layer?.addSublayer(dotLayer)
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func apply(_ g: VeilGeometry, primaryHeight: CGFloat, iconRGB: RGB, iconAlpha: CGFloat, dotRGB: RGB, dotAlpha: CGFloat) {
        var union = g.icon.union(g.dot)
        if let badge = g.badge { union = union.union(badge) }
        // AppKit rounds window frames out to whole points. Round first, so the veils keep their exact place inside.
        union = union.integral
        let frame = CGRect(x: union.minX, y: primaryHeight - union.maxY, width: union.width, height: union.height)
        let iconLocal = CGRect(x: g.icon.minX - union.minX, y: union.maxY - g.icon.maxY, width: g.icon.width, height: g.icon.height)
        let dotLocal = CGRect(x: g.dot.minX - union.minX, y: union.maxY - g.dot.maxY, width: g.dot.width, height: g.dot.height)
        let badgeLocal = g.badge.map {
            CGRect(x: $0.minX - union.minX, y: union.maxY - $0.maxY, width: $0.width, height: $0.height)
        }
        let hasBadge = badgeLocal != nil

        let frameChanged = frame != self.frame  // AppKit can move the window when displays change
        let geomChanged = iconLocal != lastIconLocal || dotLocal != lastDotLocal || badgeLocal != lastBadgeLocal
        let iconColorChanged = iconRGB != lastIconRGB || iconAlpha != lastIconAlpha || hasBadge != lastHasBadge
        let dotColorChanged = dotRGB != lastDotRGB || dotAlpha != lastDotAlpha
        guard frameChanged || geomChanged || iconColorChanged || dotColorChanged else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if frameChanged {
            setFrame(frame, display: false)
        }
        if iconColorChanged {
            if hasBadge {
                veilLayer.allowsGroupOpacity = true
                veilLayer.opacity = Float(iconAlpha)
                let cg = Self.cgColor(iconRGB, alpha: 1)
                iconLayer.backgroundColor = cg
                badgeLayer.backgroundColor = cg
            } else {
                veilLayer.allowsGroupOpacity = false
                veilLayer.opacity = 1
                iconLayer.backgroundColor = Self.cgColor(iconRGB, alpha: iconAlpha)
            }
            lastIconRGB = iconRGB
            lastIconAlpha = iconAlpha
            lastHasBadge = hasBadge
        }
        if dotColorChanged {
            dotLayer.backgroundColor = Self.cgColor(dotRGB, alpha: dotAlpha)
            lastDotRGB = dotRGB
            lastDotAlpha = dotAlpha
        }
        if geomChanged {
            veilLayer.frame = CGRect(origin: .zero, size: union.size)
            iconLayer.frame = iconLocal
            iconLayer.cornerRadius = iconLocal.width * 0.225
            dotLayer.frame = dotLocal
            dotLayer.cornerRadius = g.dot.width / 2
            if let b = badgeLocal {
                badgeLayer.frame = b
                badgeLayer.cornerRadius = b.height / 2
                badgeLayer.isHidden = false
            } else {
                badgeLayer.isHidden = true
            }
            lastIconLocal = iconLocal
            lastDotLocal = dotLocal
            lastBadgeLocal = badgeLocal
        }
        CATransaction.commit()
    }

    /// Updates only dimming strength without recomputing geometry or sampling the wallpaper.
    func applyOpacity(iconAlpha: CGFloat, dotAlpha: CGFloat) {
        guard let iconRGB = lastIconRGB, let dotRGB = lastDotRGB else { return }
        let iconChanged = iconAlpha != lastIconAlpha
        let dotChanged = dotAlpha != lastDotAlpha
        guard iconChanged || dotChanged else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if iconChanged {
            if lastHasBadge {
                veilLayer.opacity = Float(iconAlpha)
            } else {
                iconLayer.backgroundColor = Self.cgColor(iconRGB, alpha: iconAlpha)
            }
            lastIconAlpha = iconAlpha
        }
        if dotChanged {
            dotLayer.backgroundColor = Self.cgColor(dotRGB, alpha: dotAlpha)
            lastDotAlpha = dotAlpha
        }
        CATransaction.commit()
    }

    private static func cgColor(_ rgb: RGB, alpha: CGFloat) -> CGColor? {
        CGColor(colorSpace: srgb, components: [rgb.r, rgb.g, rgb.b, alpha])
    }
}

// MARK: - Dimmer

@MainActor
final class Dimmer: NSObject {
    var onUpdate: (() -> Void)?
    private(set) var trusted = AXIsProcessTrusted()
    private(set) var hiddenCount = 0
    private(set) var dimmedCount = 0

    private static let maxPooledWindows = 8
    private var windows: [String: VeilWindow] = [:]
    private var windowPool: [VeilWindow] = []
    private var tiles: [DockTile] = []
    private var dockApp: NSRunningApplication?
    private var dockList: AXUIElement?
    private var hoverZoneAppKit: CGRect = .null
    private var primaryHeight: CGFloat = 0
    private var screenCount = 0
    private var idleTimer: Timer?
    private var displayLink: CADisplayLink?
    private var mouseMonitor: Any?
    private var pendingRefreshes: [DispatchWorkItem] = []
    private var lastFullRefresh: TimeInterval = -.infinity
    private var lastMovement: TimeInterval = -.infinity
    private var lastDisplayFrame: TimeInterval = -.infinity
    private var followUntil: TimeInterval = -.infinity
    private var lastHiddenPIDs: Set<pid_t> = []
    private var dockObserver: AXObserver?
    private var observedDockPID: pid_t = 0
    private var pointerWasInZone = false
    private var edge = DockEdge.bottom
    private var autohide = false
    private var magnification = false
    private var lightMode = false
    private var wallpaperNeedsReload = true
    private let wallpaper = Wallpaper()
    private var bundleIDCache: [String: String] = [:]

    var enabled: Bool { defaults.object(forKey: Pref.enabled) as? Bool ?? true }
    var strength: Double { defaults.object(forKey: Pref.strength) as? Double ?? defaultStrength }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() {
        DockAX.configureTimeout()
        updateScreenMetrics()

        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            workspace.addObserver(self, selector: #selector(hiddenStateChanged), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(applicationActivated),
                              name: NSWorkspace.didActivateApplicationNotification, object: nil)
        // Launching and quitting add and remove Dock tiles, and the Dock slides the others over.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(tilesChanged), name: name, object: nil)
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
            workspace.addObserver(self, selector: #selector(environmentChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(environmentChanged),
                                                            name: .init("AppleInterfaceThemeChangedNotification"), object: nil)
        // Load the wallpaper even if nothing is hidden yet, so the first veil has its color ready.
        updateLightMode()
        loadWallpaper()
        refresh(reloadWallpaper: true)
    }

    private func cancelPendingRefreshes() {
        for item in pendingRefreshes { item.cancel() }
        pendingRefreshes.removeAll(keepingCapacity: true)
    }

    private func scheduleDelayedRefreshes(_ delays: [TimeInterval]) {
        cancelPendingRefreshes()
        for delay in delays {
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.refresh(reloadWallpaper: true) }
            }
            pendingRefreshes.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    @objc private func hiddenStateChanged() {
        refresh(reloadWallpaper: false)
    }

    /// App switches fire constantly; only refresh if accessibility trust is still pending or hidden apps changed.
    @objc private func applicationActivated() {
        var currentPIDs = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications where app.isHidden && !app.isTerminated && app.activationPolicy == .regular {
            currentPIDs.insert(app.processIdentifier)
        }
        guard !trusted || currentPIDs != lastHiddenPIDs else { return }
        refresh(reloadWallpaper: false)
    }

    @objc private func environmentChanged() {
        updateScreenMetrics()
        wallpaperNeedsReload = true
        refresh(reloadWallpaper: true)
        scheduleDelayedRefreshes([0.15, 0.6])
    }

    @objc private func tilesChanged() {
        refresh(reloadWallpaper: false)
        // The Dock rearranges its tiles a moment after launch/quit notifications arrive.
        scheduleDelayedRefreshes([0.15, 0.6])
        followDockAnimation()
    }

    /// When a tile appears or disappears, the Dock slides the other tiles over for about 0.7 s and reports their
    /// in-between positions, so follow them frame by frame until they settle.
    fileprivate func followDockAnimation() {
        guard !tiles.isEmpty else { return }
        followUntil = now() + 1
        startDisplayLink()
    }

    /// The Dock posts created and destroyed events for its tiles: apps launching and quitting, and also windows
    /// minimized into the Dock, which no workspace notification covers. "Created" arrives about 0.1 s before the
    /// launch notification.
    private func observeDock(_ dock: NSRunningApplication) {
        guard dock.processIdentifier != observedDockPID else { return }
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

    /// Redraws with the current strength, without re-reading the Dock or recomputing geometry.
    func restyle() {
        let alpha = CGFloat(strength)
        let dotAlpha = min(alpha + 0.15, 1)
        for window in windows.values {
            window.applyOpacity(iconAlpha: alpha, dotAlpha: dotAlpha)
        }
    }

    /// Re-reads the Dock and updates the veils.
    func refresh(reloadWallpaper: Bool = false) {
        trusted = AXIsProcessTrusted()
        let hidden = NSWorkspace.shared.runningApplications.filter {
            $0.isHidden && !$0.isTerminated && $0.activationPolicy == .regular
        }
        lastHiddenPIDs = Set(hidden.map(\.processIdentifier))
        hiddenCount = hidden.count
        lastFullRefresh = now()
        defer { onUpdate?() }

        let wanted = trusted && enabled && !hidden.isEmpty
        guard wanted else {
            clearDimming(scheduleAfter: !trusted ? 1 : nil)
            if !enabled { windowPool.removeAll() }
            return
        }

        if dockApp == nil || dockApp?.isTerminated == true {
            dockApp = DockAX.dockApplication()
            dockList = nil
        }
        guard let dock = dockApp else {
            clearDimming(scheduleAfter: 0.5)
            return
        }
        if dockList == nil {
            dockList = DockAX.list(for: dock.processIdentifier)
        }
        guard var list = dockList else {
            clearDimming(scheduleAfter: 0.5)
            return
        }

        observeDock(dock)
        DockPrefs.sync()
        edge = .current
        autohide = DockPrefs.bool("autohide")
        magnification = DockPrefs.bool("magnification")
        updateLightMode()
        updateScreenMetrics()

        // Wallpaper changes post no notification, so also reload when dimming starts again after a break.
        if reloadWallpaper || wallpaperNeedsReload || tiles.isEmpty || wallpaper.dark == lightMode {
            loadWallpaper()
        }

        let hiddenPaths = Set(hidden.compactMap { $0.bundleURL.map(DockAX.normalize) })
        let hiddenIDs = Set(hidden.compactMap(\.bundleIdentifier))
        let matches: (String) -> Bool = { [self] path in
            hiddenPaths.contains(path) || bundleID(for: path).map(hiddenIDs.contains) == true
        }

        var matched: [DockTile]?
        do {
            matched = try DockAX.matchingAppTiles(in: list, matching: matches)
        } catch {
            // The Dock is busy: keep the veils of apps that are still hidden, and re-read the Dock on the next tick.
            tiles.removeAll { !matches($0.path) }
            dimmedCount = tiles.count
            drawAll()
            stopDisplayLink()
            lastFullRefresh = -.infinity
            scheduleIdle(after: 0.5)
            return
        }
        if matched == nil {
            // The cached Dock list went stale (for example, Dock restarted); re-acquire once.
            dockApp = DockAX.dockApplication()
            if let freshDock = dockApp, let freshList = DockAX.list(for: freshDock.processIdentifier) {
                observeDock(freshDock)
                list = freshList
                dockList = freshList
                matched = try? DockAX.matchingAppTiles(in: freshList, matching: matches)
            } else {
                dockList = nil
            }
        }
        guard let matched else {
            clearDimming(scheduleAfter: 0.5)
            return
        }

        tiles = matched
        dimmedCount = tiles.count
        updateHoverZone()
        drawAll()
        let hasTiles = !tiles.isEmpty
        setTracking(hasTiles)
        if hasTiles && hoverZoneAppKit.contains(NSEvent.mouseLocation) && canMoveOnHover() {
            startDisplayLink()
        }
        scheduleIdle(after: 0.5)
    }

    private func updateLightMode() {
        lightMode = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .darkAqua
    }

    private func loadWallpaper() {
        wallpaperNeedsReload = false
        wallpaper.reload(dark: !lightMode) { [weak self] in
            self?.recolor()
            self?.onUpdate?()
        }
    }

    /// Looks at the wallpaper again even if no app is hidden, so the settings window knows whether it can be read.
    func checkWallpaper() {
        updateLightMode()
        loadWallpaper()
        onUpdate?()
    }

    var wallpaperUnreadable: Bool { wallpaper.unreadable }

    /// How the Dock looks when the wallpaper can't be read: your choice, or else a guess from Light or Dark Mode.
    var darkDock: Bool { defaults.object(forKey: Pref.darkDock) as? Bool ?? !lightMode }

    private func clearDimming(scheduleAfter interval: TimeInterval?) {
        tiles = []
        dockList = nil
        dimmedCount = 0
        drawAll()
        setTracking(false)
        scheduleIdle(after: interval)
    }

    private func fallbackBaseRGB() -> RGB {
        // If the wallpaper can't be read, fall back to a typical glass gray.
        darkDock ? RGB(r: 0.13, g: 0.13, b: 0.13) : RGB(r: 0.5, g: 0.5, b: 0.5)
    }

    private func drawTile(_ tile: DockTile, alpha: CGFloat, dotAlpha: CGFloat, base: RGB) {
        let window: VeilWindow
        if let existing = windows[tile.path] {
            window = existing
        } else {
            window = windowPool.popLast() ?? VeilWindow()
            windows[tile.path] = window
        }
        let g = VeilGeometry(tile: tile.frame, edge: edge, badge: tile.badge)
        let iconRGB = wallpaper.glassColor(under: g.icon) ?? base
        // The dot sits on glass a few points from the icon, so sample a little around it.
        let dotRGB = wallpaper.glassColor(under: g.dot.insetBy(dx: -4, dy: -4)) ?? base
        window.apply(g, primaryHeight: primaryHeight, iconRGB: iconRGB, iconAlpha: alpha, dotRGB: dotRGB, dotAlpha: dotAlpha)
        if !window.isVisible { window.orderFrontRegardless() }
    }

    private func drawAll() {
        let alpha = CGFloat(strength)
        let dotAlpha = min(alpha + 0.15, 1)
        let base = fallbackBaseRGB()
        var shown = Set<String>(minimumCapacity: tiles.count)
        for tile in tiles {
            drawTile(tile, alpha: alpha, dotAlpha: dotAlpha, base: base)
            shown.insert(tile.path)
        }
        for (path, window) in windows where !shown.contains(path) {
            window.orderOut(nil)
            windows[path] = nil
            if windowPool.count < Self.maxPooledWindows { windowPool.append(window) }
        }
    }

    func recolor() {
        guard !tiles.isEmpty else { return }
        let alpha = CGFloat(strength)
        let dotAlpha = min(alpha + 0.15, 1)
        let base = fallbackBaseRGB()
        for tile in tiles {
            drawTile(tile, alpha: alpha, dotAlpha: dotAlpha, base: base)
        }
    }

    // MARK: Following magnification, resizing, and auto-hide

    private func updateScreenMetrics() {
        let screens = NSScreen.screens
        primaryHeight = screens.first?.frame.height ?? 0
        screenCount = screens.count
    }

    /// Where the pointer makes the Dock move: the Dock itself, extended by the magnified icon size. With auto-hide on,
    /// the whole screen edge counts, since the Dock slides in from there.
    private func updateHoverZone() {
        guard let list = dockList, let frame = DockAX.frame(of: list) else { hoverZoneAppKit = .null; return }
        let reach = magnification ? max(CGFloat(DockPrefs.double("largesize")), 64) : 16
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
        hoverZoneAppKit = CGRect(x: zone.minX, y: primaryHeight - zone.maxY, width: zone.width, height: zone.height)
    }

    private func screensTopLeft() -> [CGRect] {
        NSScreen.screens.map {
            CGRect(x: $0.frame.minX, y: primaryHeight - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
        }
    }

    private func canMoveOnHover() -> Bool {
        // Holding Control-Shift magnifies the Dock temporarily, even with magnification off.
        magnification || autohide || screenCount > 1 || NSEvent.modifierFlags.isSuperset(of: [.control, .shift])
    }

    /// Watches the pointer only while some app is hidden and visible in the Dock.
    private func setTracking(_ on: Bool) {
        if on, mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .flagsChanged]) { [weak self] event in
                MainActor.assumeIsolated { self?.pointerMoved(event) }
            }
        } else if !on {
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
            pointerWasInZone = false
            stopDisplayLink()
        }
    }

    private func pointerMoved(_ event: NSEvent) {
        let inZone = hoverZoneAppKit.contains(NSEvent.mouseLocation)
        if inZone && !pointerWasInZone {
            // Re-check Dock prefs once on zone entry so a fresh magnification/auto-hide toggle takes effect immediately.
            DockPrefs.sync()
            magnification = DockPrefs.bool("magnification")
            autohide = DockPrefs.bool("autohide")
        }
        // Only wake the display link when hovering can actually move tiles (magnification, auto-hide, multi-display
        // Dock switching, dragging the Dock divider/icons, or pressing or releasing the Control-Shift magnification
        // shortcut). Leaving the zone still settles active animations.
        let hoverCanMove = canMoveOnHover()
        if (inZone && (hoverCanMove || event.type == .leftMouseDragged || event.type == .flagsChanged)) ||
           (pointerWasInZone && !inZone && (hoverCanMove || displayLink != nil)) {
            startDisplayLink()
        }
        pointerWasInZone = inZone
    }

    private func startDisplayLink() {
        lastMovement = now()
        guard displayLink == nil, let screen = NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(displayFrame))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// The Dock's answer is where it drew a tile one refresh ago, so a veil drawn there trails a moving icon. This
    /// carries the tile's last movement one refresh further. Jumps aren't movement, so they're left alone.
    private static func aimAhead(from last: CGRect, to frame: CGRect, by lead: CGFloat) -> CGRect {
        let dx = frame.minX - last.minX, dy = frame.minY - last.minY
        let dw = frame.width - last.width, dh = frame.height - last.height
        guard max(abs(dx), abs(dy), abs(dw), abs(dh)) <= 24 else { return frame }
        return CGRect(x: frame.minX + dx * lead, y: frame.minY + dy * lead,
                      width: frame.width + dw * lead, height: frame.height + dh * lead)
    }

    @objc private func displayFrame(_ link: CADisplayLink) {
        guard !tiles.isEmpty else { stopDisplayLink(); return }
        // One refresh, as a share of the time since the last reading: 1 unless a refresh was missed or the link just started.
        let lead = min((link.targetTimestamp - link.timestamp) / max(link.timestamp - lastDisplayFrame, 0.001), 1)
        lastDisplayFrame = link.timestamp
        let alpha = CGFloat(strength)
        let dotAlpha = min(alpha + 0.15, 1)
        let base = fallbackBaseRGB()
        var moved = false
        for i in tiles.indices {
            guard let frame = DockAX.frame(of: tiles[i].element) else {
                refresh()  // the tile went away: Dock restarted or the app quit
                return
            }
            let changed = frame != tiles[i].frame
            // A tile that just stopped needs one more drawing, to bring its veil back from where it was aimed.
            guard changed || tiles[i].leading else { continue }
            var aimed = tiles[i]
            aimed.frame = Self.aimAhead(from: tiles[i].frame, to: frame, by: lead)
            drawTile(aimed, alpha: alpha, dotAlpha: dotAlpha, base: base)
            tiles[i].frame = frame
            tiles[i].leading = changed
            if changed { moved = true }
        }
        let currentTime = now()
        if moved { lastMovement = currentTime }
        // Tiles move in response to the pointer or to tiles coming and going, so stop once they settle. Auto-hide
        // waits before sliding away, so keep watching longer.
        let settled = currentTime - lastMovement > (autohide ? 1.5 : 0.35)
        if settled && currentTime > followUntil { stopDisplayLink() }
    }

    // MARK: Idle checks

    private func scheduleIdle(after interval: TimeInterval?) {
        idleTimer?.invalidate()
        idleTimer = nil
        guard let interval else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleTick() }
        }
        timer.tolerance = interval * 0.25
        idleTimer = timer
    }

    /// Badges, icon size, and Dock position change without notifications, so check the dimmed tiles twice a second,
    /// and re-read the whole Dock every few seconds.
    private func idleTick() {
        if !trusted || dockList == nil || now() - lastFullRefresh > 5 {
            refresh(reloadWallpaper: true)
            return
        }
        let alpha = CGFloat(strength)
        let dotAlpha = min(alpha + 0.15, 1)
        let base = fallbackBaseRGB()
        var anyFrameChanged = false
        for i in tiles.indices {
            guard let state = try? DockAX.frameAndBadge(of: tiles[i].element) else { refresh(); return }
            let frameChanged = state.frame != tiles[i].frame
            if frameChanged || state.badge != tiles[i].badge {
                tiles[i].frame = state.frame
                tiles[i].badge = state.badge
                drawTile(tiles[i], alpha: alpha, dotAlpha: dotAlpha, base: base)
                if frameChanged { anyFrameChanged = true }
            }
        }
        if anyFrameChanged { updateHoverZone() }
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

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
