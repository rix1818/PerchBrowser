import AppKit
import UniformTypeIdentifiers
import WebKit

/// What the content controller needs from whoever is hosting it (popover or floating window).
protocol BrowserHost: AnyObject {
    var isFloating: Bool { get }
    var isHotKeyRegistered: Bool { get }
    func showSettings()
    func showHistory()
    /// Opens the custom CSS and JavaScript editor for `host`. `onSave` runs when the user saves.
    func showSiteStyles(for host: String, onSave: @escaping (SiteStyle) -> Void)
    func tearOff()
    func dock()
    func settingsDidChange()
    func contentTitleDidChange(_ title: String)
    func modalWillBegin()
    func modalDidEnd()
}

// MARK: - Root view (hover tracking)

final class ContentRootView: NSView {
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseExited: (() -> Void)?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) { onMouseExited?() }
}

// MARK: - Drag handle (floating window with the title bar hidden)

/// Invisible strip along the top of the content. Shown only while the floating window has no title bar, so
/// there is nothing native to grab. Drag moves the window; double-click zooms it (like a title bar).
final class WindowDragHandle: NSView {
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 { window.zoom(nil) } else { window.performDrag(with: event) }
    }
}

// MARK: - Overlay used for error + "tap to reload" states

final class StatusOverlayView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    private var action: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        label.alignment = .center
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 13)
        label.maximumNumberOfLines = 6

        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(pressed)
        button.keyEquivalent = "\r"

        let stack = NSStackView(views: [label, button])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(message: String, buttonTitle: String, action: @escaping () -> Void) {
        label.stringValue = message
        button.title = buttonTitle
        self.action = action
        isHidden = false
    }

    func hide() {
        isHidden = true
        action = nil
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { applyBackground() }
    override func viewDidChangeEffectiveAppearance() { applyBackground() }

    private func applyBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }

    @objc private func pressed() { action?() }
}

// MARK: - Content controller

/// The single reusable content unit: tab strip + chrome + the current web view container.
/// The SAME instance is moved between the popover and the floating window, so the live web view is
/// never rebuilt or reloaded when changing modes.
final class BrowserContentViewController: NSViewController {
    weak var host: BrowserHost?

    private let tabManager: TabManager
    private let addressBar = AddressBarController()

    private let webContainer = NSView()
    private let overlay = StatusOverlayView()
    /// The open reader-mode overlay, if any (see `toggleReaderMode`).
    private var readerOverlay: ReaderOverlayView?
    private let chrome = NSVisualEffectView()
    private let tabStrip = TabStripView()
    private let findBar = FindBarView()
    private let titleDragHandle = WindowDragHandle()

    private var backButton = NSButton()
    private var forwardButton = NSButton()
    private var reloadButton = NSButton()
    private var pinButton = NSButton()
    private var modeButton = NSButton()
    private var profileButton = NSButton()
    private var menuButton = NSButton()

    private var chromeVisible = false
    private var chromeNeedsRefresh = true
    private var isMenuOpen = false
    private var pendingChromeWork: DispatchWorkItem?
    private var lastFailedURL: URL?

