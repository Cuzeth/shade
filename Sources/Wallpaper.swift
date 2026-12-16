import AppKit
import ImageIO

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
