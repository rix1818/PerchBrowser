import WebKit
import XCTest
@testable import PerchBrowser

final class MediaWhenHiddenSettingsTests: XCTestCase {

    private func uniqueHost() -> String {
        "perch-media-\(UUID().uuidString.prefix(8).lowercased()).example"
    }

    func testDefaultIsKeepPlaying() {
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: uniqueHost(), isPrivate: false))
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: nil, isPrivate: false))
    }

    func testPauseCoversTheSiteAndItsSubdomains() {
        let host = uniqueHost()
        addTeardownBlock { Settings.shared.setPausesMediaWhenHidden(false, forHost: host, isPrivate: false) }

        Settings.shared.setPausesMediaWhenHidden(true, forHost: host, isPrivate: false)
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: host, isPrivate: false))
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: "video.\(host)", isPrivate: false))
        XCTAssertEqual(Settings.shared.mediaPauseMatch(forHost: "video.\(host)", isPrivate: false), host)
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: host.uppercased(), isPrivate: false))
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: "x" + host, isPrivate: false))
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: host + ".evil.test", isPrivate: false))
    }

    func testTurningPauseOffFromSubdomainClearsParentEntry() {
        let host = uniqueHost()
        addTeardownBlock { Settings.shared.setPausesMediaWhenHidden(false, forHost: host, isPrivate: false) }

        Settings.shared.setPausesMediaWhenHidden(true, forHost: host, isPrivate: false)
        Settings.shared.setPausesMediaWhenHidden(false, forHost: "video.\(host)", isPrivate: false)
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: host, isPrivate: false))
    }

    func testPrivateModeExemptionIsSessionOnly() {
        let host = uniqueHost()
        addTeardownBlock { Settings.shared.clearPrivateSessionExemptions() }

        Settings.shared.setPausesMediaWhenHidden(true, forHost: host, isPrivate: true)
        XCTAssertTrue(Settings.shared.pausesMediaWhenHidden(forHost: host, isPrivate: true))
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: host, isPrivate: false),
                       "a private exemption must not leak into normal tabs")
        XCTAssertFalse(Settings.shared.mediaPauseHosts.contains(host))

        Settings.shared.clearPrivateSessionExemptions()
        XCTAssertFalse(Settings.shared.pausesMediaWhenHidden(forHost: host, isPrivate: true))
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