    init(tabManager: TabManager) {
        self.tabManager = tabManager
        super.init(nibName: nil, bundle: nil)
        // No `preferredContentSize`: AppKit turns it into priority-501 size constraints that beat the
        // window's resize priority (500) and lock the floating window. The popover gets `contentSize` instead.
        tabManager.delegate = self
        tabManager.navigationHandler.delegate = self
        tabManager.navigationHandler.onPageFinished = { [weak self] webView in
            guard let self, self.isViewLoaded else { return }
            self.applyStoredZoom(webView)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        pendingChromeWork?.cancel()
    }

    // MARK: View construction (lazy: nothing here runs until the first open)

    override func loadView() {
        let root = ContentRootView(frame: NSRect(origin: .zero, size: Config.popoverSize))
        root.onMouseMoved = { [weak self] p in self?.handleMouseMoved(p) }
        root.onMouseExited = { [weak self] in self?.scheduleHideIfNeeded() }
        view = root

        webContainer.translatesAutoresizingMaskIntoConstraints = false
        overlay.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(webContainer)
        root.addSubview(overlay)
        pin(webContainer, to: root)
        pin(overlay, to: root)

        buildChrome(in: root)
    }

    private func pin(_ child: NSView, to parent: NSView) {
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }

    private func symbolButton(_ symbol: String, tip: String, action: Selector) -> NSButton {
        let b = NSButton()
        b.isBordered = false
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        if b.image == nil { b.title = String(tip.prefix(1)) }
        b.imagePosition = .imageOnly
        b.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        b.toolTip = tip
        b.target = self
        b.action = action
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    private func buildChrome(in root: NSView) {
        backButton = symbolButton("chevron.left", tip: "Back (⌘[)", action: #selector(goBack))
        forwardButton = symbolButton("chevron.right", tip: "Forward (⌘])", action: #selector(goForward))
        reloadButton = symbolButton("arrow.clockwise", tip: "Reload (⌘R)", action: #selector(reloadOrStop))
        pinButton = symbolButton("pin", tip: "Keep on top", action: #selector(togglePin))
        modeButton = symbolButton("arrow.up.forward.square", tip: "Tear off", action: #selector(toggleMode))
        profileButton = symbolButton("person.crop.circle", tip: "Profile", action: #selector(showProfileMenu(_:)))
        menuButton = symbolButton("ellipsis.circle", tip: "Settings", action: #selector(showMenu(_:)))

        addressBar.onNavigate = { [weak self] url in
            self?.tabManager.navigate(to: url)
            self?.focusWebView()
        }
        addressBar.onFocusChanged = { [weak self] focused in
            if focused { self?.setChromeVisible(true, animated: false) }
            else { self?.scheduleHideIfNeeded() }
        }
        addressBar.onCancel = { [weak self] in
            guard let self else { return }
            self.addressBar.field.stringValue = ""
            self.addressBar.display(self.tabManager.selectedTab.url)
            self.focusWebView()
        }

        addressBar.tabItems = { [weak self] in self?.openTabItems() ?? [] }
        addressBar.onSuggestionPick = { [weak self] item in self?.pickSuggestion(item) }

        tabStrip.onSelect = { [weak self] in self?.tabManager.select($0) }
        tabStrip.onClose = { [weak self] in self?.tabManager.closeTab(at: $0) }
        tabStrip.onToggleKeepAlive = { [weak self] in self?.toggleKeepAlive(at: $0) }
        tabStrip.onNew = { [weak self] in self?.newTab() }

        findBar.isHidden = true
        findBar.onSearch = { [weak self] query, backwards in self?.find(query, backwards: backwards) }
        findBar.onClose = { [weak self] in self?.closeFind() }

        let navRow = NSStackView(views: [backButton, forwardButton, reloadButton,
                                         addressBar.field,
                                         pinButton, modeButton, profileButton, menuButton])
        navRow.orientation = .horizontal
        navRow.spacing = 2
        navRow.setCustomSpacing(6, after: reloadButton)
        navRow.setCustomSpacing(6, after: addressBar.field)

        let column = NSStackView(views: [navRow, findBar, tabStrip])
        column.orientation = .vertical
        column.spacing = 4
        column.alignment = .leading
        column.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        column.translatesAutoresizingMaskIntoConstraints = false
        navRow.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        findBar.translatesAutoresizingMaskIntoConstraints = false

        chrome.material = .headerView
        chrome.blendingMode = .withinWindow
        chrome.state = .active
        chrome.translatesAutoresizingMaskIntoConstraints = false
        chrome.addSubview(column)

        // Below the chrome in z-order, so the nav buttons still get their clicks when the chrome is visible.
        titleDragHandle.translatesAutoresizingMaskIntoConstraints = false
        titleDragHandle.isHidden = true
        root.addSubview(titleDragHandle)
        root.addSubview(chrome)

        // Added after the chrome so the list draws over the tab strip and find bar. Pinned to the root's width
        // (matching navRow/tabStrip) so titles and URLs have room even in the popover or narrow floating window.
        let suggestions = addressBar.suggestions
        root.addSubview(suggestions)
        NSLayoutConstraint.activate([
            suggestions.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            suggestions.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            suggestions.topAnchor.constraint(equalTo: addressBar.field.bottomAnchor, constant: 4),
        ])

        NSLayoutConstraint.activate([
            titleDragHandle.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            titleDragHandle.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            titleDragHandle.topAnchor.constraint(equalTo: root.topAnchor),
            titleDragHandle.heightAnchor.constraint(equalToConstant: 22),
        ])
        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            chrome.topAnchor.constraint(equalTo: root.topAnchor),
            column.leadingAnchor.constraint(equalTo: chrome.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: chrome.trailingAnchor),
            column.topAnchor.constraint(equalTo: chrome.topAnchor),
            column.bottomAnchor.constraint(equalTo: chrome.bottomAnchor),
            navRow.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -8),
            findBar.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -8),
            tabStrip.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -8),
        ])

        chrome.alphaValue = 0
        chrome.isHidden = true // chromeless by default
    }

    // MARK: Showing / focus (called by the coordinator)

    /// Called every time the browser becomes visible. First call lazily creates the foreground web view.
    func prepareForShow() {
        _ = view
        if tabManager.isIdleSuspended {
            showTapToReload()
        } else {
            tabManager.ensureLive()
        }
        refreshChromeContents()
    }

    func didShow(focusAddress: Bool) {
        if focusAddress { focusAddressBar() } else { focusWebView() }
    }

    func focusAddressBar() {
        _ = view
        setChromeVisible(true, animated: false) // hotkey/⌘L reveal immediately, no delay
        addressBar.focusAndSelectAll()
    }

    func focusWebView() {
        if let webView = tabManager.liveWebView { view.window?.makeFirstResponder(webView) }
    }

    private func showTapToReload() {
        overlay.show(message: "This page was unloaded to save memory.", buttonTitle: "Tap to reload") { [weak self] in
            self?.overlay.hide()
            self?.tabManager.ensureLive()
        }
    }

    // MARK: Chrome reveal (delayed on hover, immediate on focus)

    private func handleMouseMoved(_ p: NSPoint) {
        let height = view.bounds.height
        if !chromeVisible {
            if p.y >= height - Config.topRevealZone {
                if pendingChromeWork == nil {
                    schedule(after: Config.chromeRevealDelay) { [weak self] in
                        self?.setChromeVisible(true, animated: true)
                    }
                }
            } else {
                cancelPending()
            }
        } else {
            if p.y >= height - chrome.frame.height || addressBar.isFocused || isMenuOpen || isFindOpen {
                cancelPending()
            } else if pendingChromeWork == nil {
                scheduleHideIfNeeded()
            }
        }
    }

    private func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
        pendingChromeWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pendingChromeWork = nil
            work()
        }
        pendingChromeWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelPending() {
        pendingChromeWork?.cancel()
        pendingChromeWork = nil
    }

    private func scheduleHideIfNeeded() {
        guard isViewLoaded else { return }
        if !chromeVisible { cancelPending(); return }
        if addressBar.isFocused || isMenuOpen || isFindOpen { return }
        schedule(after: Config.chromeHideDelay) { [weak self] in
            guard let self, !self.addressBar.isFocused, !self.isMenuOpen, !self.isFindOpen,
                  !self.pointerIsOverChrome() else { return }
            self.setChromeVisible(false, animated: true)
        }
    }

    private var isFindOpen: Bool { !findBar.isHidden }

    private func pointerIsOverChrome() -> Bool {
        guard let window = view.window else { return false }
        let p = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return view.bounds.contains(p) && p.y >= view.bounds.height - chrome.frame.height
    }

    private func setChromeVisible(_ visible: Bool, animated: Bool) {
        cancelPending()
        guard visible != chromeVisible else { return }
        chromeVisible = visible
        if visible { chrome.isHidden = false; refreshChromeContents() }

        // Respect Reduce Motion; otherwise a very short fade (no timers keep running afterwards).
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                chrome.animator().alphaValue = visible ? 1 : 0
            }, completionHandler: { [weak self] in
                if let self, !self.chromeVisible { self.chrome.isHidden = true }
            })
        } else {
            chrome.alphaValue = visible ? 1 : 0
            chrome.isHidden = !visible
        }
    }

