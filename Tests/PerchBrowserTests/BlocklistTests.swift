import WebKit
import XCTest
@testable import PerchBrowser

final class ABPConverterTests: XCTestCase {

    private typealias Rule = [String: Any]

    /// Converts `text` and decodes every produced list back into rule dictionaries.
    private func convert(_ text: String, maxRulesPerList: Int = ABPConverter.defaultMaxRulesPerList)
        -> (lists: [[Rule]], stats: ABPConverter.Stats) {
        let result = ABPConverter.convert(text, maxRulesPerList: maxRulesPerList)
        let lists = result.lists.map { data -> [Rule] in
            (try? JSONSerialization.jsonObject(with: data) as? [Rule]) ?? []
        }
        return (lists, result.stats)
    }

    private func trigger(_ rule: Rule) -> Rule { rule["trigger"] as? Rule ?? [:] }
    private func actionType(_ rule: Rule) -> String? { (rule["action"] as? Rule)?["type"] as? String }

    // MARK: Network filters

    func testDomainAnchorBecomesSubdomainAwareRegex() {
        let (lists, stats) = convert("||doubleclick.net^")
        XCTAssertEqual(stats.blocking, 1)
        XCTAssertEqual(trigger(lists[0][0])["url-filter"] as? String,
                       "^[^:]+://([^/]+\\.)?doubleclick\\.net[^a-zA-Z0-9_.%-]")
        XCTAssertEqual(actionType(lists[0][0]), "block")
    }

    func testPlainPatternsEscapeRegexCharacters() {
        let (lists, _) = convert("/ads.php?x=1")
        XCTAssertEqual(trigger(lists[0][0])["url-filter"] as? String, "/ads\\.php\\?x=1")
    }

    func testRegexPatternPassesThrough() {
        let (lists, _) = convert("/banner[0-9]+\\.gif/")
        XCTAssertEqual(trigger(lists[0][0])["url-filter"] as? String, "banner[0-9]+\\.gif")
    }

    func testRegexFiltersWebKitCannotParseAreSkipped() {
        // WebKit rejects counted repetition and alternation in url-filter; one bad rule fails the whole list.
        let (lists, stats) = convert("""
        /[a-z]{13,18}\\.js/
        /(td|tdbank)\\.com/
        /ok[0-9]+\\.gif/
        """)
        XCTAssertEqual(stats.blocking, 1)
        XCTAssertEqual(stats.skipped, 2)
        XCTAssertEqual(trigger(lists[0][0])["url-filter"] as? String, "ok[0-9]+\\.gif")
    }

    func testAnchorsAndWildcards() {
        let (lists, _) = convert("|https://ads.example/|")
        XCTAssertEqual(trigger(lists[0][0])["url-filter"] as? String, "^https://ads\\.example/$")

        let (wild, _) = convert("||cdn.net/ads/*.js|")
        XCTAssertEqual(trigger(wild[0][0])["url-filter"] as? String,
                       "^[^:]+://([^/]+\\.)?cdn\\.net/ads/.*\\.js$")
    }

    func testThirdPartyAndFirstPartyLoadTypes() {
        let (lists, _) = convert("||a.net^$third-party\n||b.net^$~third-party")
        XCTAssertEqual(trigger(lists[0][0])["load-type"] as? [String], ["third-party"])
        XCTAssertEqual(trigger(lists[0][1])["load-type"] as? [String], ["first-party"])
    }

    func testResourceTypesMapToWebKitNames() {
        let (lists, _) = convert("||a.net^$script,stylesheet,xmlhttprequest,subdocument")
        let types = trigger(lists[0][0])["resource-type"] as? [String]
        XCTAssertEqual(types, ["document", "raw", "script", "style-sheet"])
    }

    func testNegatedResourceTypesExcludeThoseTypes() {
        let (lists, _) = convert("||a.net^$~script")
        let types = trigger(lists[0][0])["resource-type"] as? [String] ?? []
        XCTAssertFalse(types.contains("script"))
        XCTAssertTrue(types.contains("image"))
    }

    func testDomainOptionsBecomeIfAndUnlessDomain() {
        let (lists, _) = convert("""
        ||a.net^$domain=a.com|c.com
        ||b.net^$domain=~a.com
        """)
        XCTAssertEqual(trigger(lists[0][0])["if-domain"] as? [String], ["*a.com", "*c.com"])
        XCTAssertEqual(trigger(lists[0][1])["unless-domain"] as? [String], ["*a.com"])
    }

