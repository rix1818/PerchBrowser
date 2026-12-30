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
    private var blocklistsObserver: NSObjectProtocol?
    private var profileRemovalObserver: NSObjectProtocol?

    private enum Persist { case now, coalesced, skip }
    private var pendingPersist: DispatchWorkItem?

    /// The web view on screen (nil while suspended). Background tabs never drive the UI.
    var liveWebView: WKWebView? { foreground?.webView }
    var liveWebViewCount: Int { (foreground == nil ? 0 : 1) + background.count }

    var selectedTab: Tab { tabs[selectedIndex] }
    var canAddTab: Bool { tabs.count < Config.maxTabs }
    var keptAliveCount: Int { tabs.filter(\.keepAlive).count }

    /// Restores tab METADATA only. No web view is created until the UI first asks (`ensureLive`).
    init() {
        restoreFromSettings()
        // Phase 5 retired the app-wide Private Mode switch. If it was on, open a private tab for the user.
        if Settings.shared.consumeLegacyPrivateMode(), canAddTab {
            tabs.append(Tab(profileID: ProfileStore.privateID))
            selectedIndex = tabs.count - 1
        }
        ProfileStore.shared.noteOpenTabs(tabs.map(\.profileID))
        navigationHandler.isForeground = { [weak self] webView in self?.foreground?.webView === webView }
        navigationHandler.onBackgroundProcessTerminated = { [weak self] webView in
            self?.releaseTerminatedBackground(webView)
        }
        // Blocklists finish compiling in the background, and their switches can change: live pages follow.
        blocklistsObserver = NotificationCenter.default.addObserver(forName: Blocklists.didChange, object: nil,
                                                                    queue: .main) { [weak self] _ in
            self?.reinstallBlocklists()
        }
        // Deleting a named profile closes its tabs first. Delivered synchronously, so this runs before its data is removed.
        profileRemovalObserver = NotificationCenter.default.addObserver(forName: ProfileStore.willRemove,
                                                                        object: ProfileStore.shared,
                                                                        queue: nil) { [weak self] note in
            guard let id = note.userInfo?["id"] as? UUID else { return }
            self?.closeTabs(withProfile: id)
        }
    }

    deinit {
        if let blocklistsObserver { NotificationCenter.default.removeObserver(blocklistsObserver) }
        if let profileRemovalObserver { NotificationCenter.default.removeObserver(profileRemovalObserver) }
    }

    /// Re-applies the content-blocking rule lists and user scripts to the web views that already exist.
    /// Pages pick up the change on their next load.
    private func reinstallBlocklists() {
        if let webView = liveWebView {
            Blocklists.install(into: webView.configuration.userContentController, host: webView.url?.host,
                               isPrivate: webView.isPrivateSession)
            WebViewFactory.installUserScripts(into: webView.configuration.userContentController,
                                              host: webView.url?.host)
        }
        background.values.forEach {
            Blocklists.install(into: $0.webView.configuration.userContentController, host: $0.webView.url?.host,
                               isPrivate: $0.webView.isPrivateSession)
            WebViewFactory.installUserScripts(into: $0.webView.configuration.userContentController,
                                              host: $0.webView.url?.host)
        }
    }

    private func restoreFromSettings() {
        let settings = Settings.shared
        tabs = settings.savedTabs.prefix(Config.maxTabs).map {
            let tab = Tab(url: $0.url.flatMap(URL.init(string:)), title: $0.title,
                          profileID: Self.profileID(fromSaved: $0.profile))
            tab.keepAlive = $0.keepAlive ?? false
            return tab
        }
        if tabs.isEmpty { tabs = [Tab()] }
        selectedIndex = min(max(0, settings.savedSelectedIndex), tabs.count - 1)
    }

    /// The profile a saved tab belongs to. A profile that no longer exists, and the private id (which is never saved),
    /// fall back to Default.
    private static func profileID(fromSaved saved: String?) -> UUID {
        guard let saved, let id = UUID(uuidString: saved), id != ProfileStore.privateID,
              ProfileStore.shared.exists(id) else { return ProfileStore.defaultID }
        return id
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
        let webView = WebViewFactory.makeWebView(profileID: tab.profileID)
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
        webView.removeFromSuperview()
    }

    private func releaseAllBackground(captureState: Bool) {
        background.values.forEach { destroy($0, captureState: captureState) }
        background.removeAll()
    }

    /// Memory-pressure policy: stops every kept-alive tab running off screen. They stay marked and keep their
    /// state, so each one resumes (and runs in background again) the next time the user opens it.
    func releaseBackgroundForMemoryPressure() {
        guard !background.isEmpty else { return }
        releaseAllBackground(captureState: true)
        changed(.skip)
    }

    /// A parked tab whose web process died is turned back into a plain suspended tab instead of being reloaded.
    private func releaseTerminatedBackground(_ webView: WKWebView) {
        guard let entry = background.first(where: { $0.value.webView === webView }) else { return }
        background[entry.key] = nil
        destroy(entry.value, captureState: true)
        changed(.skip)
    }

    /// Idle policy: the UI has been hidden for the timeout in `Settings.effectiveIdleInterval`.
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

    /// Opens a tab. Without `profileID` it joins the profile of the tab it is opened from.
    @discardableResult
    func newTab(url: URL? = nil, profileID: UUID? = nil) -> Bool {
        guard canAddTab else { return false }
        let profile = profileID ?? selectedTab.profileID
        suspendForeground(discard: false)
        isIdleSuspended = false
        tabs.append(Tab(url: url, profileID: profile))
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
        endPrivateSessionIfUnused()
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

    // MARK: Profiles

    /// Moves the tab at `index` into `profileID`. Its web view is recreated, because a web view keeps its data store
    /// for life. The tab reloads its current address with a fresh back/forward history.
    func setProfile(_ profileID: UUID, at index: Int) {
        guard tabs.indices.contains(index), ProfileStore.shared.exists(profileID) else { return }
        let tab = tabs[index]
        guard tab.profileID != profileID else { return }

        let onScreen = index == selectedIndex && foreground != nil
        if onScreen {
            suspendForeground(discard: true) // keeps the current address in `tab.url`
        } else if let parked = background.removeValue(forKey: tab.id) {
            destroy(parked, captureState: false)
        }
        tab.profileID = profileID
        tab.interactionState = nil
        if onScreen {
            materialize(selectedTab)
        } else if tab.keepAlive && index != selectedIndex {
            startInBackground(tab)
        }
        endPrivateSessionIfUnused()
        changed()
    }

    /// Closes every tab in `profileID`. Used when a named profile is deleted.
    func closeTabs(withProfile profileID: UUID) {
        navigationHandler.closePopups { $0.configuration.websiteDataStore.identifier == profileID }
        guard tabs.contains(where: { $0.profileID == profileID }) else { return }
        let hadForeground = foreground != nil
        let selectedID = selectedTab.id
        if selectedTab.profileID == profileID { suspendForeground(discard: true) }
        for tab in tabs where tab.profileID == profileID {
            if let parked = background.removeValue(forKey: tab.id) { destroy(parked, captureState: false) }
        }
        tabs.removeAll { $0.profileID == profileID }
        if tabs.isEmpty { tabs = [Tab()] }

        if let kept = tabs.firstIndex(where: { $0.id == selectedID }) {
            selectedIndex = kept
        } else {
            selectedIndex = min(selectedIndex, tabs.count - 1)
            isIdleSuspended = false
        }
        if hadForeground && foreground == nil && !isIdleSuspended { materialize(selectedTab) }
        endPrivateSessionIfUnused()
        changed()
    }

    /// Ends the private session once no private tab is left: its data is erased and its exceptions are dropped.
    private func endPrivateSessionIfUnused() {
        guard !tabs.contains(where: \.isPrivate) else { return }
        navigationHandler.closePopups { $0.isPrivateSession }
        ProfileStore.shared.endPrivateSession()
    }

    // MARK: Observation (5 tiny KVO tokens per live web view)

    /// Off-screen (kept-alive) tabs only update their title in the tab strip; their URL is saved but not
    /// shown, and their loading / back-forward state never drives the chrome.
    private func observe(_ live: LiveTab) {
        let tab = live.tab
        live.observations = [
            live.webView.observe(\.title) { [weak self, weak tab] wv, _ in
                tab?.title = wv.title ?? ""
                self?.changed(.coalesced)
            },
            live.webView.observe(\.url) { [weak self, weak tab] wv, _ in
                if let url = wv.url { tab?.url = url }
                guard let self else { return }
                if self.isOnScreen(wv) { self.changed(.coalesced) } else { self.schedulePersist() }
            },
            live.webView.observe(\.canGoBack) { [weak self] wv, _ in self?.chromeStateChanged(wv) },
            live.webView.observe(\.canGoForward) { [weak self] wv, _ in self?.chromeStateChanged(wv) },
            live.webView.observe(\.isLoading) { [weak self] wv, _ in self?.chromeStateChanged(wv) },
        ]
    }

    private func isOnScreen(_ webView: WKWebView) -> Bool { foreground?.webView === webView }

    private func chromeStateChanged(_ webView: WKWebView) {
        if isOnScreen(webView) { changed(.skip) }
    }

    private func changed(_ persist: Persist = .now) {
        switch persist {
        case .now: flushPendingPersist(force: true)
        case .coalesced: schedulePersist()
        case .skip: break
        }
        ProfileStore.shared.noteOpenTabs(tabs.map(\.profileID))
        delegate?.tabManagerDidChange(self)
    }

    private func schedulePersist() {
        guard pendingPersist == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.flushPendingPersist() }
        pendingPersist = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.tabPersistDelay, execute: item)
    }

    /// Writes the tab list now if a coalesced write is pending (or always, with `force`). Called at quit too.
    func flushPendingPersist(force: Bool = false) {
        guard force || pendingPersist != nil else { return }
        pendingPersist?.cancel()
        pendingPersist = nil
        persistTabs()
    }

    /// Saves every tab except private ones: a private tab must not survive a restart.
    private func persistTabs() {
        let settings = Settings.shared
        let persisted = tabs.filter { !$0.isPrivate }
        settings.savedTabs = persisted.map {
            SavedTab(url: $0.url?.absoluteString, title: $0.title, keepAlive: $0.keepAlive ? true : nil,
                     profile: $0.profileID == ProfileStore.defaultID ? nil : $0.profileID.uuidString)
        }
        settings.savedSelectedIndex = persisted.firstIndex { $0 === selectedTab }
            ?? max(0, min(selectedIndex, persisted.count - 1))
    }
}