    // MARK: Chrome content

    private func stateDidChange() {
        host?.contentTitleDidChange(tabManager.selectedTab.displayTitle)
        guard isViewLoaded else { return }
        if chromeVisible { refreshChromeContents() } else { chromeNeedsRefresh = true }
    }

    /// Public so the coordinator can refresh icons after a mode switch.
    func refreshChromeContents() {
        guard isViewLoaded else { return }
        chromeNeedsRefresh = false
        let webView = tabManager.liveWebView
        let settings = Settings.shared
        let floating = host?.isFloating ?? false

        backButton.isEnabled = webView?.canGoBack ?? false
        forwardButton.isEnabled = webView?.canGoForward ?? false

        let loading = webView?.isLoading ?? false
        reloadButton.image = symbol(loading ? "xmark" : "arrow.clockwise", "Reload")
        reloadButton.toolTip = loading ? "Stop" : "Reload (⌘R)"

        titleDragHandle.isHidden = !(floating && settings.hideTitleBar)

        let pinned = floating && settings.alwaysOnTop
        pinButton.image = symbol(pinned ? "pin.fill" : "pin", "Keep on top")
        pinButton.contentTintColor = pinned ? .controlAccentColor : nil
        pinButton.toolTip = pinned ? "Always on top: on" : "Keep on top (tears off into a floating window)"

        modeButton.image = symbol(floating ? "arrow.down.left.square" : "arrow.up.forward.square", "Tear off")
        modeButton.toolTip = floating ? "Re-dock into menu bar" : "Tear off into a window"

        let current = tabManager.selectedTab
        let isPrivate = current.isPrivate
        profileButton.image = symbol(isPrivate ? "eye.slash.fill" : "person.crop.circle", "Profile")
        profileButton.contentTintColor = isPrivate ? .controlAccentColor : nil
        profileButton.toolTip = isPrivate
            ? "Private tab: nothing is saved. Click to change this tab's profile."
            : "Profile: \(ProfileStore.shared.name(for: current.profileID)). Click to change this tab's profile."
        addressBar.setPlaceholder(private: isPrivate)

        addressBar.display(tabManager.selectedTab.url)
        tabStrip.update(items: tabManager.tabs.enumerated().map {
            TabStripView.Item(title: $0.element.displayTitle,
                              isSelected: $0.offset == tabManager.selectedIndex,
                              keepAlive: $0.element.keepAlive)
        }, canAddTab: tabManager.canAddTab)
    }

    /// The chrome refreshes on every load/back-forward change; reuse symbol images instead of rebuilding them.
    private var symbolCache: [String: NSImage] = [:]

    private func symbol(_ name: String, _ description: String) -> NSImage? {
        if let cached = symbolCache[name] { return cached }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        symbolCache[name] = image
        return image
    }

    // MARK: Commands (buttons + main-menu key equivalents)

    @objc func newTab() {
        if tabManager.newTab() { focusAddressBar() } else { NSSound.beep() }
    }

    /// ⇧⌘N: a tab in the Private profile. Nothing it does is saved, and its data is erased when the last private tab closes.
    func newPrivateTab() {
        if tabManager.newTab(profileID: ProfileStore.privateID) { focusAddressBar() } else { NSSound.beep() }
    }

    /// True when the selected tab is private. Used by the quick switcher to leave history out.
    var isCurrentTabPrivate: Bool { tabManager.selectedTab.isPrivate }

    @objc func closeCurrentTab() { tabManager.closeTab(at: tabManager.selectedIndex) }

    /// Marks or unmarks a tab as "keep running in background". Explains why when the limit is reached.
    func toggleKeepAlive(at index: Int) {
        guard tabManager.tabs.indices.contains(index) else { return }
        guard !tabManager.setKeepAlive(!tabManager.tabs[index].keepAlive, at: index) else { return }

        let limit = Settings.shared.maxKeptAliveTabs
        let alert = NSAlert()
        alert.messageText = "Background tab limit reached (\(limit))"
        alert.informativeText = "Each tab kept running uses its own web process and more RAM. "
            + "Unmark another tab, or change the limit in ••• ▸ Background Tabs Limit."
        alert.addButton(withTitle: "OK")
        host?.modalWillBegin() // keep the transient popover open while the alert is up
        alert.runModal()
        host?.modalDidEnd()
    }

    @objc func toggleKeepAliveCurrentTab() { toggleKeepAlive(at: tabManager.selectedIndex) }
    @objc func nextTab() { tabManager.selectNext() }
    @objc func previousTab() { tabManager.selectPrevious() }
    @objc func goBack() { tabManager.liveWebView?.goBack() }
    @objc func goForward() { tabManager.liveWebView?.goForward() }

    // MARK: Find in page (⌘F, ⌘G, ⇧⌘G, Esc)

    @objc func showFind() {
        _ = view
        setChromeVisible(true, animated: false)
        findBar.open()
    }

    /// ⌘G: opens the bar if it is closed, then moves to the next match of its current text.
    @objc func findNextMatch() {
        if !isFindOpen { showFind() }
        find(findBar.query, backwards: false)
    }

    @objc func findPreviousMatch() {
        if !isFindOpen { showFind() }
        find(findBar.query, backwards: true)
    }

