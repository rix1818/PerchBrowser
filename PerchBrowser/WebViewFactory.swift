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

    /// Forces every `<a target>` and `<form target>` in the MAIN frame to `_self`. Belt-and-suspenders for
    /// JS-driven clicks (e.g. Google result links). Main frame only: inside an iframe `_self` would load the
    /// page into the embed. `window.open` is left alone so sign-in popups keep their `window.opener`;
    /// `WebNavigationHandler` decides where those open.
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
    })();
    """

    /// "Web fullscreen": the Fullscreen API is kept ENABLED (so sites like YouTube show their fullscreen button),
    /// but instead of WebKit's native fullscreen (which takes over the whole display), the element is stretched
    /// to fill the web view itself, i.e. the window or popover, and stays inside the app's chrome.
    private static let webFullscreenScript = """
    (function () {
      if (window.__perchWebFS) { return; }
      window.__perchWebFS = true;

      var CLASS = 'perch-web-fs';
      // Properties that would make `position: fixed` relative to an ancestor instead of the web view.
      var CONTAINING_BLOCK_PROPS = ['transform', 'filter', 'backdrop-filter', 'perspective', 'contain'];
      var active = null;   // element currently in web fullscreen
      var freed = [];      // ancestors whose containing-block properties were neutralised (restored on exit)
      // If the page removes the element (e.g. in-page navigation), drop the fullscreen state. Observes only
      // while something is in web fullscreen, so ordinary pages pay nothing for it.
      var removalWatcher = new MutationObserver(function () {
        if (active && !active.isConnected) { leave(); }
      });

      var style = document.createElement('style');
      style.textContent = '.' + CLASS + '{position:fixed !important;top:0 !important;left:0 !important;' +
        'width:100% !important;height:100% !important;max-width:100% !important;max-height:100% !important;' +
        'margin:0 !important;z-index:2147483647 !important;background:#000 !important;}';
      (document.head || document.documentElement).appendChild(style);

      function freeAncestors(el) {
        for (var n = el.parentElement; n && n !== document.documentElement; n = n.parentElement) {
          var cs = getComputedStyle(n);
          var saved = [];
          CONTAINING_BLOCK_PROPS.forEach(function (p) {
            var v = cs.getPropertyValue(p);
            if (v && v !== 'none' && v !== 'normal') {
              saved.push([p, n.style.getPropertyValue(p), n.style.getPropertyPriority(p)]);
              n.style.setProperty(p, 'none', 'important');
            }
          });
          if (saved.length) { freed.push({ el: n, saved: saved }); }
        }
      }

      function restoreAncestors() {
        freed.forEach(function (f) {
          f.saved.forEach(function (s) {
            if (s[1]) { f.el.style.setProperty(s[0], s[1], s[2]); }
            else { f.el.style.removeProperty(s[0]); }
          });
        });
        freed = [];
      }

      function emit(el) {
        var target = el && el.isConnected ? el : document;
        target.dispatchEvent(new Event('fullscreenchange', { bubbles: true }));
        target.dispatchEvent(new Event('webkitfullscreenchange', { bubbles: true }));
      }

      function enter(el) {
        if (active === el) { return Promise.resolve(); }
        if (active) { leave(); }
        active = el;
        el.classList.add(CLASS);
        freeAncestors(el);
        removalWatcher.observe(document, { childList: true, subtree: true });
        emit(el);
        return Promise.resolve();
      }

      function leave() {
        var el = active;
        if (!el) { return Promise.resolve(); }
        active = null;
        removalWatcher.disconnect();
        el.classList.remove(CLASS);
        restoreAncestors();
        emit(el);
        return Promise.resolve();
      }

      function define(obj, name, value) {
        try { Object.defineProperty(obj, name, { configurable: true, writable: true, value: value }); } catch (e) {}
      }
      function defineGetter(obj, name, getter) {
        try { Object.defineProperty(obj, name, { configurable: true, get: getter }); } catch (e) {}
      }

      define(Element.prototype, 'requestFullscreen', function () { return enter(this); });
      define(Element.prototype, 'webkitRequestFullscreen', function () { return enter(this); });
      define(Element.prototype, 'webkitRequestFullScreen', function () { return enter(this); });
      define(Document.prototype, 'exitFullscreen', function () { return leave(); });
      define(Document.prototype, 'webkitExitFullscreen', function () { return leave(); });
      defineGetter(document, 'fullscreenElement', function () { return active; });
      defineGetter(document, 'webkitFullscreenElement', function () { return active; });

      // Escape leaves web fullscreen, like the native mode does.
      window.addEventListener('keydown', function (e) {
        if (active && (e.key === 'Escape' || e.key === 'Esc')) { leave(); }
      }, true);
    })();
    """

    /// Installs (or refreshes) the user scripts on a web view's content controller. `host` adds that site's custom
    /// CSS and JavaScript (see `SiteStyle`); pass nil before the first navigation.
    static func installUserScripts(into controller: WKUserContentController, host: String? = nil) {
        controller.removeAllUserScripts()

        let script = WKUserScript(source: keepNavigationInPlaceScript,
                                  injectionTime: .atDocumentStart,
                                  forMainFrameOnly: true)
        controller.addUserScript(script)

        let fullscreenScript = WKUserScript(source: webFullscreenScript,
                                            injectionTime: .atDocumentStart,
                                            forMainFrameOnly: false)
        controller.addUserScript(fullscreenScript)

        if Settings.shared.autoRejectCookies {
            controller.addUserScript(CookieConsent.userScript())
        }

        if let host, let style = SiteStyleStore.shared.style(forHost: host) {
            style.userScripts.forEach { controller.addUserScript($0) }
        }
    }

    /// The ONLY place a WKWebView is created. `TabManager.materialize` is the only caller, which is how the
    /// "exactly one live web view" invariant is enforced.
    static func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        // Render progressively: no extra buffering of the whole page in memory before first paint.
        config.suppressesIncrementalRendering = false
        config.allowsAirPlayForMediaPlayback = false
        // The HTML5 Fullscreen API is OFF by default in WKWebView. Without it, sites such as YouTube show
        // "Tu navegador no es compatible con la opción de pantalla completa" and the fullscreen button fails.
        // Available since macOS 12.3; the deployment target is macOS 15.
        config.preferences.isElementFullscreenEnabled = true
        config.defaultWebpagePreferences.preferredContentMode = .desktop

        installUserScripts(into: config.userContentController)

        // Content blocking: whichever categories are enabled and already compiled (see `Blocklists`). The rules are
        // re-chosen for the page's host on each main-frame navigation (see WebNavigationHandler).
        Blocklists.install(into: config.userContentController, host: nil)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Config.desktopUserAgent
        webView.allowsBackForwardNavigationGestures = true
        // Lets Safari's Develop menu inspect the page (Settings → Advanced → Show features for web developers).
        // Inspecting costs nothing until the inspector is actually opened.
        webView.isInspectable = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        return webView
    }
}
