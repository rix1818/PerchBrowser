import AppKit
import UserNotifications
import WebKit

protocol WebNavigationHandlerDelegate: AnyObject {
    func navigationHandlerDidStartNavigation()
    func navigationHandler(didFailWith message: String, failingURL: URL?)
    /// Modal UI (JS alerts, file panel, popup window) is about to run; the popover must not auto-dismiss meanwhile.
    func navigationHandlerModalWillBegin()
    func navigationHandlerModalDidEnd()
    /// The on-screen page's WebContent process died (crash, or killed by macOS to free memory).
    func navigationHandlerWebContentDidTerminate()
}

/// One shared navigation/UI/download delegate for every web view (only one is alive at a time).
///
/// Core rule: keep ALL http/https navigation inside the app.
final class WebNavigationHandler: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, NSWindowDelegate {
    weak var delegate: WebNavigationHandlerDelegate?

    /// True only for the web view on screen. Kept-alive tabs run off screen, so their errors and
    /// JS dialogs must not show up over the tab the user is looking at.
    var isForeground: (WKWebView) -> Bool = { _ in true }

    /// A kept-alive tab's WebContent process died off screen. Its owner should release the web view rather
    /// than reload it: under memory pressure an immediate reload just gets killed again.
    var onBackgroundProcessTerminated: (WKWebView) -> Void = { _ in }

    /// The on-screen page finished loading (used to restore the zoom remembered for its site).
    var onPageFinished: ((WKWebView) -> Void)?

    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private var activeDownloads: [ObjectIdentifier: WKDownload] = [:]
    private var popups: [PopupWindow] = []

    /// HTTPS-only mode: hosts the user chose to open over plain HTTP. Kept in memory, so it lasts until quit.
    private var httpExemptHosts: Set<String> = []
    /// HTTPS upgrades in flight: upgraded https URL (absolute string) → the original http URL.
    private var pendingUpgrades: [String: URL] = [:]
    /// Hosts currently being upgraded. A plain-HTTP request for one of them means the server bounced us back to http.
    private var upgradingHosts: Set<String> = []
    /// The http URL the warning page is rendered for. Its base URL is http, so the policy callback must not
    /// try to upgrade it (that would loop). Cleared as soon as the warning page finishes loading.
    private var warningBaseURL: URL?

    /// The http URL each web view's warning page is about. Only a user click on that page may act on it (see
    /// `decidePolicyFor`): a page's own script or redirect must not be able to exempt a host from HTTPS-only.
    private var warningTargets: [ObjectIdentifier: URL] = [:]

    func isShowingWarning(for webView: WKWebView) -> Bool {
        warningTargets[ObjectIdentifier(webView)] != nil
    }

    /// Scheme used by the links on the HTTPS warning page. Never reaches the network.
    private static let warningScheme = "perch-action"

    /// Finished downloads, newest first (capped), listed in the ••• menu.
    private(set) var recentDownloads: [URL] = []
    private let maxRecentDownloads = 5

    /// Last host whose blocklists and custom scripts were installed on each web view, to skip reinstalling on
    /// same-host navigations.
    /// Weak keys: a new web view never inherits an entry from a freed one.
    private let installedHost = NSMapTable<WKWebView, NSString>.weakToStrongObjects()

    /// Only a real .app bundle can post notifications; under `swift run` / tests this stays nil.
    private lazy var notifier: DownloadNotifier? =
        Bundle.main.bundleURL.pathExtension == "app" ? DownloadNotifier() : nil

    struct ActiveDownload {
        let name: String
        /// nil while the server has not sent a size.
        let fraction: Double?
    }

    /// Snapshot for the ••• menu (evaluated only when it opens).
    var activeDownloadsSnapshot: [ActiveDownload] {
        activeDownloads.compactMap { id, download -> ActiveDownload? in
            guard let destination = downloadDestinations[id] else { return nil }
            let progress = download.progress
            return ActiveDownload(name: destination.lastPathComponent,
                                  fraction: progress.totalUnitCount > 0 ? progress.fractionCompleted : nil)
        }.sorted { $0.name < $1.name }
    }

    private func isPopup(_ webView: WKWebView) -> Bool { popups.contains { $0.webView === webView } }

    /// Closes every open popup whose web view matches `predicate`. Used when a private session ends or a named
    /// profile is deleted, so popups do not outlive the data store they inherited from their opener.
    func closePopups(where predicate: (WKWebView) -> Bool) {
        for popup in popups where predicate(popup.webView) {
            popup.close()
        }
    }