    func testMixedIncludeAndExcludeDomainsAreSkipped() {
        // WebKit allows only one of if-domain / unless-domain per trigger, so this is skipped, not approximated.
        let (lists, stats) = convert("||a.net^$domain=a.com|~b.a.com")
        XCTAssertEqual(stats.blocking, 0)
        XCTAssertEqual(stats.skipped, 1)
        XCTAssertTrue(lists.isEmpty)
    }

    func testUnsupportedOptionsAreSkipped() {
        let (lists, stats) = convert("""
        ||x.com^$popup
        ||x.com^$redirect=noopjs
        ||x.com^$document
        @@||x.com^$generichide
        """)
        XCTAssertEqual(stats.blocking, 0)
        XCTAssertEqual(stats.exceptions, 0)
        XCTAssertEqual(stats.skipped, 4)
        XCTAssertTrue(lists.isEmpty)
    }

    func testMatchCaseSetsCaseSensitivity() {
        let (lists, _) = convert("||ok.com^$match-case")
        XCTAssertEqual(trigger(lists[0][0])["url-filter-is-case-sensitive"] as? Bool, true)
    }

    func testPatternsThatMatchEverythingAreSkipped() {
        let (lists, stats) = convert("*$image")
        XCTAssertEqual(stats.skipped, 1)
        XCTAssertTrue(lists.isEmpty)
    }

    func testNonASCIIPatternsAreSkipped() {
        let (_, stats) = convert("||exämple.com^")
        XCTAssertEqual(stats.skipped, 1)
    }

    func testExceptionsFollowBlocksInTheSameList() {
        let (lists, stats) = convert("||a.com^\n@@||good.a.com^")
        XCTAssertEqual(stats.blocking, 1)
        XCTAssertEqual(stats.exceptions, 1)
        XCTAssertEqual(actionType(lists[0][0]), "block")
        XCTAssertEqual(actionType(lists[0][1]), "ignore-previous-rules")
    }

    func testCommentsAndHeadersAreIgnored() {
        let (lists, stats) = convert("[Adblock Plus 2.0]\n! Title: test\n\n")
        XCTAssertTrue(lists.isEmpty)
        XCTAssertEqual(stats.skipped, 0)
    }

    // MARK: Element hiding

    func testGenericAndDomainElementHiding() {
        let (lists, stats) = convert("##.banner\nexample.com##.promo\n~example.com##.sidebar")
        XCTAssertEqual(stats.elementHiding, 3)
        let rules = lists.flatMap { $0 }
        XCTAssertEqual((rules[0]["action"] as? Rule)?["selector"] as? String, ".banner")
        XCTAssertEqual(trigger(rules[0])["url-filter"] as? String, ".*")
        XCTAssertNil(trigger(rules[0])["if-domain"])
        XCTAssertEqual(trigger(rules[1])["if-domain"] as? [String], ["*example.com"])
        XCTAssertEqual(trigger(rules[2])["unless-domain"] as? [String], ["*example.com"])
    }

    func testAbpOnlySelectorsAndExceptionsAreSkipped() {
        let (lists, stats) = convert("""
        ##div:has-text(Sponsored)
        ##+js(set-constant, foo, bar)
        example.com#@#.ad
        example.com#$#.x
        example.com#?#div:-abp-contains(Ad)
        """)
        XCTAssertEqual(stats.elementHiding, 0)
        XCTAssertEqual(stats.skipped, 5)
        XCTAssertTrue(lists.isEmpty)
    }

    // MARK: Chunking

    func testLargeSourcesAreSplitAndExceptionsAreRepeated() {
        var text = (0..<5).map { "||t\($0).com^" }.joined(separator: "\n")
        text += "\n@@||ok.com^\n"
        text += (0..<2).map { "##.ad\($0)" }.joined(separator: "\n")

        // Capacity 3 with one exception: two blocks per block list, and hiding rules in their own list.
        let (lists, stats) = convert(text, maxRulesPerList: 3)
        XCTAssertEqual(stats.blocking, 5)
        XCTAssertEqual(stats.elementHiding, 2)

        let blockLists = lists.filter { $0.first.flatMap(actionType) == "block" }
        let hideLists = lists.filter { $0.first.flatMap(actionType) == "css-display-none" }
        XCTAssertEqual(blockLists.count, 3)
        XCTAssertEqual(hideLists.count, 1)
        for list in blockLists {
            XCTAssertEqual(actionType(list.last ?? [:]), "ignore-previous-rules")
            XCTAssertTrue(list.count <= 3)
        }
        for list in hideLists {
            XCTAssertTrue(list.allSatisfy { actionType($0) == "css-display-none" })
        }
    }

    // MARK: WebKit accepts the output

