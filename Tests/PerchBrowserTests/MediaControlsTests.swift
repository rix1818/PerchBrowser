import WebKit
import XCTest
@testable import PerchBrowser

final class MediaWhenHiddenSettingsTests: XCTestCase {

    private func uniqueHost() -> String {
        "perch-media-\(UUID().uuidString.prefix(8).lowercased()).example"
    }

    func testDefaultIsKeepPlaying() {
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: uniqueHost()))
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: nil))
    }

    func testPauseCoversTheSiteAndItsSubdomains() {
        let host = uniqueHost()
        addTeardownBlock { Settings.shared.setPausesMediaWhenHidden(false, forHost: host) }

        Settings.shared.setPausesMediaWhenHidden(true, forHost: host)
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: host))
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: "video.\(host)"))
        XCTAssertEqual(Settings.shared.mediaPauseMatch(forHost: "video.\(host)"), host)
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: host.uppercased()))
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: "x" + host))
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: host + ".evil.test"))
    }

    func testTurningPauseOffFromSubdomainClearsParentEntry() {
        let host = uniqueHost()
        addTeardownBlock { Settings.shared.setPausesMediaWhenHidden(false, forHost: host) }

        Settings.shared.setPausesMediaWhenHidden(true, forHost: host)
        Settings.shared.setPausesMediaWhenHidden(false, forHost: "video.\(host)")
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: host))
    }

    func testPrivateModeExemptionIsSessionOnly() {
        let host = uniqueHost()
        let priorPrivate = Settings.shared.privateMode
        addTeardownBlock {
            Settings.shared.clearPrivateBlockingOffHosts()
            Settings.shared.privateMode = priorPrivate
        }

        Settings.shared.privateMode = true
        Settings.shared.setPausesMediaWhenHidden(true, forHost: host)
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: host))
        XCTAssertFalse(Settings.shared.mediaPauseHosts.contains(host))

        Settings.shared.clearPrivateBlockingOffHosts()
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: host))
    }
}

final class MediaControlsTests: XCTestCase {

    func testParseMapsEveryScriptResult() {
        XCTAssertEqual(MediaControls.PictureInPictureResult.parse("entered"), .entered)
        XCTAssertEqual(MediaControls.PictureInPictureResult.parse("exited"), .exited)
        XCTAssertEqual(MediaControls.PictureInPictureResult.parse("nothingPlaying"), .nothingPlaying)
        XCTAssertEqual(MediaControls.PictureInPictureResult.parse("unsupported"), .unsupported)
        XCTAssertEqual(MediaControls.PictureInPictureResult.parse("failed:NotAllowedError: no gesture"),
                       .failed("NotAllowedError: no gesture"))
    }

    func testParseTreatsMissingOrUnknownResponseAsFailure() {
        XCTAssertEqual(MediaControls.PictureInPictureResult.parse(nil), .failed("no response from the page"))
        XCTAssertEqual(MediaControls.PictureInPictureResult.parse("something else"),
                       .failed("no response from the page"))
    }

    /// A page with no media: the probe must run and report "not playing".
    func testPlayingProbeIsFalseOnPageWithoutMedia() throws {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<html><body><p>No media here.</p></body></html>",
                               baseURL: URL(string: "https://media.test/"))
        XCTAssertTrue(pump(until: { waiter.finished }), "page did not load")

        var playing: Bool?
        MediaControls.isPlaying(in: webView) { playing = $0 }
        XCTAssertTrue(pump(until: { playing != nil }), "requestMediaPlaybackState did not return")
        XCTAssertEqual(playing, false)
    }
}
