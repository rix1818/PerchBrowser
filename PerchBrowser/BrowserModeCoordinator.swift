import AppKit

/// Switches between the anchored popover and the floating window.
///
/// There is exactly ONE `BrowserContentViewController`; it is moved (never rebuilt) between hosts, so the
/// live web view keeps its scroll position / form input across tear-off and re-dock. At any moment at most
/// one host owns the controller; the other relinquishes it first, so no empty "ghost" window can remain.
///
/// The mode is never persisted: the app always launches in popover mode.
final class BrowserModeCoordinator: NSObject, BrowserHost, NSPopoverDelegate, NSWindowDelegate {
    let tabManager = TabManager()
    private(set) lazy var content = BrowserContentViewController(tabManager: tabManager)

    weak var statusButton: NSStatusBarButton?

    private let popover = NSPopover()
    private let settingsWindow = SettingsWindowController()
    private let historyWindow = HistoryWindowController()
    private let siteStyleWindow = SiteStyleWindowController()
    private let quickSwitcher = QuickSwitcherController()
    private var floatingWindow: FloatingWindow?
    private var idleTimer: Timer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var lastPopoverClose = Date.distantPast
    private var modalDepth = 0

    var isFloating: Bool { floatingWindow != nil }
    var isHotKeyRegistered = true
    /// A minimized window counts as visible: un-minimizing it does not go through `prepareForShow`.
    private var isVisible: Bool {
        popover.isShown || floatingWindow.map { $0.isVisible || $0.isMiniaturized } ?? false
    }

