import AppKit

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
