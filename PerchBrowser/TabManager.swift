import WebKit

protocol TabManagerDelegate: AnyObject {
    /// Tab list, selection, or any tab's title/url changed.
    func tabManagerDidChange(_ manager: TabManager)
    /// The foreground web view was created or re-attached; the UI must show it.
    func tabManager(_ manager: TabManager, didMaterialize webView: WKWebView)
    /// The foreground web view is leaving the screen; the UI must drop every reference to it.
    func tabManager(_ manager: TabManager, willDiscard webView: WKWebView)
}

/// Owns the tab list and every `WKWebView` PerchBrowser keeps alive.
///
/// ┌────────────────────────── MEMORY TRADEOFF ──────────────────────────┐
/// │ Suspending inactive tabs saves the most RAM, but reactivating one   │
/// │ re-runs the page's JS from the restored `interactionState`.         │
/// │ Keeping the FOREGROUND tab live costs one web process worth of RAM  │
/// │ but preserves an instant reopen (scroll, forms, logged-in view).    │
/// │ A tab the user marks "keep running in background" costs one more    │
/// │ web process, on purpose; the user caps it (`Settings.maxKeptAliveTabs`). │
/// └─────────────────────────────────────────────────────────────────────┘
///
/// LIVE-WEBVIEW RULES
///  - Foreground: at most ONE web view, the selected tab, attached to the UI (`foreground`).
///  - Background: only tabs marked `keepAlive`. Their web view keeps running while detached from the UI
///    (`background`, keyed by tab id). A tab is in at most one of the two places.
///  - Every other tab is suspended: a plain `Tab` holding URL + `interactionState`, no web view.
///
/// Every path that releases a web view goes through `suspendForeground` (park or suspend) or `destroy`.
final class TabManager {
    /// A web view plus the KVO tokens that mirror its title and URL into its tab.
    private final class LiveTab {
        let tab: Tab
        let webView: WKWebView
        var observations: [NSKeyValueObservation] = []

        init(tab: Tab, webView: WKWebView) {
            self.tab = tab
            self.webView = webView
        }
    }

    private(set) var tabs: [Tab] = []
    private(set) var selectedIndex = 0
    /// True when the foreground tab was suspended by the idle timer (UI shows "tap to reload").
    private(set) var isIdleSuspended = false

    /// The one web view on screen. Nil while the selected tab is suspended or parked.
    private var foreground: LiveTab?
    /// Tabs marked keep-alive whose web view is running off screen, keyed by tab id.
    private var background: [UUID: LiveTab] = [:]

    let navigationHandler = WebNavigationHandler()
    weak var delegate: TabManagerDelegate?

    /// The web view on screen (nil while suspended). Background tabs never drive the UI.
    var liveWebView: WKWebView? { foreground?.webView }
    var liveWebViewCount: Int { (foreground == nil ? 0 : 1) + background.count }

    var selectedTab: Tab { tabs[selectedIndex] }
    var canAddTab: Bool { tabs.count < Config.maxTabs }
    var keptAliveCount: Int { tabs.filter(\.keepAlive).count }

    /// Restores tab METADATA only. No web view is created until the UI first asks (`ensureLive`).
    init() {
        restoreFromSettings()
        navigationHandler.isForeground = { [weak self] webView in self?.foreground?.webView === webView }
    }

    private func restoreFromSettings() {
        let settings = Settings.shared
        if settings.privateMode {
            tabs = [Tab()]
            selectedIndex = 0
            return
        }
        tabs = settings.savedTabs.prefix(Config.maxTabs).map {
            let tab = Tab(url: $0.url.flatMap(URL.init(string:)), title: $0.title)
            tab.keepAlive = $0.keepAlive ?? false
            return tab
        }
        if tabs.isEmpty { tabs = [Tab()] }
        selectedIndex = min(max(0, settings.savedSelectedIndex), tabs.count - 1)
    }

    // MARK: Live web view lifecycle

    /// Creates the foreground web view if needed (first open, or after idle suspension).
    func ensureLive() {
        isIdleSuspended = false
        if foreground == nil { materialize(selectedTab) }
    }

