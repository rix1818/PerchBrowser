import AppKit

// MARK: - Floating window

/// Detached browser window. A PLAIN titled+resizable `NSWindow` (not `NSPanel`, no title-less /
/// fullSizeContentView tricks: those broke edge/corner resizing).
///
/// Edge/corner resizing is handled in `sendEvent(_:)`, i.e. BEFORE AppKit hit-tests the views. A full-bleed
/// `WKWebView` (or the title bar / frame view) would otherwise take the click, so hit-test based approaches
/// never see it. Intercepting at the window level is independent of what is under the pointer.
///
/// The window uses a plain `contentView` (NOT `contentViewController`) and the hosted content must not carry
/// a `preferredContentSize`: AppKit turns that into size constraints that lock the window to one size.
final class FloatingWindow: NSWindow {
    /// Width of the grab band along each edge/corner, in points.
    private let edgeGrip: CGFloat = 6

    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1 << 0)
        static let right = Edges(rawValue: 1 << 1)
        static let top = Edges(rawValue: 1 << 2)
        static let bottom = Edges(rawValue: 1 << 3)
    }

    private let content: BrowserContentViewController
    private let container = NSView(frame: NSRect(origin: .zero, size: Config.popoverSize))
    private var settleTimer: Timer?
    private var isSnapping = false
    private var movedByMouse = false

    init(content: BrowserContentViewController) {
        self.content = content
        super.init(contentRect: NSRect(origin: .zero, size: Config.popoverSize),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered,
                   defer: true)
        isReleasedWhenClosed = false
        isMovableByWindowBackground = false
        title = "PerchBrowser"
        acceptsMouseMovedEvents = true          // needed to show resize cursors over the edges
        collectionBehavior = [.moveToActiveSpace]

        container.autoresizingMask = [.width, .height]
        contentView = container
        adoptContentView()

        // Explicit limits so nothing derived from Auto Layout can pin the window to a fixed size.
        minSize = Config.floatingMinSize
        maxSize = NSSize(width: 10_000, height: 10_000)
        setContentSize(Config.popoverSize)

        NotificationCenter.default.addObserver(self, selector: #selector(frameDidChange),
                                               name: NSWindow.didMoveNotification, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(frameDidChange),
                                               name: NSWindow.didResizeNotification, object: self)
    }

    deinit {
        settleTimer?.invalidate()
    }

    /// Pins the shared content view to the window's edges.
    private func adoptContentView() {
        content.preferredContentSize = .zero
        let view = content.view
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    /// Releases the shared content controller so it can be re-hosted (popover) without a reload.
    func relinquishContent() {
        if settleTimer != nil { // a move/resize that has not been saved yet
            settleTimer?.invalidate()
            settleTimer = nil
            if Settings.shared.rememberFrame { Settings.shared.floatingFrame = frame }
        }
        content.view.removeFromSuperview() // also drops the pinning constraints
        content.view.translatesAutoresizingMaskIntoConstraints = true // the state NSPopover expects
        contentView = NSView()
    }

    // MARK: Edge / corner resizing

    /// Maps a point in WINDOW coordinates to the edges it touches (empty if it is in the interior).
    private func resizeEdges(at p: NSPoint) -> Edges {
        let bounds = NSRect(origin: .zero, size: frame.size)
        guard styleMask.contains(.resizable), bounds.contains(p) else { return [] }
        var e: Edges = []
        if p.x <= edgeGrip { e.insert(.left) }
        if p.x >= bounds.maxX - edgeGrip { e.insert(.right) }
        if p.y <= edgeGrip { e.insert(.bottom) }
        if p.y >= bounds.maxY - edgeGrip { e.insert(.top) }
        return e
    }

    private func cursor(for e: Edges) -> NSCursor? {
        switch (e.contains(.left), e.contains(.right), e.contains(.top), e.contains(.bottom)) {
        case (true, _, true, _): return .frameResize(position: .topLeft, directions: .all)
        case (_, true, true, _): return .frameResize(position: .topRight, directions: .all)
        case (true, _, _, true): return .frameResize(position: .bottomLeft, directions: .all)
        case (_, true, _, true): return .frameResize(position: .bottomRight, directions: .all)
        case (true, _, _, _): return .frameResize(position: .left, directions: .all)
        case (_, true, _, _): return .frameResize(position: .right, directions: .all)
        case (_, _, true, _): return .frameResize(position: .top, directions: .all)
        case (_, _, _, true): return .frameResize(position: .bottom, directions: .all)
        default: return nil
        }
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let edges = resizeEdges(at: event.locationInWindow)
            if !edges.isEmpty {
                runResizeLoop(edges: edges)
                return                       // consumed: never reaches the web view or window-move logic
            }
        case .mouseMoved:
            if let c = cursor(for: resizeEdges(at: event.locationInWindow)) {
                // Swallow the move so the web view can't (asynchronously) overwrite our cursor → no flicker.
                c.set()
                return
            }
        default:
            break
        }
        super.sendEvent(event)
    }

    /// Modal tracking loop driven by ABSOLUTE screen mouse position (`NSEvent.mouseLocation`), not by
    /// `deltaX/deltaY` (raw device deltas that read ~0). The edge opposite the grabbed one stays fixed.
    private func runResizeLoop(edges: Edges) {
        let startMouse = NSEvent.mouseLocation
        let startFrame = frame
        let minSize = self.minSize
        let maxSize = self.maxSize

        while let next = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                         until: .distantFuture,
                                         inMode: .eventTracking,
                                         dequeue: true) {
            if next.type == .leftMouseUp { break }

            let mouse = NSEvent.mouseLocation
            let dx = mouse.x - startMouse.x
            let dy = mouse.y - startMouse.y // screen coordinates: y grows upward
            var target = startFrame

            if edges.contains(.right) {
                target.size.width = min(maxSize.width, max(minSize.width, startFrame.width + dx))
            }
            if edges.contains(.left) {
                target.size.width = min(maxSize.width, max(minSize.width, startFrame.width - dx))
                target.origin.x = startFrame.maxX - target.width       // anchor the right edge
            }
            if edges.contains(.top) {
                target.size.height = min(maxSize.height, max(minSize.height, startFrame.height + dy))
            }
            if edges.contains(.bottom) {
                target.size.height = min(maxSize.height, max(minSize.height, startFrame.height - dy))
                target.origin.y = startFrame.maxY - target.height      // anchor the top edge
            }
            setFrame(target, display: true)
        }
    }

    // MARK: Behaviors (each independently toggleable)

    func applySettings() {
        let s = Settings.shared
        level = s.alwaysOnTop ? .floating : .normal           // 1. Always on top
        alphaValue = CGFloat(max(Config.minOpacity, s.opacity)) // 4. Opacity (clamped: never un-grabbable)
        applyTitleBarStyle(hidden: s.hideTitleBar)            // 5. Hide title + window buttons
    }

    /// Hides the title bar entirely: no title, no close / minimize / zoom buttons, and no strip. The content
    /// extends under the (now invisible) title bar via `fullSizeContentView`. Dragging comes from
    /// `WindowDragHandle` (top of the content) and from the chrome background (`isMovableByWindowBackground`).
    /// Resizing is unaffected: the edge/corner band in `sendEvent(_:)` runs before any view gets the click.
    private func applyTitleBarStyle(hidden: Bool) {
        if hidden { styleMask.insert(.fullSizeContentView) } else { styleMask.remove(.fullSizeContentView) }
        titleVisibility = hidden ? .hidden : .visible
        titlebarAppearsTransparent = hidden
        isMovableByWindowBackground = hidden
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = hidden
        }
    }

    /// 2. Remember size & position, else open just below the menu bar icon.
    func placeInitially(near anchor: NSRect?) {
        if Settings.shared.rememberFrame, let saved = Settings.shared.floatingFrame, isOnAnyScreen(saved) {
            setFrame(saved, display: false)
            return
        }
        var frame = NSRect(origin: .zero, size: Config.popoverSize)
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let anchor {
            frame.origin.x = anchor.midX - frame.width / 2
            frame.origin.y = anchor.minY - frame.height - 6
        } else {
            frame.origin = NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
        }
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        setFrame(frame, display: false)
    }

    private func isOnAnyScreen(_ rect: NSRect) -> Bool {
        NSScreen.screens.contains { $0.visibleFrame.intersects(rect) }
    }

    /// Move/resize notifications arrive on every step of a drag. Saving and snapping wait until the frame
    /// settles (mouse released), so a drag costs one UserDefaults write and snapping never fights the user.
    @objc private func frameDidChange() {
        guard !isSnapping else { return }
        if NSEvent.pressedMouseButtons & 1 != 0 { movedByMouse = true }
        scheduleSettleCheck()
    }

    private func scheduleSettleCheck() {
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            self?.frameDidSettle()
        }
        settleTimer?.tolerance = 0.05
    }

    private func frameDidSettle() {
        if NSEvent.pressedMouseButtons & 1 != 0 { // still dragging: check again once released
            scheduleSettleCheck()
            return
        }
        settleTimer = nil
        if movedByMouse && Settings.shared.snapToEdges { snapIfNeeded() }
        movedByMouse = false
        if Settings.shared.rememberFrame { Settings.shared.floatingFrame = frame }
    }

    /// 3. Snap to the nearest screen edge/corner within a threshold, respecting `visibleFrame`
    /// (menu bar / notch / Dock insets).
    private func snapIfNeeded() {
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let t = Config.snapThreshold
        var origin = frame.origin
        if abs(frame.minX - visible.minX) < t { origin.x = visible.minX }
        else if abs(frame.maxX - visible.maxX) < t { origin.x = visible.maxX - frame.width }
        if abs(frame.minY - visible.minY) < t { origin.y = visible.minY }
        else if abs(frame.maxY - visible.maxY) < t { origin.y = visible.maxY - frame.height }
        guard origin != frame.origin else { return }
        isSnapping = true
        setFrameOrigin(origin)
        isSnapping = false
    }
}
