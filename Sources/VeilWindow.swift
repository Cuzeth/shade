import AppKit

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
