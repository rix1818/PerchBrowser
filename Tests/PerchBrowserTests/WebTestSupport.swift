import WebKit
import XCTest
@testable import PerchBrowser

// Shared helpers for tests that drive a real WKWebView and WebKit's content-rule compiler.
extension XCTestCase {

    /// Compiles one rule list with WebKit and removes it again when the test ends (WebKit caches it on disk).
    func compileRuleList(_ data: Data, identifier: String) throws -> WKContentRuleList {
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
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

    /// Lets the main run loop turn until `condition` holds (or the timeout passes).
    func pump(until condition: () -> Bool, timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        return condition()
    }

    /// Runs JavaScript in `webView` and returns its string result.
    func evaluate(_ script: String, in webView: WKWebView) throws -> String {
        var value: String?
        var returned = false
        webView.evaluateJavaScript(script) { result, _ in
            value = result as? String
            returned = true
        }
        XCTAssertTrue(pump(until: { returned }), "script did not return")
        return try XCTUnwrap(value)
    }
}

/// Tells a test when a web view has finished (or failed) its navigation.
final class LoadWaiter: NSObject, WKNavigationDelegate {
    var finished = false
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finished = true }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { finished = true }
}