    /// Puts the selected tab on screen. Reuses its parked web view when it has one; otherwise creates it.
    private func materialize(_ tab: Tab) {
        precondition(foreground == nil, "A foreground web view already exists; suspend it first")

        let live: LiveTab
        let isNew: Bool
        if let parked = background.removeValue(forKey: tab.id) {
            live = parked
            isNew = false
        } else {
            live = makeLive(for: tab)
            isNew = true
        }
        foreground = live
        delegate?.tabManager(self, didMaterialize: live.webView)

        if isNew { restoreContent(of: live) }
    }

    /// Creates a web view for `tab` with our delegates and KVO mirroring. It is not attached anywhere yet.
    private func makeLive(for tab: Tab) -> LiveTab {
        let webView = WebViewFactory.makeWebView()
        webView.navigationDelegate = navigationHandler
        webView.uiDelegate = navigationHandler
        let live = LiveTab(tab: tab, webView: webView)
        observe(live)
        return live
    }

    /// Loads the tab's saved state, or its URL when there is no saved state yet.
    private func restoreContent(of live: LiveTab) {
        if let state = live.tab.interactionState {
            live.webView.interactionState = state
        } else {
            live.webView.load(URLRequest(url: live.tab.url ?? Config.homeURL))
        }
    }

    /// Takes the foreground web view off screen. The UI drops it; the caller decides what happens to it.
    @discardableResult
    private func detachForeground() -> LiveTab? {
        guard let live = foreground else { return nil }
        delegate?.tabManager(self, willDiscard: live.webView)
        live.webView.removeFromSuperview()
        foreground = nil
        return live
    }

    /// Moves the selected tab off screen. A keep-alive tab is parked and keeps running; any other tab is
    /// destroyed, after saving its state, unless `discard` says the tab is going away for good.
    private func suspendForeground(discard: Bool) {
        guard let live = foreground else { return }
        detachForeground()
        if live.tab.keepAlive && !discard {
            background[live.tab.id] = live
        } else {
            destroy(live, captureState: !discard)
        }
    }

    /// ── SINGLE-LIVE-WEBVIEW RELEASE ──
    /// Serializes state, then drops the last strong reference so the web view (and its WebContent process)
    /// deallocates. Call only after the web view is off screen.
    private func destroy(_ live: LiveTab, captureState: Bool) {
        let tab = live.tab
        let webView = live.webView
        tab.interactionState = captureState ? webView.interactionState : nil
        if let url = webView.url { tab.url = url }
        if let title = webView.title, !title.isEmpty { tab.title = title }

        live.observations.forEach { $0.invalidate() }
        live.observations.removeAll()

        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllUserScripts()
        webView.removeFromSuperview()
    }

    private func releaseAllBackground() {
        background.values.forEach { destroy($0, captureState: false) }
        background.removeAll()
    }

    /// Idle policy: the UI has been hidden for `Config.idleSuspendInterval`.
    /// A keep-alive tab is parked, not unloaded, so there is nothing for the user to reload.
    func suspendForIdle() {
        guard let live = foreground else { return }
        let keepsRunning = live.tab.keepAlive
        suspendForeground(discard: false)
        isIdleSuspended = !keepsRunning
        delegate?.tabManagerDidChange(self)
    }

    // MARK: Keep running in background

    /// Marks or unmarks the tab at `index` as "keep running in background". Returns false when the cap is reached.
    @discardableResult
    func setKeepAlive(_ on: Bool, at index: Int) -> Bool {
        guard tabs.indices.contains(index) else { return false }
        let tab = tabs[index]
        guard tab.keepAlive != on else { return true }

        if on {
            guard keptAliveCount < Settings.shared.maxKeptAliveTabs else { return false }
            tab.keepAlive = true
            // Start it now, off screen, so it is already running when the user switches away.
            startInBackground(tab)
        } else {
            tab.keepAlive = false
            if let parked = background.removeValue(forKey: tab.id) {
                destroy(parked, captureState: true) // keep its state so a later reopen resumes
            }
        }
        changed()
        return true
    }