    override init() {
        super.init()
        content.host = self
        popover.behavior = .transient          // dismisses on click-outside
        popover.delegate = self
        popover.contentSize = Config.popoverSize
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        startMemoryPressureMonitoring()
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    // MARK: Entry points

    /// Menu bar icon click. Always provides the way back to the popover.
    func statusItemClicked() {
        if isFloating {
            dock() // re-dock the floating window's content into the anchored popover
        } else {
            togglePopover()
        }
    }

    /// Global hotkey: toggles whichever mode is active.
    func toggleFromHotKey() {
        if let window = floatingWindow {
            if window.isVisible && NSApp.isActive { hide() } else { showFloating(focusAddress: true) }
        } else if popover.isShown && NSApp.isActive {
            hide()
        } else {
            showPopover(focusAddress: true)
        }
    }

    // MARK: Popover

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            // A transient popover closes on mouse-down, before the icon's action fires; without this guard
            // the same click would immediately re-open it.
            if Date().timeIntervalSince(lastPopoverClose) < 0.4 { return }
            showPopover(focusAddress: false)
        }
    }

    private func showPopover(focusAddress: Bool) {
        guard let button = statusButton else { return }
        cancelIdleTimer()
        if popover.contentViewController !== content { popover.contentViewController = content }
        content.prepareForShow()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        applyPopoverOpacity()
        content.didShow(focusAddress: focusAddress)
    }

    /// Opacity setting for the popover. NSPopover owns its window and may create a new one on every `show`,
    /// so this is applied after each show as well as whenever the setting changes (clamped: never invisible).
    private func applyPopoverOpacity() {
        popover.contentViewController?.view.window?.alphaValue = CGFloat(max(Config.minOpacity, Settings.shared.opacity))
    }

    func hide() {
        if let window = floatingWindow {
            window.orderOut(nil)
            contentDidHide()
        } else if popover.isShown {
            popover.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        lastPopoverClose = Date()
        // If the content moved into the floating window, the popover closing is not a "hide".
        if floatingWindow == nil { contentDidHide() }
    }

    // MARK: Tear off / re-dock (BrowserHost)

    func tearOff() {
        guard floatingWindow == nil else { return }

        let anchor = statusButton?.window?.frame
        if popover.isShown {
            let animates = popover.animates
            popover.animates = false
            popover.close()
            popover.animates = animates
        }
        // The popover must relinquish the controller before the window can adopt it.
        popover.contentViewController = nil

        let window = FloatingWindow(content: content)
        window.delegate = self
        window.placeInitially(near: anchor)
        window.applySettings()
        floatingWindow = window
        showFloating(focusAddress: false)
        content.refreshChromeContents()
    }

    func dock() {
        guard let window = floatingWindow else {
            showPopover(focusAddress: false)
            return
        }
        floatingWindow = nil
        window.delegate = nil
        window.relinquishContent()   // the window gives the controller back…
        window.orderOut(nil)         // …and disappears completely (deallocated: no ghost window)
        showPopover(focusAddress: false) // …so the popover can adopt it
    }

    private func showFloating(focusAddress: Bool) {
        guard let window = floatingWindow else { return }
        cancelIdleTimer()
        content.prepareForShow()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        content.didShow(focusAddress: focusAddress)
    }

    /// The user closed the floating window with its close button: fall back to popover mode.
    func windowWillClose(_ notification: Notification) {
        guard let window = floatingWindow, notification.object as? NSWindow === window else { return }
        floatingWindow = nil
        window.delegate = nil
        window.relinquishContent()
        content.refreshChromeContents()
        contentDidHide()
    }

    // MARK: BrowserHost

    func settingsDidChange() {
        floatingWindow?.applySettings()
        if popover.isShown { applyPopoverOpacity() }
    }

    func contentTitleDidChange(_ title: String) {
        floatingWindow?.title = title
    }

    /// While a JS alert / file panel is up, the transient popover must not auto-dismiss.
    func modalWillBegin() {
        modalDepth += 1
        popover.behavior = .applicationDefined
    }

    func modalDidEnd() {
        modalDepth = max(0, modalDepth - 1)
        if modalDepth == 0 { popover.behavior = .transient }
    }

    // MARK: Idle suspension

    private func contentDidHide() {
        cancelIdleTimer()
        let hasWork = tabManager.liveWebView != nil
            || (Settings.shared.batterySaver && tabManager.liveWebViewCount > 0)
        guard hasWork else { return }
        // Pauses now when the site is set to pause when hidden, and always under battery saver. Other sites keep
        // playing; the idle timer below leaves them running while they play media.
        let pausesHere = Settings.shared.pausesMediaWhenHidden(forHost: tabManager.liveWebView?.url?.host,
                                                               isPrivate: tabManager.selectedTab.isPrivate)
        if pausesHere || Settings.shared.batterySaver { tabManager.liveWebView?.pauseAllMediaPlayback {} }
        guard let interval = Settings.shared.effectiveIdleInterval else { return } // "never"
        armIdleTimer(after: interval)
    }

    private func armIdleTimer(after interval: TimeInterval) {
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            self?.idleTimerFired()
        }
        timer.tolerance = 30 // let the system coalesce the wake-up
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    /// The hidden browser has been idle for the timeout. A site that keeps playing media is not suspended while the
    /// media runs; the timer is armed again and checked the next time. Everything else is suspended now.
    private func idleTimerFired() {
        idleTimer = nil
        guard let webView = tabManager.liveWebView,
              !Settings.shared.batterySaver,
              !Settings.shared.pausesMediaWhenHidden(forHost: webView.url?.host, isPrivate: webView.isPrivateSession) else {
            suspendHiddenTab()
            return
        }
        MediaControls.isPlaying(in: webView) { [weak self, weak webView] playing in
            guard let self, let webView, !self.isVisible, self.tabManager.liveWebView === webView else { return }
            if playing, let interval = Settings.shared.effectiveIdleInterval {
                self.armIdleTimer(after: interval)
            } else {
                self.suspendHiddenTab()
            }
        }
    }

    private func suspendHiddenTab() {
        tabManager.suspendForIdle()
        if Settings.shared.batterySaver { tabManager.releaseBackgroundForMemoryPressure() }
    }

    private func cancelIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    // MARK: Memory pressure

    /// Reacts to the system running low on memory instead of waiting for the idle timer:
    ///  - warning:  a hidden browser suspends its foreground tab right away (same as the idle timeout).
    ///  - critical: additionally stops every kept-alive tab running off screen (they keep their mark and state).
    /// The page on screen is never touched while the user is looking at it.
    private func startMemoryPressureMonitoring() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            self.handleMemoryPressure(critical: event.contains(.critical))
        }
        source.activate()
        memoryPressureSource = source
    }

    private func handleMemoryPressure(critical: Bool) {
        if !isVisible && tabManager.liveWebView != nil {
            cancelIdleTimer()
            tabManager.suspendForIdle()
        }
        if critical { tabManager.releaseBackgroundForMemoryPressure() }
    }

    // MARK: Menu commands (forwarded from the main menu)

    @objc func newTab(_ sender: Any?) { if content.isViewLoaded { content.newTab() } }
    @objc func newPrivateTab(_ sender: Any?) { if content.isViewLoaded { content.newPrivateTab() } }
    @objc func closeTab(_ sender: Any?) { if content.isViewLoaded { content.closeCurrentTab() } }
    @objc func nextTab(_ sender: Any?) { if content.isViewLoaded { content.nextTab() } }
    @objc func previousTab(_ sender: Any?) { if content.isViewLoaded { content.previousTab() } }
    @objc func goBack(_ sender: Any?) { if content.isViewLoaded { content.goBack() } }
    @objc func goForward(_ sender: Any?) { if content.isViewLoaded { content.goForward() } }
    @objc func reloadPage(_ sender: Any?) { if content.isViewLoaded { content.reloadOrStop() } }
    @objc func focusAddressBar(_ sender: Any?) { if content.isViewLoaded { content.focusAddressBar() } }
    @objc func toggleTearOff(_ sender: Any?) { if isFloating { dock() } else if popover.isShown { tearOff() } }
    @objc func toggleKeepAlive(_ sender: Any?) { if content.isViewLoaded { content.toggleKeepAliveCurrentTab() } }
    @objc func find(_ sender: Any?) { if content.isViewLoaded { content.showFind() } }
    @objc func findNext(_ sender: Any?) { if content.isViewLoaded { content.findNextMatch() } }
    @objc func findPrevious(_ sender: Any?) { if content.isViewLoaded { content.findPreviousMatch() } }
    @objc func zoomIn(_ sender: Any?) { if content.isViewLoaded { content.zoomIn() } }
    @objc func zoomOut(_ sender: Any?) { if content.isViewLoaded { content.zoomOut() } }
    @objc func actualSize(_ sender: Any?) { if content.isViewLoaded { content.actualSize() } }
    @objc func savePDF(_ sender: Any?) { if content.isViewLoaded { content.savePDF() } }
    @objc func togglePictureInPicture(_ sender: Any?) { if content.isViewLoaded { content.togglePictureInPicture() } }
    @objc func toggleReaderMode(_ sender: Any?) { if content.isViewLoaded { content.toggleReaderMode() } }
    @objc func printPage(_ sender: Any?) { if content.isViewLoaded { content.printPage() } }
    @objc func openSettings(_ sender: Any?) { showSettings() }

    /// Opens the Settings window (⌘,). The window is built on first open and released when it closes.
    func showSettings() {
        settingsWindow.show()
    }

    /// Opens the custom CSS and JavaScript editor for `host`. After a save the browser is shown again, where the reloaded
    /// page appears.
    func showSiteStyles(for host: String, onSave: @escaping (SiteStyle) -> Void) {
        siteStyleWindow.show(host: host) { [weak self] style in
            onSave(style)
            self?.revealBrowser()
        }
    }

    /// Opens the History window. Picking an entry opens it in a new tab and reveals the browser.
    func showHistory() {
        historyWindow.show { [weak self] url in
            guard let self else { return }
            self.content.openInNewTab(url)
            self.revealBrowser()
        }
    }

    @objc func openQuickSwitcher(_ sender: Any?) { presentQuickSwitcher() }

    /// ⌘K: a search over open tabs and recent history. Picking a row switches to the tab or opens the page in a new one.
    func presentQuickSwitcher() {
        quickSwitcher.show(tabs: content.openTabItems(), includeHistory: !content.isCurrentTabPrivate) { [weak self] item in
            guard let self else { return }
            switch item.target {
            case .tab(let index): content.selectTab(at: index)
            case .page(let url): content.openInNewTab(url)
            }
            revealBrowser()
        }
    }

    /// Brings the browser back on screen after a window like History or the switcher took focus.
    private func revealBrowser() {
        if isFloating {
            showFloating(focusAddress: false)
        } else if !popover.isShown {
            showPopover(focusAddress: false)
        }
    }

    /// Launch-time: resumes the tabs marked "keep running in background" (no popover needed).
    func startKeptAliveTabs() { tabManager.startKeptAliveTabs() }
}
