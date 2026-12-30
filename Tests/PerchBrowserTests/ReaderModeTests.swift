import AppKit
import WebKit
import XCTest
@testable import PerchBrowser

final class ReaderModeTests: XCTestCase {

    /// Readability.js from the source tree. The app bundle is not available under `swift test`.
    private func readabilitySource() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PerchBrowserTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repository root
            .appendingPathComponent("PerchBrowser/Readability.js")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func loadPage(_ html: String) -> WKWebView {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(html, baseURL: URL(string: "https://news.test/"))
        XCTAssertTrue(pump(until: { waiter.finished }), "page did not load")
        return webView
    }

    /// Runs reader-mode extraction on `webView` and waits for the result.
    private func extract(from webView: WKWebView, source: String?) -> ReaderMode.Article? {
        var finished = false
        var article: ReaderMode.Article?
        ReaderMode.extract(from: webView, source: source) { result in
            article = result
            finished = true
        }
        XCTAssertTrue(pump(until: { finished }), "extraction did not finish")
        return article
    }

    private static let sentence = "The quick brown fox jumps over the lazy dog while the river keeps moving past the old mill. "

    private static let articleHTML = """
    <html><head><title>Field notes on rivers | News</title>
    <script>window.__tracked = true;</script>
    </head><body>
    <nav><a href="/">Home</a> <a href="/menu" onclick="steal()">Menu</a></nav>
    <article>
    <h1>Field notes on rivers</h1>
    <p class="byline">By Ana Test</p>
    <p>\(String(repeating: sentence, count: 6))</p>
    <p>Some <a href="javascript:alert(1)">linked words</a> and <img src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" onerror="steal()" alt="river"> here.</p>
    <p>\(String(repeating: sentence, count: 4))</p>
    <script>document.body.dataset.bad = 'yes';</script>
    </article>
    <footer>Copyright notice</footer>
    </body></html>
    """

    // MARK: Extraction

    func testExtractsArticleWithoutScriptsOrEventHandlers() throws {
        let webView = loadPage(Self.articleHTML)
        let article = try XCTUnwrap(extract(from: webView, source: try readabilitySource()))

        XCTAssertTrue(article.title.contains("Field notes on rivers"), "title was \(article.title)")
        XCTAssertTrue(article.html.contains("quick brown fox"))
        XCTAssertFalse(article.html.lowercased().contains("<script"))
        XCTAssertFalse(article.html.contains("onclick"))
        XCTAssertFalse(article.html.contains("onerror"))
        XCTAssertFalse(article.html.contains("steal"))
        XCTAssertFalse(article.html.lowercased().contains("javascript:"))
        XCTAssertTrue(article.html.contains("<img"), "images should stay (only their handlers are removed)")
    }

    func testPageWithoutAnArticleReturnsNil() throws {
        let webView = loadPage("<html><body></body></html>")
        XCTAssertNil(extract(from: webView, source: try readabilitySource()))
    }

    func testMissingReadabilitySourceReturnsNilWithoutRunningAnything() {
        let webView = loadPage(Self.articleHTML)
        XCTAssertNil(extract(from: webView, source: nil))
    }

    // MARK: Reader page

    func testReaderPageEscapesTitleAndByline() {
        let article = ReaderMode.Article(title: "<b>A & B</b>", byline: "Ana <i>T</i>", siteName: "News",
                                         html: "<p>Body</p>")
        let page = ReaderMode.page(for: article, font: .serif, size: 18)

        XCTAssertTrue(page.contains("&lt;b&gt;A &amp; B&lt;/b&gt;"))
        XCTAssertTrue(page.contains("Ana &lt;i&gt;T&lt;/i&gt; · News"))
        XCTAssertFalse(page.contains("<b>A"))
    }

    func testReaderPageUsesChosenFontAndClampedSize() {
        let article = ReaderMode.Article(title: "T", byline: nil, siteName: nil, html: "<p>x</p>")

        let sans = ReaderMode.page(for: article, font: .sans, size: 40)
        XCTAssertTrue(sans.contains("font-size: 28px"), "sizes above the range are clamped")
        XCTAssertTrue(sans.contains("-apple-system"))

        let serif = ReaderMode.page(for: article, font: .serif, size: 2)
        XCTAssertTrue(serif.contains("font-size: 14px"), "sizes below the range are clamped")
        XCTAssertTrue(serif.contains("Georgia"))
    }

    func testReaderPageCarriesAContentSecurityPolicyThatBlocksScript() {
        let page = ReaderMode.page(for: ReaderMode.Article(title: "T", byline: nil, siteName: nil, html: ""),
                                   font: .serif, size: 18)
        XCTAssertTrue(page.contains("Content-Security-Policy"))
        XCTAssertTrue(page.contains("default-src 'none'"))
        XCTAssertFalse(page.contains("script-src"), "script must stay blocked by default-src 'none'")
    }

    func testCspStopsInlineScriptEvenIfOneGetsThrough() {
        // The sanitizer should have removed this; the policy is the second line of defence.
        let article = ReaderMode.Article(title: "T", byline: nil, siteName: nil,
                                         html: "<p>x</p><script>window.__ran = true;</script>")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600),
                                configuration: WKWebViewConfiguration())
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(ReaderMode.page(for: article, font: .serif, size: 18), baseURL: nil)
        XCTAssertTrue(pump(until: { waiter.finished }))
        XCTAssertEqual((try? evaluate("String(window.__ran === true)", in: webView)), "false")
    }

    // MARK: Settings

    func testReaderFontAndSizePersist() {
        let priorFont = Settings.shared.readerFont
        let priorSize = Settings.shared.readerFontSize
        addTeardownBlock {
            Settings.shared.readerFont = priorFont
            Settings.shared.readerFontSize = priorSize
        }

        Settings.shared.readerFont = .sans
        Settings.shared.readerFontSize = 22
        XCTAssertEqual(Settings.shared.readerFont, .sans)
        XCTAssertEqual(Settings.shared.readerFontSize, 22)

        Settings.shared.readerFontSize = 99
        XCTAssertEqual(Settings.shared.readerFontSize, ReaderMode.sizeRange.upperBound)
    }

    func testSizeRangeStaysOrdered() {
        XCTAssertEqual(ReaderMode.clampedSize(4), 14)
        XCTAssertEqual(ReaderMode.clampedSize(99), 28)
        XCTAssertEqual(ReaderMode.clampedSize(18), 18)
        XCTAssertTrue(ReaderMode.sizeRange.contains(ReaderMode.defaultSize))
    }
}
