import WebKit

/// Builds the minimal-footprint `WKWebView`s.
///
/// WHY WKWebView: it is Apple's system engine. It shares the system WebKit process infrastructure
/// (WebContent / Networking / GPU XPC services), has the smallest incremental RAM cost of any
/// embeddable engine on macOS, needs no bundled binaries (the app stays a few hundred KB) and
/// integrates natively with macOS. Bundling Chromium/CEF would contradict the low-RAM goal.
enum WebViewFactory {
    // Note: there is intentionally NO `WKProcessPool` here. Since macOS 12 it is deprecated and has no effect
    // (WebKit already shares one set of WebContent processes), so creating one only adds a warning.

    /// Non-nil only while private mode is on. Dropping the reference frees the in-memory store.
    private static var privateStore: WKWebsiteDataStore?

    /// Shared data store: the persistent default store, or ONE non-persistent store while private.
    static var dataStore: WKWebsiteDataStore {
        if Settings.shared.privateMode {
            if let privateStore { return privateStore }
            let store = WKWebsiteDataStore.nonPersistent()
            privateStore = store
            return store
        }
        return .default()
    }

    /// Call after flipping `Settings.privateMode` so the old private store (and its cookies) is released.
    static func privateModeDidChange() {
        if !Settings.shared.privateMode { privateStore = nil }
    }

    /// Small, bounded cache (see `Config`).
    static func configureURLCache() {
        URLCache.shared = URLCache(memoryCapacity: Config.urlCacheMemory,
                                   diskCapacity: Config.urlCacheDisk,
                                   directory: nil)
    }

    /// Forces every `<a target>` to `_self`, routes `window.open` and `<form target>` through normal
    /// navigation. Belt-and-suspenders for JS-driven clicks (e.g. Google result links).
    private static let keepNavigationInPlaceScript = """
    (function () {
      if (window.__perchPatched) { return; }
      window.__perchPatched = true;
      function fixLink(e) {
        var el = e.target;
        var a = el && el.closest ? el.closest('a[target]') : null;
        if (a) {
          var t = (a.getAttribute('target') || '').toLowerCase();
          if (t && t !== '_self') { a.setAttribute('target', '_self'); }
        }
      }
      document.addEventListener('click', fixLink, true);
      document.addEventListener('auxclick', fixLink, true);
      document.addEventListener('submit', function (e) {
        var f = e.target;
        if (f && f.getAttribute && f.getAttribute('target')) { f.setAttribute('target', '_self'); }
      }, true);
      window.open = function (url) {
        if (url) { window.location.href = String(url); }
        return null;
      };
    })();
    """

    /// The ONLY place a WKWebView is created. `TabManager.materialize` is the only caller, which is how the
    /// "exactly one live web view" invariant is enforced.
    static func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        // Render progressively: no extra buffering of the whole page in memory before first paint.
        config.suppressesIncrementalRendering = false
        config.allowsAirPlayForMediaPlayback = false
        config.defaultWebpagePreferences.preferredContentMode = .desktop

        let script = WKUserScript(source: keepNavigationInPlaceScript,
                                  injectionTime: .atDocumentStart,
                                  forMainFrameOnly: false)
        config.userContentController.addUserScript(script)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Config.desktopUserAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        return webView
    }
}
