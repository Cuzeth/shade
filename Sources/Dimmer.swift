import AppKit
import ApplicationServices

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
