import WebKit

/// Automatic "Reject all" for cookie banners.
///
/// The script clicks a reject button only when it is sure: either a known consent platform's reject button
/// (OneTrust, Cookiebot, Didomi), or a visible button whose label says to reject, inside an element that looks
/// like a consent dialog. It clicks at most once per page and only during a short window after load, so it never
/// keeps poking at a page. Shadow DOM and cross-origin iframes are out of reach and are left alone.
enum CookieConsent {
    /// Reject buttons of common consent-management platforms.
    static let knownRejectSelectors = [
        "#onetrust-reject-all-handler",                              // OneTrust
        "#CybotCookiebotDialogBodyLevelButtonLevelOptinDeclineAll",  // Cookiebot
        "#CybotCookiebotDialogBodyButtonDecline",                    // Cookiebot
        "#didomi-notice-disagree-button",                            // Didomi
    ]

    /// How long after load the script keeps watching for a banner (banners often appear late).
    static let watchMilliseconds = 15_000

    static var script: String {
        """
        (function () {
          if (window.__perchConsent) { return; }
          window.__perchConsent = true;

          var KNOWN = \(jsArray(knownRejectSelectors));
          var LABEL = /^(reject all|reject all cookies|decline all|only necessary cookies|necessary cookies only)$/i;
          var CONTAINER = /cookie|consent|gdpr|privacy|cmp|banner/i;
          var done = false;
          var observer = null;
          var pending = null;

          function visible(el) {
            var r = el.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
          }

          function insideConsentDialog(el) {
            for (var n = el; n && n !== document.body; n = n.parentElement) {
              var tag = (n.id || '') + ' ' + (typeof n.className === 'string' ? n.className : '');
              if (CONTAINER.test(tag) || n.getAttribute('role') === 'dialog' || n.getAttribute('aria-modal') === 'true') {
                return true;
              }
            }
            return false;
          }

          function reject() {
            if (done) { return; }
            var target = null;
            for (var i = 0; i < KNOWN.length && !target; i++) {
              var el = document.querySelector(KNOWN[i]);
              if (el && !el.disabled) { target = el; }
            }
            if (!target) {
              var candidates = document.querySelectorAll('button, [role="button"], input[type="button"], input[type="submit"]');
              for (var j = 0; j < candidates.length && !target; j++) {
                var b = candidates[j];
                var label = ((b.textContent || '') || b.value || '').replace(/\\s+/g, ' ').trim();
                if (LABEL.test(label) && visible(b) && insideConsentDialog(b)) { target = b; }
              }
            }
            if (target) {
              done = true;
              if (observer) { observer.disconnect(); }
              target.click();
            }
          }

          function scheduleReject() {
            if (pending) { return; }
            pending = setTimeout(function () { pending = null; reject(); }, 250);
          }

          function start() {
            reject();
            if (done) { return; }
            observer = new MutationObserver(scheduleReject);
            observer.observe(document.documentElement, { childList: true, subtree: true });
            setTimeout(function () { if (observer) { observer.disconnect(); } }, \(watchMilliseconds));
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', start, { once: true });
          } else {
            start();
          }
        })();
        """
    }

    /// The user script to add to a web view configuration (document end, every frame).
    static func userScript() -> WKUserScript {
        WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
    }

    private static func jsArray(_ values: [String]) -> String {
        "[" + values.map { "'" + $0.replacingOccurrences(of: "'", with: "\\'") + "'" }.joined(separator: ", ") + "]"
    }
}