    /// Dialogs and file panels may only appear for the page on screen or for a popup the user is looking at.
    private func canShowUI(for webView: WKWebView) -> Bool { isForeground(webView) || isPopup(webView) }

    // MARK: Policy

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.preferredContentMode = .desktop

        guard let url = navigationAction.request.url else {
            decisionHandler(.allow, preferences)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""

        // Buttons on the HTTPS warning page. Accepted only for a click (not a script or redirect) on the main frame,
        // and only while a warning is actually showing for this web view. Each warning is used once.
        if scheme == Self.warningScheme {
            decisionHandler(.cancel, preferences)
            let target = warningTargets.removeValue(forKey: ObjectIdentifier(webView))
            let fromWarningPage = navigationAction.targetFrame?.isMainFrame == true
                && navigationAction.navigationType == .linkActivated
            if fromWarningPage, let target {
                DispatchQueue.main.async { self.handleWarningAction(url, target: target, in: webView) }
            }
            return
        }

        // True external schemes are the only thing allowed to leave the app.
        if Config.externalSchemes.contains(scheme) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel, preferences)
            return
        }

        if scheme == "http" || scheme == "https" {
            let targetsMainFrame = navigationAction.targetFrame?.isMainFrame ?? true

            // Rules follow the page: a main-frame navigation takes the rules for its host (per-site blocking).
            if targetsMainFrame, let host = url.host {
                let lower = host.lowercased()
                if installedHost.object(forKey: webView) as String? != lower {
                    installedHost.setObject(lower as NSString, forKey: webView)
                    Blocklists.install(into: webView.configuration.userContentController, host: host,
                                       isPrivate: webView.isPrivateSession)
                    WebViewFactory.installUserScripts(into: webView.configuration.userContentController, host: host)
                }
            }

            // HTTPS-only: a page load over http is upgraded first. Subresources and iframes are left alone.
            // Navigating away from a warning page ends it: its buttons stop working.
            if url != warningBaseURL { warningTargets[ObjectIdentifier(webView)] = nil }

            if scheme == "http", targetsMainFrame, Settings.shared.httpsOnly, url != warningBaseURL,
               let host = url.host?.lowercased(), !httpExemptHosts.contains(host), !Self.isLocalHost(host) {
                decisionHandler(.cancel, preferences)
                if upgradingHosts.contains(host) {
                    // The https attempt redirected back to http. Stop here instead of looping.
                    forgetUpgrades(forHost: host)
                    DispatchQueue.main.async { self.showHTTPSWarning(for: url, in: webView) }
                } else {
                    upgrade(navigationAction.request, from: url, in: webView)
                }
                return
            }

            if navigationAction.shouldPerformDownload {
                decisionHandler(.download, preferences)
                return
            }

            let isUserLink = navigationAction.navigationType == .linkActivated
            let hasNoTarget = navigationAction.targetFrame == nil   // target="_blank" / window.open

            if (isUserLink || hasNoTarget) && targetsMainFrame {
                // Cancel and re-issue as a PROGRAMMATIC load. Programmatic loads are not treated as
                // Universal Links by macOS, so e.g. a YouTube result stays inside the web view instead of
                // jumping to the YouTube app / Safari. The original request is reused so the method, body
                // (`<form target="_blank" method="post">`) and headers such as Referer survive.
                decisionHandler(.cancel, preferences)
                let request = navigationAction.request
                DispatchQueue.main.async { webView.load(request) }
                return
            }
            decisionHandler(.allow, preferences)
            return
        }

        switch scheme {
        case "about", "data", "blob", "file", "javascript":
            decisionHandler(.allow, preferences)
        default:
            // Custom app schemes (youtube://, intent:, itms-apps:…) are dropped: never leave the app.
            decisionHandler(.cancel, preferences)
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // Only the main frame may turn a response into a download, so ad iframes can't drop files into ~/Downloads.
        let download = !navigationResponse.canShowMIMEType && navigationResponse.isForMainFrame
        decisionHandler(download ? .download : .allow)
    }

    // MARK: Lifecycle / errors

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard isForeground(webView) else { return }
        delegate?.navigationHandlerDidStartNavigation()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A visit is recorded only for a page that really loaded: not for the HTTPS warning page (which carries
        // the original http URL) and not for popups.
        if warningTargets[ObjectIdentifier(webView)] == nil, !isPopup(webView), let url = webView.url {
            HistoryStore.shared.recordVisit(url: url, title: webView.title ?? "", isPrivate: webView.isPrivateSession)
        }
        warningBaseURL = nil
        if let url = webView.url {
            pendingUpgrades[url.absoluteString] = nil
            upgradingHosts.remove(url.host?.lowercased() ?? "")
        }
        guard isForeground(webView) else { return }
        onPageFinished?(webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error, from: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error, from: webView)
    }

    /// Never reloads automatically: a page that keeps crashing (or keeps getting killed for memory) would loop.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let popup = popups.first(where: { $0.webView === webView }) {
            popup.close()
        } else if isForeground(webView) {
            delegate?.navigationHandlerWebContentDidTerminate()
        } else {
            onBackgroundProcessTerminated(webView)
        }
    }

    private func report(_ error: Error, from webView: WKWebView) {
        let ns = error as NSError
        // Benign: user-cancelled loads and our own cancel-and-reload redirects.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && [101, 102, 204].contains(ns.code) { return }
        let failingURL = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL

        // A failed HTTPS upgrade: offer the warning page instead of a bare error.
        if let failingURL, let original = pendingUpgrades.removeValue(forKey: failingURL.absoluteString) {
            upgradingHosts.remove(original.host?.lowercased() ?? "")
            if isForeground(webView), !Self.isHostNotFound(ns) {
                showHTTPSWarning(for: original, in: webView)
                return
            }
        }

        guard isForeground(webView) else { return }
        delegate?.navigationHandler(didFailWith: ns.localizedDescription, failingURL: failingURL)
    }

    // MARK: HTTPS-only mode

    /// Loads the same request with https:// instead of http://. If https fails, the warning page takes over.
    private func upgrade(_ request: URLRequest, from original: URL, in webView: WKWebView) {
        guard var components = URLComponents(url: original, resolvingAgainstBaseURL: false) else { return }
        components.scheme = "https"
        guard let secure = components.url else { return }

        var upgraded = request
        upgraded.url = secure
        if let host = original.host?.lowercased() { upgradingHosts.insert(host) }
        pendingUpgrades[secure.absoluteString] = original
        // Asynchronously, so the policy decision has already been returned to WebKit.
        DispatchQueue.main.async { webView.load(upgraded) }
    }


    private func showHTTPSWarning(for original: URL, in webView: WKWebView) {
        warningBaseURL = original
        warningTargets[ObjectIdentifier(webView)] = original
        webView.loadHTMLString(Self.warningHTML(for: original), baseURL: original)
    }

    /// Drops the pending upgrade records for `host`, so a finished or abandoned upgrade leaves nothing behind.
    private func forgetUpgrades(forHost host: String) {
        upgradingHosts.remove(host)
        pendingUpgrades = pendingUpgrades.filter { $0.value.host?.lowercased() != host }
    }

    /// `target` is the URL the warning was shown for, never a value taken from the link itself.
    private func handleWarningAction(_ url: URL, target: URL, in webView: WKWebView) {
        switch url.host {
        case "continue":
            guard target.scheme == "http", let host = target.host?.lowercased() else { return }
            httpExemptHosts.insert(host)
            forgetUpgrades(forHost: host)
            webView.load(URLRequest(url: target))
        case "back":
            if webView.canGoBack { webView.goBack() } else { webView.load(URLRequest(url: Config.homeURL)) }
        default:
            break
        }
    }

    /// Hosts that never get an upgrade: no HTTPS to offer for them (localhost, LAN names, IP addresses).
    static func isLocalHost(_ host: String) -> Bool {
        let host = host.lowercased()
        if host.contains(":") { return true }                       // IPv6 literal, including IPv4-mapped forms
        if !host.contains(".") || host == "localhost" || host.hasSuffix(".local") { return true }
        return host.allSatisfy { $0.isNumber || $0 == "." }         // IPv4 literal
    }

    /// DNS failures are shown as a normal error: a warning about HTTPS would not help a host that does not exist.
    private static func isHostNotFound(_ ns: NSError) -> Bool {
        ns.domain == NSURLErrorDomain && [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed].contains(ns.code)
    }

    private static func warningHTML(for original: URL) -> String {
        let host = escapeHTML(original.host ?? original.absoluteString)
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>
          body { font: 14px -apple-system, system-ui, sans-serif; margin: 0; min-height: 100vh; display: flex;
                 align-items: center; justify-content: center; background: #fff; color: #1d1d1f; }
          main { max-width: 340px; padding: 24px; text-align: center; }
          h1 { font-size: 18px; margin: 0 0 10px; }
          p { color: #6e6e73; line-height: 1.45; }
          .actions { display: flex; flex-direction: column; gap: 8px; margin-top: 18px; }
          a { display: block; padding: 8px 12px; border-radius: 8px; text-decoration: none;
              border: 1px solid #0a84ff; color: #0a84ff; }
          a.primary { background: #0a84ff; color: #fff; }
          small { display: block; margin-top: 16px; color: #86868b; }
          @media (prefers-color-scheme: dark) {
            body { background: #1e1e1e; color: #f5f5f7; }
            p, small { color: #a1a1a6; }
          }
        </style></head>
        <body><main>
          <h1>Couldn't connect securely</h1>
          <p><strong>\(host)</strong> couldn't be loaded over HTTPS. HTTPS-only mode is on, so the unencrypted page was not opened.</p>
          <div class="actions">
            <a class="primary" href="\(warningScheme)://back">Go back</a>
            <a href="\(warningScheme)://continue">Continue with HTTP</a>
          </div>
          <small>Continuing sends this site's data unencrypted. The choice lasts until you quit PerchBrowser.</small>
        </main></body></html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    // MARK: WKUIDelegate

    /// Sized popups (`window.open(url, name, "width=…,height=…")`, i.e. OAuth sign-in and payment flows) get a
    /// real child window so the page keeps `window.opener` and can receive the result. Anything else, like a
    /// plain "open in new tab", loads in the current web view.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        let isSizedPopup = windowFeatures.width != nil || windowFeatures.height != nil
        if isSizedPopup && canShowUI(for: webView) {
            return openPopup(configuration: configuration, features: windowFeatures, parent: webView.window)
        }
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            webView.load(navigationAction.request)
        }
        return nil
    }

    /// `window.close()` from a popup.
    func webViewDidClose(_ webView: WKWebView) {
        popups.first { $0.webView === webView }?.close()
    }

    // Dialogs from a kept-alive tab that is off screen are answered without UI: alert → OK, confirm → Cancel,
    // prompt → nil, file picker → nothing. Otherwise they would pop up over the visible tab.

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard canShowUI(for: webView) else { completionHandler(); return }
        runAlert(message: message, host: frame.request.url?.host, cancelable: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard canShowUI(for: webView) else { completionHandler(false); return }
        runAlert(message: message, host: frame.request.url?.host, cancelable: true, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard canShowUI(for: webView) else { completionHandler(nil); return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        runAlert(message: prompt, host: frame.request.url?.host, cancelable: true, accessory: field) { ok in
            completionHandler(ok ? field.stringValue : nil)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard canShowUI(for: webView) else { completionHandler(nil); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        delegate?.navigationHandlerModalWillBegin()
        let response = panel.runModal()
        delegate?.navigationHandlerModalDidEnd()
        completionHandler(response == .OK ? panel.urls : nil)
    }

    private func runAlert(message: String, host: String?, cancelable: Bool, accessory: NSView? = nil,
                          completion: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = host ?? "PerchBrowser"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if cancelable { alert.addButton(withTitle: "Cancel") }
        alert.accessoryView = accessory
        delegate?.navigationHandlerModalWillBegin()
        let response = alert.runModal()
        delegate?.navigationHandlerModalDidEnd()
        completion(response == .alertFirstButtonReturn)
    }

    // MARK: Downloads (basic save to ~/Downloads)

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        track(download)
    }

    private func track(_ download: WKDownload) {
        download.delegate = self
        activeDownloads[ObjectIdentifier(download)] = download
        notifier?.requestAuthorizationIfNeeded() // asked once, at the first download, not at launch
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            completionHandler(nil)
            return
        }
        let safeName = (suggestedFilename as NSString).lastPathComponent
        let base = (safeName as NSString).deletingPathExtension
        let ext = (safeName as NSString).pathExtension
        var dest = dir.appendingPathComponent(safeName)
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            dest = dir.appendingPathComponent(name)
            n += 1
        }
        downloadDestinations[ObjectIdentifier(download)] = dest
        completionHandler(dest)
    }

    /// Posts a notification instead of opening Finder, which would steal focus and close the popover.
    /// Falls back to revealing the file when notifications are unavailable or denied.
    func downloadDidFinish(_ download: WKDownload) {
        let id = ObjectIdentifier(download)
        if let url = downloadDestinations[id] {
            recentDownloads.removeAll { $0 == url }
            recentDownloads.insert(url, at: 0)
            if recentDownloads.count > maxRecentDownloads { recentDownloads.removeLast() }
            if let notifier {
                notifier.post(title: "Download finished", body: url.lastPathComponent, fileURL: url) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
        downloadDestinations[id] = nil
        activeDownloads[id] = nil
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let id = ObjectIdentifier(download)
        let name = downloadDestinations[id]?.lastPathComponent ?? download.originalRequest?.url?.lastPathComponent
        notifier?.post(title: "Download failed",
                       body: [name, error.localizedDescription].compactMap { $0 }.joined(separator: " — "),
                       fileURL: nil, fallback: nil)
        downloadDestinations[id] = nil
        activeDownloads[id] = nil
    }

    // MARK: Popups

    /// WebKit loads the popup's request itself once the web view is returned; it must use `configuration`.
    private func openPopup(configuration: WKWebViewConfiguration, features: WKWindowFeatures,
                           parent: NSWindow?) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Config.desktopUserAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self

        let size = NSSize(width: features.width?.doubleValue ?? 500, height: features.height?.doubleValue ?? 600)
        let popup = PopupWindow(webView: webView, contentSize: size, above: parent)
        popup.delegate = self
        popups.append(popup)
        delegate?.navigationHandlerModalWillBegin() // keep the transient popover open while the popup is up
        popup.makeKeyAndOrderFront(nil)
        return webView
    }

    /// Covers both the close button and `window.close()` from the page.
    func windowWillClose(_ notification: Notification) {
        guard let index = popups.firstIndex(where: { $0 === notification.object as AnyObject }) else { return }
        let popup = popups.remove(at: index)
        popup.delegate = nil
        popup.webView.stopLoading()
        popup.webView.navigationDelegate = nil
        popup.webView.uiDelegate = nil
        delegate?.navigationHandlerModalDidEnd()
    }
}

/// Bare window for a script popup. It has no address bar, so the title always shows the current host: the
/// user can see which site is asking for their credentials.
private final class PopupWindow: NSWindow {
    let webView: WKWebView
    private var urlObservation: NSKeyValueObservation?

    init(webView: WKWebView, contentSize: NSSize, above parent: NSWindow?) {
        self.webView = webView
        let size = NSSize(width: min(max(contentSize.width, 320), 1000),
                          height: min(max(contentSize.height, 240), 900))
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.titled, .closable, .resizable],
                   backing: .buffered,
                   defer: false)
        isReleasedWhenClosed = false
        title = "PerchBrowser"
        contentView = webView
        // Above the popover / floating window it was opened from, whatever level that is.
        level = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, (parent?.level.rawValue ?? 0) + 1))

        if let parent, let visible = (parent.screen ?? NSScreen.main)?.visibleFrame {
            var origin = NSPoint(x: parent.frame.midX - frame.width / 2, y: parent.frame.midY - frame.height / 2)
            origin.x = min(max(origin.x, visible.minX), visible.maxX - frame.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - frame.height)
            setFrameOrigin(origin)
        } else {
            center()
        }

        urlObservation = webView.observe(\.url) { [weak self] wv, _ in
            self?.title = wv.url?.host ?? "PerchBrowser"
        }
    }

    deinit {
        urlObservation?.invalidate()
    }
}

/// Download notifications. Created on the first download, so ordinary launches never touch UserNotifications.
/// Clicking a "finished" notification reveals the file in Finder.
private final class DownloadNotifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private var requestedAuthorization = false

    override init() {
        super.init()
        center.delegate = self
    }

    func requestAuthorizationIfNeeded() {
        guard !requestedAuthorization else { return }
        requestedAuthorization = true
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// `fallback` runs on the main queue when notifications are not authorized.
    func post(title: String, body: String, fileURL: URL?, fallback: (() -> Void)?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let fileURL { content.userInfo = ["path": fileURL.path] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)

        center.getNotificationSettings { [center] settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            if allowed {
                center.add(request)
            } else if let fallback {
                DispatchQueue.main.async(execute: fallback)
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound]) // show it even while the popover is open
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String {
            DispatchQueue.main.async {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        completionHandler()
    }
}
