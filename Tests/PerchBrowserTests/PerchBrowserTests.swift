import AppKit
import WebKit
import XCTest
@testable import PerchBrowser

final class PerchBrowserTests: XCTestCase {

    // MARK: - AddressBarController.resolve

    func testResolveExplicitURLs() {
        let tmpl = SearchEngine.google.template
        XCTAssertEqual(AddressBarController.resolve("https://example.com/a?b=1", searchTemplate: tmpl)?.absoluteString,
                       "https://example.com/a?b=1")
        XCTAssertEqual(AddressBarController.resolve("http://example.com", searchTemplate: tmpl)?.absoluteString,
                       "http://example.com")
        XCTAssertEqual(AddressBarController.resolve("about:blank", searchTemplate: tmpl)?.absoluteString,
                       "about:blank")
    }

    func testResolveBareHostsAndLocalServers() {
        let tmpl = SearchEngine.google.template
        XCTAssertEqual(AddressBarController.resolve("example.com", searchTemplate: tmpl)?.absoluteString,
                       "https://example.com")
        XCTAssertEqual(AddressBarController.resolve("localhost:3000/api", searchTemplate: tmpl)?.absoluteString,
                       "http://localhost:3000/api")
        XCTAssertEqual(AddressBarController.resolve("127.0.0.1:8080", searchTemplate: tmpl)?.absoluteString,
                       "http://127.0.0.1:8080")
        XCTAssertEqual(AddressBarController.resolve("[::1]:8000", searchTemplate: tmpl)?.absoluteString,
                       "http://[::1]:8000")
    }

    func testResolveSearchQueriesAndEmptyInput() {
        let tmpl = SearchEngine.duckDuckGo.template
        XCTAssertNil(AddressBarController.resolve("   \n ", searchTemplate: tmpl))
        XCTAssertEqual(AddressBarController.resolve("swift + xcode & tests", searchTemplate: tmpl)?.absoluteString,
                       "https://duckduckgo.com/?q=swift%20%2B%20xcode%20%26%20tests")
    }

    // MARK: - Tab & MemoryReporter

    func testTabDisplayTitleFallback() {
        let empty = Tab()
        XCTAssertEqual(empty.displayTitle, "New Tab")

        let withURL = Tab(url: URL(string: "https://developer.apple.com/documentation"))
        XCTAssertEqual(withURL.displayTitle, "developer.apple.com")

        let withTitle = Tab(url: URL(string: "https://developer.apple.com"), title: "Apple Docs")
        XCTAssertEqual(withTitle.displayTitle, "Apple Docs")
    }

    func testMemoryReporterReturnsPositiveFootprint() {
        let bytes = MemoryReporter.footprintBytes()
        XCTAssertNotNil(bytes)
        XCTAssertGreaterThan(bytes ?? 0, 0)
        XCTAssertTrue(MemoryReporter.formattedFootprint().hasSuffix(" MB"))
    }

    // MARK: - WebNavigationHandler: crash handling

    func testWebContentTerminationNotifiesForegroundDelegate() {
        final class SpyDelegate: WebNavigationHandlerDelegate {
            var terminatedCount = 0
            func navigationHandlerDidStartNavigation() {}
            func navigationHandler(didFailWith message: String, failingURL: URL?) {}
            func navigationHandlerModalWillBegin() {}
            func navigationHandlerModalDidEnd() {}
            func navigationHandlerWebContentDidTerminate() { terminatedCount += 1 }
        }

        let handler = WebNavigationHandler()
        let spy = SpyDelegate()
        handler.delegate = spy

        let fgView = WKWebView(frame: .zero)
        let bgView = WKWebView(frame: .zero)
        var terminatedBackground: WKWebView?
        handler.isForeground = { $0 === fgView }
        handler.onBackgroundProcessTerminated = { terminatedBackground = $0 }

        handler.webViewWebContentProcessDidTerminate(fgView)
        XCTAssertEqual(spy.terminatedCount, 1)
        XCTAssertNil(terminatedBackground)

        handler.webViewWebContentProcessDidTerminate(bgView)
        XCTAssertEqual(spy.terminatedCount, 1)
        XCTAssertTrue(terminatedBackground === bgView)
    }

    // MARK: - WebViewFactory user scripts (iframe links & web fullscreen)

    func testKeepNavigationScriptOnlyAffectsMainFrame() {
        let webView = WebViewFactory.makeWebView(profileID: ProfileStore.defaultID)
        let loaded = expectation(description: "page loaded")

        final class LoadWaiter: NSObject, WKNavigationDelegate {
            let onFinish: () -> Void
            init(_ onFinish: @escaping () -> Void) { self.onFinish = onFinish }
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish() }
        }
        let waiter = LoadWaiter { loaded.fulfill() }
        webView.navigationDelegate = waiter