    func find(_ query: String, backwards: Bool) {
        guard let webView = tabManager.liveWebView, !query.isEmpty else {
            findBar.showResult(found: true, query: "")
            return
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.caseSensitive = false
        config.wraps = true
        webView.find(query, configuration: config) { [weak self] result in
            self?.findBar.showResult(found: result.matchFound, query: query)
        }
    }

    func closeFind() {
        findBar.close()
        focusWebView()
        scheduleHideIfNeeded()
    }

    // MARK: Page zoom (⌘+, ⌘−, ⌘0), remembered per site

    @objc func zoomIn() { changeZoom { $0 * Config.zoomStep } }
    @objc func zoomOut() { changeZoom { $0 / Config.zoomStep } }
    @objc func actualSize() { changeZoom { _ in 1 } }

    private func changeZoom(_ transform: (Double) -> Double) {
        guard let webView = tabManager.liveWebView else { return }
        let zoom = min(Config.zoomRange.upperBound, max(Config.zoomRange.lowerBound, transform(Double(webView.pageZoom))))
        webView.pageZoom = CGFloat(zoom)
        // Private mode keeps zoom only for the current page load: nothing is written to disk.
        if !webView.isPrivateSession, let host = webView.url?.host {
            Settings.shared.setPageZoom(zoom, forHost: host)
        }
    }

    /// Each page gets the zoom remembered for its host (or 100 %), so zoom never leaks from one site to another.
    private func applyStoredZoom(_ webView: WKWebView) {
        let stored = webView.url?.host.flatMap { webView.isPrivateSession ? nil : Settings.shared.pageZoom(forHost: $0) }
        webView.pageZoom = CGFloat(stored ?? 1)
    }

    // MARK: Save as PDF / Print (⌘⇧S, ⌘P)

    @objc func savePDF() {
        guard let webView = tabManager.liveWebView else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let title = webView.title ?? ""
        let safeTitle = (title.isEmpty ? "Page" : title)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = safeTitle + ".pdf"

        host?.modalWillBegin()
        let response = panel.runModal()
        host?.modalDidEnd()
        guard response == .OK, let destination = panel.url else { return }

        webView.createPDF { [weak self] result in
            switch result {
            case .success(let data):
                do { try data.write(to: destination) } catch { self?.showError("Could not save the PDF", error) }
            case .failure(let error):
                self?.showError("Could not create the PDF", error)
            }
        }
    }

    /// "Screenshot ▸" in the ••• menu: the visible area or the whole page, copied to the clipboard or saved as PNG.
    private func screenshotItem() -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let rows: [(String, Selector)] = [
            ("Copy Visible Area", #selector(copyVisibleScreenshot)),
            ("Save Visible Area…", #selector(saveVisibleScreenshot)),
            ("Copy Whole Page", #selector(copyFullPageScreenshot)),
            ("Save Whole Page…", #selector(saveFullPageScreenshot)),
        ]
        for (title, action) in rows {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Screenshot", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func copyVisibleScreenshot() { takeScreenshot(.visible, save: false) }
    @objc private func saveVisibleScreenshot() { takeScreenshot(.visible, save: true) }
    @objc private func copyFullPageScreenshot() { takeScreenshot(.fullPage, save: false) }
    @objc private func saveFullPageScreenshot() { takeScreenshot(.fullPage, save: true) }

    /// Captures the live page. Saving asks for the file first, so a cancelled panel captures nothing.
    private func takeScreenshot(_ extent: PageScreenshot.Extent, save: Bool) {
        guard let webView = tabManager.liveWebView else {
            NSSound.beep()
            return
        }
        let title = webView.title ?? ""
        let base = (title.isEmpty ? "Page" : title)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let suffix = extent == .visible ? "" : " (whole page)"

        var destination: URL?
        if save {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = base + suffix + ".png"
            host?.modalWillBegin()
            let response = panel.runModal()
            host?.modalDidEnd()
            guard response == .OK, let url = panel.url else { return }
            destination = url
        }

        PageScreenshot.capture(webView, extent: extent) { [weak self] result in
            switch result {
            case .failure(let error):
                self?.showError("Could not take the screenshot", error)
            case .success(let image):
                DispatchQueue.global(qos: .userInitiated).async {
                    let png = PageScreenshot.pngData(image)
                    if let destination {
                        let writeError: Error?
                        if let png {
                            do { try png.write(to: destination); writeError = nil } catch { writeError = error }
                        } else {
                            writeError = PageScreenshot.CaptureError.unreadablePage
                        }
                        if let writeError {
                            DispatchQueue.main.async { self?.showError("Could not save the screenshot", writeError) }
                        }
                    } else {
                        DispatchQueue.main.async {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.writeObjects([image])
                            if let png { pasteboard.setData(png, forType: .png) }
                        }
                    }
                }
            }
        }
    }

    @objc func printPage() {
        guard let webView = tabManager.liveWebView else { return }
        host?.modalWillBegin()
        let operation = webView.printOperation(with: NSPrintInfo.shared)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        operation.run()
        host?.modalDidEnd()
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        host?.modalWillBegin()
        alert.runModal()
        host?.modalDidEnd()
    }

    @objc func reloadOrStop() {
        guard let webView = tabManager.liveWebView else { return }
        if webView.isLoading { webView.stopLoading() }
        else if let failed = lastFailedURL, !overlay.isHidden { overlay.hide(); webView.load(URLRequest(url: failed)) }
        else { webView.reload() }
    }

    @objc private func togglePin() {
        let settings = Settings.shared
        if host?.isFloating ?? false {
            settings.alwaysOnTop.toggle()
            host?.settingsDidChange()
        } else {
            // From the popover: tear off AND pin.
            settings.alwaysOnTop = true
            host?.tearOff()
        }
        refreshChromeContents()
    }

    @objc private func toggleMode() {
        if host?.isFloating ?? false { host?.dock() } else { host?.tearOff() }
    }

    /// Per-site content blocking. The page reloads so the change applies at once.
    @objc private func toggleSiteBlocking() {
        guard let webView = tabManager.liveWebView, let host = webView.url?.host else { return }
        let isPrivate = webView.isPrivateSession
        Settings.shared.setBlockingOff(!Settings.shared.isBlockingOff(forHost: host, isPrivate: isPrivate), forHost: host,
                                       isPrivate: isPrivate)
        Blocklists.settingsDidChange()
        webView.reload()
    }

    /// Per-site: pause media when the browser is hidden, or keep it playing (the default).
    @objc private func toggleMediaPauseForSite() {
        guard let webView = tabManager.liveWebView, let host = webView.url?.host, !host.isEmpty else { return }
        let isPrivate = webView.isPrivateSession
        let pauses = Settings.shared.pausesMediaWhenHidden(forHost: host, isPrivate: isPrivate)
        Settings.shared.setPausesMediaWhenHidden(!pauses, forHost: host, isPrivate: isPrivate)
    }

    @objc private func togglePictureInPictureFromMenu() { togglePictureInPicture() }
    @objc private func toggleReaderModeFromMenu() { toggleReaderMode() }

    /// Opens the custom CSS and JavaScript editor for the current page's host.
    @objc private func editSiteStyles() {
        guard let host = tabManager.liveWebView?.url?.host, !host.isEmpty else { return }
        self.host?.showSiteStyles(for: host) { [weak self] style in
            self?.applySiteStyle(style, forHost: host)
        }
    }

    /// Saves the style and, when the page on screen is that host, reinstalls its scripts and reloads it.
    private func applySiteStyle(_ style: SiteStyle, forHost host: String) {
        SiteStyleStore.shared.setStyle(style, forHost: host)
        guard let webView = tabManager.liveWebView, webView.url?.host?.lowercased() == host.lowercased() else { return }
        WebViewFactory.installUserScripts(into: webView.configuration.userContentController, host: host)
        webView.reload()
    }

    /// Picture-in-Picture for the page's playing video (⌘⇧P and the ••• menu). Beeps when nothing is playing.
    func togglePictureInPicture() {
        guard let webView = tabManager.liveWebView else {
            NSSound.beep()
            return
        }
        MediaControls.togglePictureInPicture(in: webView) { [weak self] result in
            switch result {
            case .entered, .exited:
                break
            case .nothingPlaying:
                NSSound.beep()
            case .unsupported:
                self?.showPictureInPictureMessage("This page's video can't be shown in Picture in Picture.")
            case .failed(let why):
                self?.showPictureInPictureMessage("Picture in Picture didn't open: \(why)")
            }
        }
    }

    private func showPictureInPictureMessage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Picture in Picture"
        alert.informativeText = text
        host?.modalWillBegin()
        alert.runModal()
        host?.modalDidEnd()
    }

    // MARK: Reader mode

    /// The current page can be read: a web page (not the HTTPS warning page or a local file).
    func canReadArticle(in webView: WKWebView) -> Bool {
        guard !tabManager.navigationHandler.isShowingWarning(for: webView),
              let scheme = webView.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Reader mode (⌘⇧R and the ••• menu): shows the page's article in an overlay. Closes it when already open.
    func toggleReaderMode() {
        if readerOverlay != nil {
            closeReaderMode()
            return
        }
        guard let webView = tabManager.liveWebView, canReadArticle(in: webView) else {
            NSSound.beep()
            return
        }
        ReaderMode.extract(from: webView, source: ReaderMode.bundledSource) { [weak self] article in
            guard let self, self.tabManager.liveWebView === webView else { return }
            guard let article else {
                self.showReaderMessage("PerchBrowser couldn't find an article on this page.")
                return
            }
            self.openReaderMode(article)
        }
    }

    private func openReaderMode(_ article: ReaderMode.Article) {
        closeReaderMode()
        let settings = Settings.shared
        let reader = ReaderOverlayView(article: article, font: settings.readerFont, size: settings.readerFontSize)
        reader.onClose = { [weak self] in self?.closeReaderMode() }
        reader.onOpenLink = { [weak self] url in
            self?.closeReaderMode()
            self?.openInNewTab(url)
        }
        reader.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(reader)
        pin(reader, to: webContainer)
        readerOverlay = reader
        reader.load()
        reader.focusArticle()
    }

    /// Removes the reader overlay and returns focus to the page. Does nothing when reader mode is closed.
    private func closeReaderMode() {
        guard let reader = readerOverlay else { return }
        readerOverlay = nil
        reader.stopLoading()
        reader.removeFromSuperview()
        if let webView = tabManager.liveWebView { view.window?.makeFirstResponder(webView) }
    }

    private func showReaderMessage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Reader Mode"
        alert.informativeText = text
        host?.modalWillBegin()
        alert.runModal()
        host?.modalDidEnd()
    }

    // MARK: Profiles

    /// The chrome's profile button: moves the current tab into another profile.
    @objc private func showProfileMenu(_ sender: NSButton) {
        let menu = NSMenu(title: "Profile")
        for item in profileMenuItems(action: #selector(setCurrentTabProfile(_:)), selectedID: tabManager.selectedTab.profileID) {
            menu.addItem(item)
        }
        isMenuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
        isMenuOpen = false
        scheduleHideIfNeeded()
    }

    /// Default, the named profiles, then Private, followed by a link to manage them. Each profile item carries its id.
    private func profileMenuItems(action: Selector, selectedID: UUID?) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let profiles = ProfileStore.shared.all + [Profile(id: ProfileStore.privateID, name: ProfileStore.privateName)]
        for profile in profiles {
            if profile.id == ProfileStore.privateID { items.append(.separator()) }
            let item = NSMenuItem(title: profile.name, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = profile.id
            item.state = profile.id == selectedID ? .on : .off
            items.append(item)
        }
        items.append(.separator())
        let manage = NSMenuItem(title: "Manage Profiles…", action: #selector(openProfileSettings), keyEquivalent: "")
        manage.target = self
        items.append(manage)
        return items
    }

    /// "New Tab in Profile ▸": opens a tab in the chosen profile, whichever profile the current tab uses.
    private func newTabInProfileItem() -> NSMenuItem {
        let submenu = NSMenu(title: "New Tab in Profile")
        for item in profileMenuItems(action: #selector(newTabInProfile(_:)), selectedID: nil) {
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "New Tab in Profile", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setCurrentTabProfile(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        tabManager.setProfile(id, at: tabManager.selectedIndex)
        refreshChromeContents()
        focusWebView()
    }

    @objc private func newTabInProfile(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        if tabManager.newTab(profileID: id) {
            refreshChromeContents()
            focusAddressBar()
        } else {
            NSSound.beep()
        }
    }

    @objc private func openProfileSettings() {
        host?.showSettings()
    }

    // MARK: Settings menu

    @objc private func showMenu(_ sender: NSButton) {
        let menu = buildMenu()
        isMenuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
        isMenuOpen = false
        scheduleHideIfNeeded()
    }

    private func buildMenu() -> NSMenu {
        let s = Settings.shared
        let menu = NSMenu()
        menu.autoenablesItems = false

        func toggle(_ title: String, _ on: Bool, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            return item
        }

        let header = NSMenuItem(title: "Floating window", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(toggle("Always on Top", s.alwaysOnTop, #selector(menuAlwaysOnTop)))
        menu.addItem(toggle("Hide Title Bar & Buttons", s.hideTitleBar, #selector(menuHideTitleBar)))
        menu.addItem(toggle("Remember Size & Position", s.rememberFrame, #selector(menuRememberFrame)))
        menu.addItem(toggle("Snap to Screen Edges", s.snapToEdges, #selector(menuSnap)))
        menu.addItem(opacityItem())
        menu.addItem(.separator())

        menu.addItem(newTabInProfileItem())
        menu.addItem(toggle("Open at Login", LoginItem.isEnabled, #selector(menuOpenAtLogin)))

        let currentIsPrivate = tabManager.selectedTab.isPrivate
        if let host = tabManager.liveWebView?.url?.host, !host.isEmpty {
            let match = s.blockingOffMatch(forHost: host, isPrivate: currentIsPrivate)
            let title = match.map { "Turn On Blocking for \($0)" } ?? "Turn Off Blocking for \(host)"
            let item = NSMenuItem(title: title, action: #selector(toggleSiteBlocking), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        if let webView = tabManager.liveWebView,
           !tabManager.navigationHandler.isShowingWarning(for: webView),
           let host = webView.url?.host, !host.isEmpty {
            let match = s.mediaPauseMatch(forHost: host, isPrivate: currentIsPrivate)
            let title = match.map { "Keep Media Playing When Hidden on \($0)" } ?? "Pause Media When Hidden on \(host)"
            let item = NSMenuItem(title: title, action: #selector(toggleMediaPauseForSite), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        if let host = tabManager.liveWebView?.url?.host, !host.isEmpty,
           let webView = tabManager.liveWebView, !tabManager.navigationHandler.isShowingWarning(for: webView) {
            let item = NSMenuItem(title: "Custom CSS & JavaScript for \(host)…",
                                  action: #selector(editSiteStyles), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        if tabManager.liveWebView != nil {
            let pip = NSMenuItem(title: "Picture in Picture (⌘⇧P)", action: #selector(togglePictureInPictureFromMenu),
                                 keyEquivalent: "")
            pip.target = self
            menu.addItem(pip)
            menu.addItem(screenshotItem())
        }

        if let webView = tabManager.liveWebView, canReadArticle(in: webView) {
            let title = readerOverlay == nil ? "Reader Mode (⌘⇧R)" : "Close Reader Mode (⌘⇧R)"
            let item = NSMenuItem(title: title, action: #selector(toggleReaderModeFromMenu), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        if let webView = tabManager.liveWebView,
           !tabManager.navigationHandler.isShowingWarning(for: webView),
           let url = webView.url, FavoritesStore.canFavorite(url) {
            let store = FavoritesStore.shared
            let saved = store.contains(url)
            let isFull = store.all.count >= FavoritesStore.limit
            let title: String
            if saved {
                title = "Remove from Favorites"
            } else if currentIsPrivate {
                title = "Add to Favorites (off in a private tab)"
            } else if isFull {
                title = "Favorites Full (\(FavoritesStore.limit))"
            } else {
                title = "Add to Favorites"
            }
            let item = NSMenuItem(title: title, action: #selector(toggleFavorite), keyEquivalent: "")
            item.target = self
            item.isEnabled = saved || (!currentIsPrivate && !isFull)
            menu.addItem(item)
        }

        menu.addItem(keepAliveLimitItem())

        let engines = NSMenu()
        for engine in SearchEngine.allCases {
            let item = NSMenuItem(title: engine.displayName, action: #selector(menuSearchEngine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = engine.rawValue
            item.state = engine == s.searchEngine ? .on : .off
            engines.addItem(item)
        }
        let engineItem = NSMenuItem(title: "Search Engine", action: nil, keyEquivalent: "")
        engineItem.submenu = engines
        menu.addItem(engineItem)
        menu.addItem(.separator())

        addDownloadItems(to: menu)

        // Unobtrusive RAM readout (evaluated only when the menu opens).
        let mem = NSMenuItem(title: "App memory: \(MemoryReporter.formattedFootprint())", action: nil, keyEquivalent: "")
        mem.isEnabled = false
        menu.addItem(mem)
        let pagesNote = NSMenuItem(title: "Pages use separate WebKit processes (not included)", action: nil, keyEquivalent: "")
        pagesNote.isEnabled = false
        menu.addItem(pagesNote)
        let live = NSMenuItem(title: "Live web views: \(tabManager.liveWebViewCount) · Tabs: \(tabManager.tabs.count)",
                              action: nil, keyEquivalent: "")
        live.isEnabled = false
        menu.addItem(live)
        if host?.isHotKeyRegistered == false {
            let hk = NSMenuItem(title: "Hotkey ⌘⌥B unavailable (in use by another app)", action: nil, keyEquivalent: "")
            hk.isEnabled = false
            menu.addItem(hk)
        }
        menu.addItem(.separator())

        menu.addItem(favoritesItem())
        let history = NSMenuItem(title: "History…", action: #selector(openHistory), keyEquivalent: "")
        history.target = self
        menu.addItem(history)
        let clear = NSMenuItem(title: "Clear History…", action: #selector(clearHistory), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)

        let about = NSMenuItem(title: "About PerchBrowser…", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        let version = NSMenuItem(title: "Version \(AppInfo.version)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit PerchBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        menu.addItem(quit)
        return menu
    }

    /// "Favorites ▸", one row per favorite with Open and Remove. Long lists show the first 30 and point to ⌘K.
    private func favoritesItem() -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let all = FavoritesStore.shared.all
        if all.isEmpty {
            let none = NSMenuItem(title: "No favorites yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            submenu.addItem(none)
        } else {
            let shown = all.prefix(BrowserContentViewController.menuFavoriteLimit)
            for fav in shown {
                guard let url = URL(string: fav.url) else { continue }
                let row = NSMenuItem(title: fav.title, action: nil, keyEquivalent: "")
                row.toolTip = fav.url
                let actions = NSMenu()
                let open = NSMenuItem(title: "Open in New Tab", action: #selector(openFavorite(_:)), keyEquivalent: "")
                open.target = self
                open.representedObject = url
                actions.addItem(open)
                let remove = NSMenuItem(title: "Remove from Favorites", action: #selector(removeFavorite(_:)),
                                        keyEquivalent: "")
                remove.target = self
                remove.representedObject = url
                actions.addItem(remove)
                row.submenu = actions
                submenu.addItem(row)
            }
            if all.count > shown.count {
                submenu.addItem(.separator())
                let more = NSMenuItem(title: "\(all.count - shown.count) more: find them with ⌘K", action: nil,
                                      keyEquivalent: "")
                more.isEnabled = false
                submenu.addItem(more)
            }
        }
        let item = NSMenuItem(title: "Favorites", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private static let menuFavoriteLimit = 30

    @objc private func toggleFavorite() {
        guard let webView = tabManager.liveWebView,
              !tabManager.navigationHandler.isShowingWarning(for: webView),
              let url = webView.url else { return }
        let store = FavoritesStore.shared
        if store.contains(url) {
            store.remove(url: url)
        } else if !webView.isPrivateSession {
            if !store.add(url: url, title: webView.title ?? "") { NSSound.beep() }
        }
    }

    @objc private func openFavorite(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        openInNewTab(url)
    }

    @objc private func removeFavorite(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        FavoritesStore.shared.remove(url: url)
    }

    /// "Background Tabs Limit ▸ 1…8", with a RAM note: every tab kept running holds its own web process.
    private func keepAliveLimitItem() -> NSMenuItem {
        let limit = Settings.shared.maxKeptAliveTabs
        let inUse = tabManager.keptAliveCount

        let submenu = NSMenu()
        submenu.autoenablesItems = false

        func note(_ text: String) -> NSMenuItem {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
        submenu.addItem(note("Each background tab keeps its own web process"))
        submenu.addItem(note("running, so RAM use grows with this number."))
        submenu.addItem(note("In use: \(inUse) of \(limit)"))
        submenu.addItem(.separator())

        for n in 1...Config.maxKeptAliveLimit {
            let item = NSMenuItem(title: n == 1 ? "1 tab" : "\(n) tabs",
                                  action: #selector(menuKeepAliveLimit(_:)), keyEquivalent: "")
            item.target = self
            item.tag = n
            item.state = n == limit ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        submenu.addItem(note("Lowering it keeps tabs already marked;"))
        submenu.addItem(note("unmark them with right-click on the tab."))

        let item = NSMenuItem(title: "Background Tabs Limit: \(limit)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private func opacityItem() -> NSMenuItem {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        let label = NSTextField(labelWithString: "Opacity")
        label.font = .menuFont(ofSize: 13)
        label.frame = NSRect(x: 21, y: 5, width: 55, height: 18)
        let slider = NSSlider(value: Settings.shared.opacity, minValue: Config.minOpacity, maxValue: 1.0,
                              target: self, action: #selector(opacityChanged(_:)))
        slider.isContinuous = true
        slider.frame = NSRect(x: 80, y: 4, width: 120, height: 20)
        container.addSubview(label)
        container.addSubview(slider)
        let item = NSMenuItem()
        item.view = container
        return item
    }

    @objc private func menuAlwaysOnTop() { Settings.shared.alwaysOnTop.toggle(); applyAndRefresh() }
    @objc private func menuHideTitleBar() { Settings.shared.hideTitleBar.toggle(); applyAndRefresh() }
    @objc private func menuRememberFrame() { Settings.shared.rememberFrame.toggle(); applyAndRefresh() }
    @objc private func menuSnap() { Settings.shared.snapToEdges.toggle(); applyAndRefresh() }

    @objc private func menuOpenAtLogin() {
        // LoginItem may show alerts; keep the transient popover open while they are up.
        host?.modalWillBegin()
        LoginItem.toggle()
        host?.modalDidEnd()
    }
    @objc private func opacityChanged(_ slider: NSSlider) { Settings.shared.opacity = slider.doubleValue; host?.settingsDidChange() }

    @objc private func menuKeepAliveLimit(_ item: NSMenuItem) {
        Settings.shared.maxKeptAliveTabs = item.tag
    }

    @objc private func menuSearchEngine(_ item: NSMenuItem) {
        if let raw = item.representedObject as? String, let engine = SearchEngine(rawValue: raw) {
            Settings.shared.searchEngine = engine
        }
    }

    /// "Downloads" section, shown only while something is downloading or was downloaded this session.
    /// Progress is a snapshot taken when the menu opens.
    private func addDownloadItems(to menu: NSMenu) {
        let handler = tabManager.navigationHandler
        let active = handler.activeDownloadsSnapshot
        let recent = handler.recentDownloads
        guard !active.isEmpty || !recent.isEmpty else { return }

        let header = NSMenuItem(title: "Downloads", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        for download in active {
            let percent = download.fraction.map { " — \(Int($0 * 100))%" } ?? " — downloading…"
            let item = NSMenuItem(title: download.name + percent, action: nil, keyEquivalent: "")
            item.image = symbol("arrow.down.circle", "Downloading")
            item.isEnabled = false
            menu.addItem(item)
        }
        for url in recent {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(revealDownload(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.image = symbol("doc", "Downloaded file")
            item.toolTip = "Show in Finder"
            menu.addItem(item)
        }
        menu.addItem(.separator())
    }

    @objc private func revealDownload(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent()) // moved or deleted: open the folder
        }
    }

    private func applyAndRefresh() {
        host?.settingsDidChange()
        refreshChromeContents()
    }

    @objc private func openSettings() { host?.showSettings() }

    @objc private func openHistory() { host?.showHistory() }

    /// The open tabs as quick-switcher rows, in tab-strip order.
    func openTabItems() -> [QuickSwitcherItem] {
        tabManager.tabs.enumerated().map { index, tab in
            QuickSwitcherItem(id: "tab-\(tab.id)", target: .tab(index), title: tab.displayTitle,
                              subtitle: tab.url?.absoluteString ?? "", isOpenTab: true)
        }
    }

    func selectTab(at index: Int) {
        tabManager.select(index)
    }

    /// Opens a suggestion from the address bar. Resigning first responder ends editing even when the current tab is
    /// idle-suspended (`liveWebView == nil`), so `addressBar.display` always updates.
    private func pickSuggestion(_ item: QuickSwitcherItem) {
        addressBar.hideSuggestions()
        view.window?.makeFirstResponder(nil)
        switch item.target {
        case .tab(let index):
            tabManager.select(index)
            addressBar.display(tabManager.selectedTab.url)
        case .page(let url):
            tabManager.navigate(to: url)
            addressBar.display(url)
        }
        focusWebView()
    }

    /// Opens a page picked from the History window in a new tab.
    func openInNewTab(_ url: URL) {
        if tabManager.newTab(url: url) { refreshChromeContents() } else { NSSound.beep() }
    }

    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear all browsing history?"
        alert.informativeText = "This removes every recorded visit. It cannot be undone."
        alert.addButton(withTitle: "Clear History")
        alert.addButton(withTitle: "Cancel")
        host?.modalWillBegin()
        let response = alert.runModal()
        host?.modalDidEnd()
        if response == .alertFirstButtonReturn {
            HistoryStore.shared.clear()
        }
    }

    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "PerchBrowser"
        alert.informativeText = "Version \(AppInfo.version)\n\nA lightweight menu bar browser built on the system WebKit."
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "View on GitHub")
        host?.modalWillBegin() // keep the transient popover open while the alert is up
        let response = alert.runModal()
        host?.modalDidEnd()
        guard response == .alertSecondButtonReturn else { return }
        if !tabManager.newTab(url: AppInfo.repositoryURL) { tabManager.navigate(to: AppInfo.repositoryURL) }
    }
}

// MARK: - TabManagerDelegate

extension BrowserContentViewController: TabManagerDelegate {
    func tabManagerDidChange(_ manager: TabManager) {
        stateDidChange()
    }

    func tabManager(_ manager: TabManager, didMaterialize webView: WKWebView) {
        _ = view
        closeReaderMode()
        overlay.hide()
        lastFailedURL = nil
        if isFindOpen { findBar.close() }
        webContainer.addSubview(webView)
        applyStoredZoom(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            webView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            webView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
        ])
        if !addressBar.isFocused { view.window?.makeFirstResponder(webView) }
    }

    func tabManager(_ manager: TabManager, willDiscard webView: WKWebView) {
        // Drop the view from the hierarchy; the manager releases the last strong reference right after.
        closeReaderMode()
        webView.removeFromSuperview()
    }
}

// MARK: - WebNavigationHandlerDelegate

extension BrowserContentViewController: WebNavigationHandlerDelegate {
    func navigationHandlerDidStartNavigation() {
        closeReaderMode()
        if !overlay.isHidden { overlay.hide() }
    }

    func navigationHandler(didFailWith message: String, failingURL: URL?) {
        lastFailedURL = failingURL
        overlay.show(message: "Couldn’t load the page.\n\(message)", buttonTitle: "Retry") { [weak self] in
            guard let self else { return }
            self.overlay.hide()
            if let url = self.lastFailedURL { self.tabManager.liveWebView?.load(URLRequest(url: url)) }
            else { self.tabManager.liveWebView?.reload() }
        }
    }

    func navigationHandlerModalWillBegin() { host?.modalWillBegin() }
    func navigationHandlerModalDidEnd() { host?.modalDidEnd() }

    func navigationHandlerWebContentDidTerminate() {
        lastFailedURL = nil
        overlay.show(message: "This page stopped working.\nmacOS may have closed it to free memory.",
                     buttonTitle: "Reload") { [weak self] in
            guard let self, let webView = self.tabManager.liveWebView else { return }
            self.overlay.hide()
            if webView.url == nil, let url = self.tabManager.selectedTab.url {
                webView.load(URLRequest(url: url))
            } else {
                webView.reload()
            }
        }
    }
}
