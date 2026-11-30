import AppKit
import WebKit

protocol WebNavigationHandlerDelegate: AnyObject {
    func navigationHandlerDidStartNavigation()
    func navigationHandler(didFailWith message: String, failingURL: URL?)
    /// Modal UI (JS alerts, file panel) is about to run; the popover must not auto-dismiss meanwhile.
    func navigationHandlerModalWillBegin()
    func navigationHandlerModalDidEnd()
}

/// One shared navigation/UI/download delegate for every web view (only one is alive at a time).
///
/// Core rule: keep ALL http/https navigation inside the app.
final class WebNavigationHandler: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    weak var delegate: WebNavigationHandlerDelegate?

    /// True only for the web view on screen. Kept-alive tabs run off screen, so their errors and
    /// JS dialogs must not show up over the tab the user is looking at.
    var isForeground: (WKWebView) -> Bool = { _ in true }

    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private var activeDownloads: [ObjectIdentifier: WKDownload] = [:]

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
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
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

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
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

    /// Never create a separate window: load in the current web view.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    // Dialogs from a kept-alive tab that is off screen are answered without UI: alert → OK, confirm → Cancel,
    // prompt → nil, file picker → nothing. Otherwise they would pop up over the visible tab.

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard isForeground(webView) else { completionHandler(); return }
        runAlert(message: message, host: frame.request.url?.host, cancelable: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard isForeground(webView) else { completionHandler(false); return }
        runAlert(message: message, host: frame.request.url?.host, cancelable: true, completion: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard isForeground(webView) else { completionHandler(nil); return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        runAlert(message: prompt, host: frame.request.url?.host, cancelable: true, accessory: field) { ok in
            completionHandler(ok ? field.stringValue : nil)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard isForeground(webView) else { completionHandler(nil); return }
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
}