        let html = """
        <!doctype html>
        <a id="main-link" href="https://example.com" target="_blank">Main</a>
        <iframe id="embed" srcdoc='<a id="inner-link" href="https://example.com" target="_blank">Inner</a>'></iframe>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "https://example.com"))
        wait(for: [loaded], timeout: 5)

        let checked = expectation(description: "script checked")
        let js = """
        (function () {
          var mainPatched = Boolean(window.__perchPatched);
          var iframe = document.getElementById('embed');
          var innerPatched = Boolean(iframe.contentWindow && iframe.contentWindow.__perchPatched);
          return { mainPatched: mainPatched, innerPatched: innerPatched };
        })()
        """
        webView.evaluateJavaScript(js) { result, error in
            XCTAssertNil(error)
            let dict = result as? [String: Any]
            XCTAssertEqual(dict?["mainPatched"] as? Bool, true)
            XCTAssertEqual(dict?["innerPatched"] as? Bool, false)
            checked.fulfill()
        }
        wait(for: [checked], timeout: 5)
        withExtendedLifetime(waiter) {}
    }

    func testWebFullscreenEnterAndExit() {
        let webView = WebViewFactory.makeWebView(profileID: ProfileStore.defaultID)
        let loaded = expectation(description: "page loaded")

        final class LoadWaiter: NSObject, WKNavigationDelegate {
            let onFinish: () -> Void
            init(_ onFinish: @escaping () -> Void) { self.onFinish = onFinish }
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish() }
        }
        let waiter = LoadWaiter { loaded.fulfill() }
        webView.navigationDelegate = waiter

        webView.loadHTMLString("<!doctype html><div id='player'></div>", baseURL: nil)
        wait(for: [loaded], timeout: 5)

        let checked = expectation(description: "fullscreen toggled")
        let js = """
        (function () {
          var el = document.getElementById('player');
          el.requestFullscreen();
          var entered = document.fullscreenElement === el && el.classList.contains('perch-web-fs');
          document.exitFullscreen();
          var exited = document.fullscreenElement === null && !el.classList.contains('perch-web-fs');
          return { entered: entered, exited: exited };
        })()
        """
        webView.evaluateJavaScript(js) { result, error in
            XCTAssertNil(error)
            let dict = result as? [String: Any]
            XCTAssertEqual(dict?["entered"] as? Bool, true)
            XCTAssertEqual(dict?["exited"] as? Bool, true)
            checked.fulfill()
        }
        wait(for: [checked], timeout: 5)
        withExtendedLifetime(waiter) {}
    }

    // MARK: - Phase 1: idle timeout, battery saver, zoom, tab limit

    func testIdleIntervalPresetsAndBatterySaver() {
        let originalMinutes = Settings.shared.idleSuspendMinutes
        let originalSaver = Settings.shared.batterySaver
        defer {
            Settings.shared.idleSuspendMinutes = originalMinutes
            Settings.shared.batterySaver = originalSaver
        }

        Settings.shared.batterySaver = false
        Settings.shared.idleSuspendMinutes = 0
        XCTAssertNil(Settings.shared.effectiveIdleInterval, "0 means never suspend")

        Settings.shared.idleSuspendMinutes = 5
        XCTAssertEqual(Settings.shared.effectiveIdleInterval, 300)

        // Battery saver caps the timeout at its own value and turns "never" into that value.
        Settings.shared.batterySaver = true
        XCTAssertEqual(Settings.shared.effectiveIdleInterval, TimeInterval(Config.batterySaverIdleMinutes * 60))
        Settings.shared.idleSuspendMinutes = 0
        XCTAssertEqual(Settings.shared.effectiveIdleInterval, TimeInterval(Config.batterySaverIdleMinutes * 60))
    }

    func testUnknownIdleMinutesFallsBackToDefault() {
        let original = Settings.shared.idleSuspendMinutes
        defer { Settings.shared.idleSuspendMinutes = original }

        UserDefaults.standard.set(7, forKey: Settings.Key.idleSuspendMinutes) // not a preset
        XCTAssertEqual(Settings.shared.idleSuspendMinutes, Config.defaultIdleSuspendMinutes)
    }

    func testPageZoomIsRememberedPerHostAndResetsAtOneHundredPercent() {
        let host = "zoom-test.invalid"
        defer { Settings.shared.setPageZoom(nil, forHost: host) }

        XCTAssertNil(Settings.shared.pageZoom(forHost: host))
        Settings.shared.setPageZoom(1.5, forHost: host)
        XCTAssertEqual(Settings.shared.pageZoom(forHost: host), 1.5)
        Settings.shared.setPageZoom(1.0, forHost: host)
        XCTAssertNil(Settings.shared.pageZoom(forHost: host), "100 % is the default and is not stored")
    }

    func testTabLimitIsSixteen() {
        let originalTabs = Settings.shared.savedTabs
        let originalIndex = Settings.shared.savedSelectedIndex
        defer {
            Settings.shared.savedTabs = originalTabs
            Settings.shared.savedSelectedIndex = originalIndex
        }

        // Private tabs are never saved, so filling the strip leaves the user's saved tabs alone.
        let manager = TabManager()
        while manager.canAddTab { XCTAssertTrue(manager.newTab(profileID: ProfileStore.privateID)) }
        XCTAssertEqual(manager.tabs.count, Config.maxTabs)
        XCTAssertEqual(Config.maxTabs, 16)
        XCTAssertFalse(manager.newTab(profileID: ProfileStore.privateID))
    }

    // MARK: - TabManager memory pressure

    func testMemoryPressureReleasesBackgroundTabsButKeepsFlag() {
        let originalTabs = Settings.shared.savedTabs
        let originalIndex = Settings.shared.savedSelectedIndex
        defer {
            Settings.shared.savedTabs = originalTabs
            Settings.shared.savedSelectedIndex = originalIndex
        }

        let manager = TabManager()
        manager.ensureLive()
        XCTAssertTrue(manager.setKeepAlive(true, at: 0))
        // A private tab is never saved, so this does not touch the user's real saved tabs.
        XCTAssertTrue(manager.newTab(profileID: ProfileStore.privateID))

        // Tab 0 is now parked in background; tab 1 is foreground.
        XCTAssertEqual(manager.liveWebViewCount, 2)

        manager.releaseBackgroundForMemoryPressure()
        XCTAssertEqual(manager.liveWebViewCount, 1)
        XCTAssertTrue(manager.tabs[0].keepAlive)
    }
}
