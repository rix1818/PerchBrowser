import AppKit
import WebKit
import XCTest
@testable import PerchBrowser

final class CookieConsentTests: XCTestCase {

    /// A web view in a window with the consent script installed, loaded with `html`.
    private func loadPage(_ html: String) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(CookieConsent.userScript())
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)

        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(html, baseURL: URL(string: "https://news.test/"))
        XCTAssertTrue(pump(until: { waiter.finished }), "page did not load")
        return webView
    }

    /// Polls for the click flag for up to `seconds` (the script may act a little after load).
    private func wasRejected(in webView: WKWebView, within seconds: TimeInterval = 5) throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try evaluate("String(window.__rejected === true)", in: webView) == "true" { return true }
            _ = pump(until: { false }, timeout: 0.1)
        }
        return false
    }

    func testKnownConsentPlatformRejectButtonIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <button id="onetrust-reject-all-handler" onclick="window.__rejected = true">Reject</button>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testKnownConsentPlatformRejectButtonIsClickedEvenWhenHiddenByCSS() throws {
        let webView = loadPage("""
        <html><body>
          <div style="display:none">
            <button id="onetrust-reject-all-handler" onclick="window.__rejected = true">Reject</button>
          </div>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testRejectAllInsideCookieBannerIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <div class="cookie-banner">
            <p>We use cookies.</p>
            <button onclick="window.__rejected = true">Reject all</button>
          </div>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testBannerAddedAfterLoadIsRejected() throws {
        let webView = loadPage("""
        <html><body>
          <script>
            setTimeout(function () {
              var d = document.createElement('div');
              d.id = 'consent-dialog';
              d.innerHTML = '<button onclick="window.__rejected = true">Decline all</button>';
              document.body.appendChild(d);
            }, 500);
          </script>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testRejectAllOutsideAnyConsentDialogIsLeftAlone() throws {
        let webView = loadPage("""
        <html><body>
          <div class="article">
            <button onclick="window.__rejected = true">Reject all</button>
          </div>
        </body></html>
        """)
        XCTAssertFalse(try wasRejected(in: webView, within: 1.5))
    }

    func testQuantcastDisagreeInsideCmpContainerIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <div class="qc-cmp2-container">
            <button onclick="window.__rejected = true">DISAGREE</button>
          </div>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testTrustArcContinueWithoutAcceptingIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <div id="truste-consent-track">
            <button onclick="window.__rejected = true">Continue without accepting</button>
          </div>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testUsercentricsDenyAllInOpenShadowRootIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <div id="usercentrics-root"></div>
          <script>
            var root = document.getElementById('usercentrics-root').attachShadow({ mode: 'open' });
            root.innerHTML = '<button data-testid="uc-deny-all-button" onclick="window.__rejected = true">Deny all</button>';
          </script>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    /// Markup copied from usercentrics.com (checked in the browser): `aside#usercentrics-cmp-ui` with an open shadow
    /// root, and a deny button with no data-testid.
    func testUsercentricsCurrentMarkupDenyIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <aside id="usercentrics-cmp-ui"></aside>
          <script>
            var root = document.getElementById('usercentrics-cmp-ui').attachShadow({ mode: 'open' });
            root.innerHTML = '<div role="dialog"><button id="deny" class="deny uc-deny-button" onclick="window.__rejected = true">Deny</button>'
              + '<button id="accept" class="accept uc-accept-button">Accept all and close</button></div>';
          </script>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    /// Markup copied from trustarc.com (checked in the browser): the banner is `#truste-consent-track`, and the
    /// reject button is `#truste-consent-required`, labelled "Reject Optional".
    func testTrustArcRejectOptionalIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <div id="consent_blackbar">
            <div id="truste-consent-track" role="banner">
              <div id="truste-consent-content">We use cookies.</div>
              <div id="truste-consent-buttons">
                <button id="truste-consent-required" onclick="window.__rejected = true">Reject Optional</button>
              </div>
            </div>
          </div>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    /// Markup copied from ibm.com (checked in the browser): the first layer has only "Accept All" and "More options".
    /// "More options" opens a preferences dialog in an open shadow root by changing styles, not by adding nodes, and its
    /// "Accept required" button is the reject-all choice.
    func testTrustArcMoreOptionsThenAcceptRequiredIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <div id="truste-consent-track" role="banner">
            <button id="truste-consent-button">Accept All</button>
            <button id="truste-show-consent" onclick="openPrefs()">More options</button>
          </div>
          <div id="pop-frame1" class="trustarc_newcm_container truste_popframe"></div>
          <script>
            var root = document.getElementById('pop-frame1').attachShadow({ mode: 'open' });
            root.innerHTML = '<div id="prefs" style="display:none">'
              + '<button id="decline_all_button" style="display:none">Decline All</button>'
              + '<button class="ta-modal-primary-btn" onclick="window.__rejected = true">Accept required</button>'
              + '<button class="ta-modal-primary-btn">Accept custom settings</button></div>';
            function openPrefs() { root.getElementById('prefs').style.display = 'block'; }
          </script>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testRejectOptionalLabelInsideConsentContainerIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <div class="cookie-banner">
            <button onclick="window.__rejected = true">Reject Optional</button>
          </div>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testUsercentricsBannerRenderedLaterInShadowRootIsClicked() throws {
        let webView = loadPage("""
        <html><body>
          <script>
            setTimeout(function () {
              var host = document.createElement('div');
              host.id = 'usercentrics-root';
              document.body.appendChild(host);
              var root = host.attachShadow({ mode: 'open' });
              setTimeout(function () {
                root.innerHTML = '<button id="uc-btn-deny-banner" onclick="window.__rejected = true">Deny</button>';
              }, 500);
            }, 500);
          </script>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }

    func testRejectLabelsAreRecognisedWithOddSpacing() throws {
        let webView = loadPage("""
        <html><body>
          <div class="cookie-banner">
            <button onclick="window.__rejected = true">  Reject   all  </button>
          </div>
        </body></html>
        """)
        XCTAssertTrue(try wasRejected(in: webView))
    }
}

final class PerSiteBlockingTests: XCTestCase {

    func testBlockingOffCoversTheSiteAndItsSubdomains() {
        let host = "perch-\(UUID().uuidString.prefix(8).lowercased()).example"
        addTeardownBlock { Settings.shared.setBlockingOff(false, forHost: host, isPrivate: false) }

        XCTAssertFalse(Settings.shared.isBlockingOff(forHost: host, isPrivate: false))
        Settings.shared.setBlockingOff(true, forHost: host, isPrivate: false)
        XCTAssertTrue(Settings.shared.isBlockingOff(forHost: host, isPrivate: false))
        XCTAssertTrue(Settings.shared.isBlockingOff(forHost: "news.\(host)", isPrivate: false))
        XCTAssertEqual(Settings.shared.blockingOffMatch(forHost: "news.\(host)", isPrivate: false), host)
        XCTAssertTrue(Settings.shared.isBlockingOff(forHost: host.uppercased(), isPrivate: false))
        XCTAssertFalse(Settings.shared.isBlockingOff(forHost: "x" + host, isPrivate: false))
        XCTAssertFalse(Settings.shared.isBlockingOff(forHost: host + ".evil.test", isPrivate: false))
        XCTAssertFalse(Settings.shared.isBlockingOff(forHost: nil, isPrivate: false))

        // Turning blocking back on from a subdomain clears the parent domain exemption.
        Settings.shared.setBlockingOff(false, forHost: "news.\(host)", isPrivate: false)
        XCTAssertFalse(Settings.shared.isBlockingOff(forHost: host, isPrivate: false))
        XCTAssertFalse(Settings.shared.isBlockingOff(forHost: "news.\(host)", isPrivate: false))
    }

    func testPrivateModeBlockingOffIsSessionOnly() {
        let host = "perch-priv-\(UUID().uuidString.prefix(8).lowercased()).example"
        addTeardownBlock { Settings.shared.clearPrivateSessionExemptions() }

        Settings.shared.setBlockingOff(true, forHost: host, isPrivate: true)
        XCTAssertTrue(Settings.shared.isBlockingOff(forHost: host, isPrivate: true))
        XCTAssertFalse(Settings.shared.blockingOffHosts.contains(host))

        Settings.shared.clearPrivateSessionExemptions()
        XCTAssertFalse(Settings.shared.isBlockingOff(forHost: host, isPrivate: true))
    }

    func testInstallUserScriptsFollowsAutoRejectSetting() {
        let prior = Settings.shared.autoRejectCookies
        addTeardownBlock { Settings.shared.autoRejectCookies = prior }

        let controller = WKUserContentController()
        Settings.shared.autoRejectCookies = true
        WebViewFactory.installUserScripts(into: controller)
        let withConsent = controller.userScripts.count

        Settings.shared.autoRejectCookies = false
        WebViewFactory.installUserScripts(into: controller)
        let withoutConsent = controller.userScripts.count

        XCTAssertEqual(withConsent, withoutConsent + 1)
    }

    func testRuleListsAreDroppedForSitesWhereBlockingIsOff() throws {
        try XCTSkipUnless(Settings.shared.isBlocklistEnabled(.ads), "ads blocking is switched off on this Mac")
        let list = try compileRuleList(ABPConverter.convert("||ads.test^").lists[0], identifier: "test.site.\(UUID())")
        Blocklists.compiled[.ads] = [list]
        let host = "perch-\(UUID().uuidString.prefix(8).lowercased()).example"
        addTeardownBlock {
            Blocklists.compiled[.ads] = nil
            Settings.shared.setBlockingOff(false, forHost: host, isPrivate: false)
        }

        XCTAssertEqual(Blocklists.ruleLists(forHost: "news.test", isPrivate: false).count, 1)
        Settings.shared.setBlockingOff(true, forHost: host, isPrivate: false)
        XCTAssertEqual(Blocklists.ruleLists(forHost: host, isPrivate: false).count, 0)
        XCTAssertEqual(Blocklists.ruleLists(forHost: "news.test", isPrivate: false).count, 1)
    }
}
