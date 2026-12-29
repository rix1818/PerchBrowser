import AppKit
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

    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private var activeDownloads: [ObjectIdentifier: WKDownload] = [:]
    private var popups: [PopupWindow] = []

    private func isPopup(_ webView: WKWebView) -> Bool { popups.contains { $0.webView === webView } }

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

        // True external schemes are the only thing allowed to leave the app.
        if Config.externalSchemes.contains(scheme) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel, preferences)
            return
        }

        if scheme == "http" || scheme == "https" {
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download, preferences)
                return
            }

            let targetsMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let isUserLink = navigationAction.navigationType == .linkActivated
            let hasNoTarget = navigationAction.targetFrame == nil   // target="_blank" / window.open

            if (isUserLink || hasNoTarget) && targetsMainFrame {
                // Cancel and re-issue as a PROGRAMMATIC load. Programmatic loads are not treated as
                // Universal Links by macOS, so e.g. a YouTube result stays inside the web view instead of
                // jumping to the YouTube app / Safari.
                decisionHandler(.cancel, preferences)
                DispatchQueue.main.async { webView.load(URLRequest(url: url)) }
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
        guard isForeground(webView) else { return }
        let ns = error as NSError
        // Benign: user-cancelled loads and our own cancel-and-reload redirects.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && [101, 102, 204].contains(ns.code) { return }
        let url = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        delegate?.navigationHandler(didFailWith: ns.localizedDescription, failingURL: url)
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
            webView.load(URLRequest(url: url))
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

    func downloadDidFinish(_ download: WKDownload) {
        let id = ObjectIdentifier(download)
        if let url = downloadDestinations[id] {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        downloadDestinations[id] = nil
        activeDownloads[id] = nil
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let id = ObjectIdentifier(download)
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
