import WebKit
import XCTest
@testable import PerchBrowser

final class SiteStyleStoreTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "perch.tests.sitestyles.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testStyleIsKeyedByExactHostCaseInsensitively() {
        let store = SiteStyleStore(defaults: defaults)
        store.setStyle(SiteStyle(css: "p { color: red; }", js: ""), forHost: "News.Example.test")

        XCTAssertEqual(store.style(forHost: "news.example.test")?.css, "p { color: red; }")
        XCTAssertNil(store.style(forHost: "example.test"), "a parent domain does not match")
        XCTAssertNil(store.style(forHost: "www.news.example.test"), "a subdomain does not match")
        XCTAssertNil(store.style(forHost: nil))
    }

    func testEmptyStyleRemovesTheEntry() {
        let store = SiteStyleStore(defaults: defaults)
        store.setStyle(SiteStyle(css: "a {}", js: ""), forHost: "clear.test")
        store.setStyle(SiteStyle(css: "   ", js: "\n"), forHost: "clear.test")
        XCTAssertNil(store.style(forHost: "clear.test"))
    }

    func testStylesSurviveANewStoreInstance() {
        SiteStyleStore(defaults: defaults).setStyle(SiteStyle(css: "", js: "window.x = 1;"), forHost: "kept.test")
        XCTAssertEqual(SiteStyleStore(defaults: defaults).style(forHost: "kept.test")?.js, "window.x = 1;")
    }

    func testJSStringLiteralRoundTripsAwkwardText() throws {
        let text = "a[href=\"x\"] {\n  content: '\\';\n}\u{2028}/* </script> */"
        let literal = SiteStyle.jsStringLiteral(text)
        let parsed = try JSONSerialization.jsonObject(with: Data(("[" + literal + "]").utf8)) as? [String]
        XCTAssertEqual(parsed, [text])
    }

    func testUserScriptsFollowWhichPartsHaveText() {
        XCTAssertTrue(SiteStyle(css: " ", js: "\n").userScripts.isEmpty)

        let cssOnly = SiteStyle(css: "p {}", js: "").userScripts
        XCTAssertEqual(cssOnly.count, 1)
        XCTAssertEqual(cssOnly.first?.injectionTime, .atDocumentStart)

        let jsOnly = SiteStyle(css: "", js: "1;").userScripts
        XCTAssertEqual(jsOnly.count, 1)
        XCTAssertEqual(jsOnly.first?.injectionTime, .atDocumentEnd)

        XCTAssertEqual(SiteStyle(css: "p {}", js: "1;").userScripts.count, 2)
    }
}

/// Runs the scripts in a real web view, so the CSS and JavaScript are checked against the page, not their source.
final class SiteStyleBehaviorTests: XCTestCase {

    private func loadPage(_ html: String, style: SiteStyle) -> WKWebView {
        let config = WKWebViewConfiguration()
        for script in style.userScripts {
            config.userContentController.addUserScript(script)
        }
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(html, baseURL: URL(string: "https://style.test/"))
        XCTAssertTrue(pump(until: { waiter.finished }), "page did not load")
        return webView
    }

    func testCSSIsAppliedToThePage() throws {
        let webView = loadPage("<html><body><p data-x=\"1\">hi</p></body></html>",
                               style: SiteStyle(css: "p[data-x=\"1\"] { color: rgb(0, 128, 0); }", js: ""))
        XCTAssertEqual(try evaluate("getComputedStyle(document.querySelector('p')).color", in: webView),
                       "rgb(0, 128, 0)")
    }

    func testCSSWithQuotesAndLineBreaksDoesNotBreakTheScript() throws {
        let css = "p { color: rgb(255, 0, 0); }\n/* a \"quoted\" comment\n */"
        let webView = loadPage("<html><body><p>hi</p></body></html>", style: SiteStyle(css: css, js: ""))
        XCTAssertEqual(try evaluate("getComputedStyle(document.querySelector('p')).color", in: webView),
                       "rgb(255, 0, 0)")
    }

    func testJavaScriptRunsOnceThePageHasLoaded() throws {
        let webView = loadPage("<html><body></body></html>",
                               style: SiteStyle(css: "", js: "document.body.setAttribute('data-perch', 'ran');"))
        XCTAssertEqual(try evaluate("document.body.getAttribute('data-perch') || 'missing'", in: webView), "ran")
    }
}

final class SiteStyleInstallTests: XCTestCase {

    /// The shared store is used by `installUserScripts(host:)`, so the test host is removed when it ends.
    func testInstallUserScriptsAddsTheHostsStyle() {
        let host = "perch-style-\(UUID().uuidString.prefix(8).lowercased()).test"
        addTeardownBlock { SiteStyleStore.shared.setStyle(SiteStyle(css: "", js: ""), forHost: host) }

        let controller = WKUserContentController()
        WebViewFactory.installUserScripts(into: controller, host: host)
        let baseline = controller.userScripts.count

        SiteStyleStore.shared.setStyle(SiteStyle(css: "p {}", js: "1;"), forHost: host)
        WebViewFactory.installUserScripts(into: controller, host: host)
        XCTAssertEqual(controller.userScripts.count, baseline + 2)

        // Without a host (before the first navigation) the style is not added.
        WebViewFactory.installUserScripts(into: controller)
        XCTAssertEqual(controller.userScripts.count, baseline)
    }
}
