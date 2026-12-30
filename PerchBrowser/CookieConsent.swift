import WebKit

/// Automatic "Reject all" for cookie banners.
///
/// The script clicks a reject button only when it is sure: either a known consent platform's reject button
/// (OneTrust, Cookiebot, Didomi, Usercentrics, TrustArc), or a visible button whose label says to reject, inside an
/// element that looks like a consent dialog (Quantcast, TrustArc and others use these labels). Some platforms keep the
/// reject choice in a preferences dialog (TrustArc on ibm.com): for those, the script clicks the known "More options"
/// button once, then looks again. It clicks at most once per page and only during a short window after load, so it
/// never keeps poking at a page. Usercentrics and TrustArc render in open shadow roots, which the script searches and
/// watches. Closed shadow roots and cross-origin iframes are out of reach.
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

    /// Buttons that open a preferences dialog holding the reject choice. Clicked at most once per page.
    static let knownExpandSelectors = [
        "#truste-show-consent",                                      // TrustArc (ibm.com): "More options"
    ]

    /// Elements whose open shadow roots hold consent UI: Usercentrics, and the TrustArc preferences dialog.
    static let shadowHostSelector = "[id*=\"usercentrics\" i], [class*=\"truste_popframe\" i]"

    /// Labels that mean "reject all" (compared case-insensitively, whitespace collapsed).
    /// "Accept required" keeps only required cookies: the reject-all choice in TrustArc's preferences dialog.
    static let rejectLabels = [
        "reject all", "reject all cookies", "decline all", "deny all", "deny", "disagree", "reject optional",
        "accept required", "only necessary cookies", "necessary cookies only", "continue without accepting",
    ]

    /// How long after load the script keeps watching for a banner (banners often appear late).
    static let watchMilliseconds = 15_000

    static var script: String {
        """
        (function () {
          if (window.__perchConsent) { return; }
          window.__perchConsent = true;

          var KNOWN = \(jsArray(knownRejectSelectors));
          var EXPAND = \(jsArray(knownExpandSelectors));
          var HOSTS = '\(shadowHostSelector)';
          var LABEL = \(labelPattern);
          var CONTAINER = /cookie|consent|gdpr|privacy|cmp|banner|truste/i;
          var done = false;
          var expanded = false;
          var observer = null;
          var pending = null;

          function visible(el) {
            var r = el.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
          }

          // Walks up to the document, and out of shadow roots to their hosts, looking for a consent-like element.
          function insideConsentDialog(el) {
            for (var n = el; n && n !== document.body; n = n.parentElement || (n.parentNode && n.parentNode.host) || null) {
              var tag = (n.id || '') + ' ' + (typeof n.className === 'string' ? n.className : '');
              if (CONTAINER.test(tag) || n.getAttribute('role') === 'dialog' || n.getAttribute('aria-modal') === 'true') {
                return true;
              }
            }
            return false;
          }

          // The document, plus the open shadow roots of consent hosts.
          function scopes() {
            var list = [document];
            var hosts = document.querySelectorAll(HOSTS);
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

          // The first match of any selector in any scope, skipping disabled elements.
          function findKnown(list, selectors) {
            for (var s = 0; s < list.length; s++) {
              for (var i = 0; i < selectors.length; i++) {
                var el = list[s].querySelector(selectors[i]);
                if (el && !el.disabled) { return el; }
              }
            }
            return null;
          }

          // A visible button with a reject label, inside a consent-like element, in any scope.
          function findByLabel(list) {
            for (var s = 0; s < list.length; s++) {
              var candidates = list[s].querySelectorAll('button, [role="button"], input[type="button"], input[type="submit"]');
              for (var j = 0; j < candidates.length; j++) {
                var b = candidates[j];
                var label = ((b.textContent || '') || b.value || '').replace(/\\s+/g, ' ').trim();
                if (LABEL.test(label) && visible(b) && insideConsentDialog(b)) { return b; }
              }
            }
            return null;
          }

          function reject() {
            if (done) { return; }
            var list = scopes();
            var target = findKnown(list, KNOWN) || findByLabel(list);
            if (target) {
              done = true;
              if (observer) { observer.disconnect(); observer = null; }
              target.click();
              return;
            }
            if (!expanded) {
              var more = findKnown(list, EXPAND);
              if (more) {
                expanded = true;
                more.click();
                // The dialog may appear by changing attributes, which the observer does not watch, so look again.
                setTimeout(scheduleReject, 400);
              }
            }
            watchShadowRoots();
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