    /// Called once at launch: starts every tab that was marked keep-alive, off screen, so it runs
    /// without waiting for the popover to open.
    func startKeptAliveTabs() {
        tabs.filter(\.keepAlive).forEach(startInBackground)
    }

    /// Loads `tab` into a parked web view. No-op if it is already on screen or already parked.
    private func startInBackground(_ tab: Tab) {
        guard background[tab.id] == nil, foreground?.tab !== tab else { return }
        let live = makeLive(for: tab)
        restoreContent(of: live)
        background[tab.id] = live
    }

    // MARK: Tab operations

    @discardableResult
    func newTab(url: URL? = nil) -> Bool {
        guard canAddTab else { return false }
        suspendForeground(discard: false)
        isIdleSuspended = false
        tabs.append(Tab(url: url))
        selectedIndex = tabs.count - 1
        materialize(selectedTab)
        changed()
        return true
    }

    func select(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        if index == selectedIndex && foreground != nil { return }
        suspendForeground(discard: false)
        isIdleSuspended = false
        selectedIndex = index
        materialize(selectedTab)
        changed()
    }

    func selectNext() { select((selectedIndex + 1) % tabs.count) }
    func selectPrevious() { select((selectedIndex - 1 + tabs.count) % tabs.count) }

    func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        let closed = tabs[index]
        let wasSelected = index == selectedIndex
        if wasSelected {
            suspendForeground(discard: true)
        } else if let parked = background.removeValue(forKey: closed.id) {
            destroy(parked, captureState: false)
        }
        tabs.remove(at: index)

        if tabs.isEmpty {
            tabs = [Tab()]
            selectedIndex = 0
        } else if wasSelected {
            selectedIndex = min(index, tabs.count - 1)
        } else if index < selectedIndex {
            selectedIndex -= 1
        }
        if wasSelected && !isIdleSuspended { materialize(selectedTab) }
        changed()
    }

    func navigate(to url: URL) {
        if let webView = liveWebView {
            webView.load(URLRequest(url: url))
            return
        }
        if let parked = background[selectedTab.id] {
            parked.webView.load(URLRequest(url: url))
        } else {
            selectedTab.url = url
            selectedTab.interactionState = nil
        }
        ensureLive()
    }

    // MARK: Private mode

    /// Switching modes swaps the data store: it starts a FRESH session instead of migrating state.
    func setPrivateMode(_ on: Bool) {
        suspendForeground(discard: true)
        releaseAllBackground()
        Settings.shared.privateMode = on
        WebViewFactory.privateModeDidChange()
        isIdleSuspended = false
        restoreFromSettings()
        materialize(selectedTab)
        changed()
    }

    // MARK: Observation (4 tiny KVO tokens per live web view)

    private func observe(_ live: LiveTab) {
        let tab = live.tab
        live.observations = [
            live.webView.observe(\.title) { [weak self, weak tab] wv, _ in
                tab?.title = wv.title ?? ""
                self?.changed()
            },
            live.webView.observe(\.url) { [weak self, weak tab] wv, _ in
                if let url = wv.url { tab?.url = url }
                self?.changed()
            },
            live.webView.observe(\.canGoBack) { [weak self] _, _ in self?.changed(persist: false) },
            live.webView.observe(\.canGoForward) { [weak self] _, _ in self?.changed(persist: false) },
            live.webView.observe(\.isLoading) { [weak self] _, _ in self?.changed(persist: false) },
        ]
    }

    private func changed(persist: Bool = true) {
        if persist { persistTabs() }
        delegate?.tabManagerDidChange(self)
    }

    /// Never writes tab data while private. The persistent tab list is kept intact for when the user leaves private mode.
    private func persistTabs() {
        let settings = Settings.shared
        guard !settings.privateMode else { return }
        settings.savedTabs = tabs.map {
            SavedTab(url: $0.url?.absoluteString, title: $0.title, keepAlive: $0.keepAlive ? true : nil)
        }
        settings.savedSelectedIndex = selectedIndex
    }
}