    func testConvertedRulesCompileInWebKit() throws {
        let text = """
        ||doubleclick.net^$third-party
        ||ads.example.com^$script,image,domain=foo.com
        ||cdn.net/ads/*.js|
        /banner[0-9]+\\.gif/
        |https://ads.example/|
        ||x.com^$domain=a.com|c.com,xmlhttprequest,~script
        ||ok.com^$match-case
        @@||goodsite.com^$domain=example.com
        example.com##.ad-banner
        ##.sponsored
        example.com,~sub.example.com##div[id^="cookie"]
        """
        let lists = ABPConverter.convert(text).lists
        XCTAssertFalse(lists.isEmpty)
        for (index, data) in lists.enumerated() {
            _ = try compileRuleList(data, identifier: "test.synthetic.\(index).\(UUID().uuidString)")
        }
    }

    /// End to end: converted element-hiding rules, compiled by WebKit and attached to a web view, really hide
    /// the element on the page.
    func testConvertedElementHidingRuleHidesTheElement() throws {
        let rules = ABPConverter.convert("##.ad-banner\nexample.org##.promo-box").lists
        let config = WKWebViewConfiguration()
        config.userContentController.add(try compileRuleList(rules[0], identifier: "test.hide.\(UUID().uuidString)"))
        let webView = WKWebView(frame: .zero, configuration: config)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter

        webView.loadHTMLString("""
        <html><body>
          <div id="ad" class="ad-banner">ad</div>
          <div id="keep" class="content">content</div>
        </body></html>
        """, baseURL: URL(string: "https://news.test/"))
        XCTAssertTrue(pump(until: { waiter.finished }), "page did not load")

        XCTAssertEqual(try evaluate("getComputedStyle(document.getElementById('ad')).display", in: webView), "none")
        XCTAssertEqual(try evaluate("getComputedStyle(document.getElementById('keep')).display", in: webView), "block")
    }

    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        var finished = false
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finished = true }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) { finished = true }
    }

    /// Lets the main run loop turn until `condition` holds (or the timeout passes).
    private func pump(until condition: () -> Bool, timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        return condition()
    }

    private func evaluate(_ script: String, in webView: WKWebView) throws -> String {
        var value: String?
        var returned = false
        webView.evaluateJavaScript(script) { result, _ in
            value = result as? String
            returned = true
        }
        XCTAssertTrue(pump(until: { returned }), "script did not return")
        return try XCTUnwrap(value)
    }

    func testBundledListsCompileInWebKit() throws {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PerchBrowser/Blocklists")
        for name in ["easylist", "easyprivacy", "easylist-cookie"] {
            let text = try String(contentsOf: directory.appendingPathComponent("\(name).txt"), encoding: .utf8)
            let result = ABPConverter.convert(text)
            XCTAssertFalse(result.lists.isEmpty, name)
            for (index, data) in result.lists.enumerated() {
                _ = try compileRuleList(data, identifier: "test.\(name).\(index).\(UUID().uuidString)")
            }
        }
    }

    private func compileRuleList(_ data: Data, identifier: String) throws -> WKContentRuleList {
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        // Compiled lists are cached by WebKit on disk; remove each one so test runs leave nothing behind.
        addTeardownBlock { WKContentRuleListStore.default()?.removeContentRuleList(forIdentifier: identifier) { _ in } }
        let done = expectation(description: "compile \(identifier)")
        var output: Result<WKContentRuleList, Error>?
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier,
                                                                encodedContentRuleList: json) { list, error in
            if let error {
                output = .failure(error)
            } else if let list {
                output = .success(list)
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 120)
        return try XCTUnwrap(output).get()
    }
}

final class HTTPSOnlyTests: XCTestCase {

    func testLocalHostsAreNeverUpgraded() {
        XCTAssertTrue(WebNavigationHandler.isLocalHost("localhost"))
        XCTAssertTrue(WebNavigationHandler.isLocalHost("router.local"))
        XCTAssertTrue(WebNavigationHandler.isLocalHost("intranet"))
        XCTAssertTrue(WebNavigationHandler.isLocalHost("192.168.1.1"))
        XCTAssertTrue(WebNavigationHandler.isLocalHost("::1"))
        XCTAssertTrue(WebNavigationHandler.isLocalHost("::ffff:127.0.0.1"))
        XCTAssertTrue(WebNavigationHandler.isLocalHost("LOCALHOST"))
        XCTAssertTrue(WebNavigationHandler.isLocalHost("Router.LOCAL"))
        XCTAssertFalse(WebNavigationHandler.isLocalHost("example.com"))
    }

    func testBlocklistCategoriesDefaultToOn() {
        for category in Blocklists.Category.allCases {
            XCTAssertTrue(Settings.shared.isBlocklistEnabled(category), category.rawValue)
        }
        XCTAssertTrue(Settings.shared.httpsOnly)
    }
}
