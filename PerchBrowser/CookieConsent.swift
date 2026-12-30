import WebKit

/// Automatic "Reject all" for cookie banners.
///
/// The script clicks a reject button only when it is sure: either a known consent platform's reject button
/// (OneTrust, Cookiebot, Didomi, Usercentrics), or a visible button whose label says to reject, inside an element that
/// looks like a consent dialog (Quantcast, TrustArc and others use these labels). It clicks at most once per page and
/// only during a short window after load, so it never keeps poking at a page. Usercentrics renders in an open shadow
/// root, which the script searches and watches. Closed shadow roots and cross-origin iframes are out of reach.
enum CookieConsent {
    /// Reject buttons of common consent-management platforms.
    static let knownRejectSelectors = [
        "#onetrust-reject-all-handler",                              // OneTrust
        "#CybotCookiebotDialogBodyLevelButtonLevelOptinDeclineAll",  // Cookiebot
        "#CybotCookiebotDialogBodyButtonDecline",                    // Cookiebot
        "#didomi-notice-disagree-button",                            // Didomi
        "#truste-consent-required",                                  // TrustArc ("Reject Optional")
        ".uc-deny-button",                                           // Usercentrics (current: aside#usercentrics-cmp-ui)
        "[data-testid=\"uc-deny-all-button\"]",                      // Usercentrics (earlier)
        "#uc-btn-deny-banner",                                       // Usercentrics (earlier)
    ]

    /// Labels that mean "reject all" (compared case-insensitively, whitespace collapsed).
    static let rejectLabels = [
        "reject all", "reject all cookies", "decline all", "deny all", "deny", "disagree", "reject optional",
        "only necessary cookies", "necessary cookies only", "continue without accepting",
    ]

    /// How long after load the script keeps watching for a banner (banners often appear late).
    static let watchMilliseconds = 15_000

    static var script: String {
        """
        (function () {
          if (window.__perchConsent) { return; }
          window.__perchConsent = true;

          var KNOWN = \(jsArray(knownRejectSelectors));
          var LABEL = \(labelPattern);
          var CONTAINER = /cookie|consent|gdpr|privacy|cmp|banner|truste/i;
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

          // The document, plus the open shadow roots of Usercentrics hosts.
          function scopes() {
            var list = [document];
            var hosts = document.querySelectorAll('[id*="usercentrics" i]');
            for (var h = 0; h < hosts.length; h++) {
              if (hosts[h].shadowRoot) { list.push(hosts[h].shadowRoot); }
            }
            return list;
          }

          function watchShadowRoots() {
            if (!observer) { return; }
            var list = scopes();
            for (var s = 1; s < list.length; s++) {
              observer.observe(list[s], { childList: true, subtree: true });
            }
          }

          function reject() {
            if (done) { return; }
            var target = null;
            var list = scopes();
            for (var s = 0; s < list.length && !target; s++) {
              for (var i = 0; i < KNOWN.length && !target; i++) {
                var el = list[s].querySelector(KNOWN[i]);
                if (el && !el.disabled) { target = el; }
              }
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
              if (observer) { observer.disconnect(); observer = null; }
              target.click();
            } else {
              watchShadowRoots();
            }
          }

          function scheduleReject() {
            if (pending) { return; }
            pending = setTimeout(function () { pending = null; reject(); }, 250);
          }

          function start() {
            observer = new MutationObserver(scheduleReject);
            observer.observe(document.documentElement, { childList: true, subtree: true });
            reject();
            if (done) { return; }
            setTimeout(function () { if (observer) { observer.disconnect(); observer = null; } }, \(watchMilliseconds));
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

    /// A regular expression literal that matches exactly one of `rejectLabels`.
    private static var labelPattern: String {
        let alternatives = rejectLabels.map { $0.replacingOccurrences(of: " ", with: "\\s+") }
        return "/^(" + alternatives.joined(separator: "|") + ")$/i"
    }

    private static func jsArray(_ values: [String]) -> String {
        "[" + values.map { "'" + $0.replacingOccurrences(of: "\\", with: "\\\\")
                                  .replacingOccurrences(of: "'", with: "\\'") + "'" }.joined(separator: ", ") + "]"
    }
}
