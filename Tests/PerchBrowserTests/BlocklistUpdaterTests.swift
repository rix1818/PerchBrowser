import WebKit
import XCTest
@testable import PerchBrowser

final class BlocklistUpdaterTests: XCTestCase {

    private var folder: URL!
    private var priorFolder: URL!
    private var priorFetch: ((URL, @escaping (Result<Data, Error>) -> Void) -> Void)!
    private var priorSwitches: [Blocklists.Category: Bool] = [:]
    private var priorUpdates: Bool!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("perch-updates-\(UUID().uuidString)")
        priorFolder = Blocklists.downloadsDirectory
        priorFetch = BlocklistUpdater.fetch
        for category in Blocklists.Category.allCases {
            priorSwitches[category] = category.isEnabled
        }
        priorUpdates = Settings.shared.autoUpdateLists
        Blocklists.downloadsDirectory = folder
        setEnabled(.ads, true)
        addTeardownBlock {
            for category in Blocklists.Category.allCases {
                Blocklists.revertToBundled(category)
                self.setEnabled(category, self.priorSwitches[category] ?? true)
            }
            Blocklists.downloadsDirectory = self.priorFolder
            BlocklistUpdater.fetch = self.priorFetch
            Settings.shared.autoUpdateLists = self.priorUpdates
            try? FileManager.default.removeItem(at: self.folder)
        }
    }

    private func setEnabled(_ category: Blocklists.Category, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: category.settingsKey)
    }

    /// A small but valid filter list (the `[Adblock Plus` header plus enough rules to pass the size check).
    private func validList(_ domain: String = "ads.example") -> Data {
        let body = String(repeating: "||\(domain)^\n", count: 100)
        return Data(("[Adblock Plus 2.0]\n" + body).utf8)
    }

    func testOnlyRealFilterListsAreAccepted() {
        XCTAssertTrue(BlocklistUpdater.isFilterList(validList()))

        let html = Data(("<!DOCTYPE html><html><body>" + String(repeating: "x", count: 2_000)).utf8)
        XCTAssertFalse(BlocklistUpdater.isFilterList(html), "an HTML error page is not a list")
        XCTAssertFalse(BlocklistUpdater.isFilterList(Data("[Adblock Plus 2.0]\n||a^".utf8)), "too small")
        XCTAssertFalse(BlocklistUpdater.isFilterList(Data()), "empty body")
    }

    func testDownloadedListGetsItsOwnTagAndRevertsToBundled() throws {
        XCTAssertTrue(try Blocklists.installDownload(validList(), for: .ads))
        let downloaded = try XCTUnwrap(Blocklists.activeSource(.ads))
        XCTAssertTrue(downloaded.tag.hasPrefix("ads.d"), "downloaded text is named by its content")
        XCTAssertEqual(downloaded.url.deletingLastPathComponent().standardizedFileURL,
                       folder.standardizedFileURL)

        XCTAssertFalse(try Blocklists.installDownload(validList(), for: .ads),
                       "the same text again is not a change")

        Blocklists.revertToBundled(.ads)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.url.path), "downloads are deleted")
        XCTAssertNil(UserDefaults.standard.string(forKey: "perch.blocklistDownloadTag.ads"))
    }

    func testChangedDownloadGetsANewTag() throws {
        try Blocklists.installDownload(validList("one.example"), for: .ads)
        let first = try XCTUnwrap(Blocklists.activeSource(.ads)).tag
        XCTAssertTrue(try Blocklists.installDownload(validList("two.example"), for: .ads))
        let second = try XCTUnwrap(Blocklists.activeSource(.ads)).tag
        XCTAssertNotEqual(first, second, "a new version must not reuse the old compiled rules")
    }

    func testUpdateInstallsValidListsAndReportsBadOnes() {
        setEnabled(.trackers, false)
        setEnabled(.cookieBanners, false)
        let list = validList()
        BlocklistUpdater.fetch = { url, done in
            done(.success(url.host == "easylist.to" ? list : Data("<html>maintenance</html>".utf8)))
        }

        let finished = expectation(description: "update finished")
        var outcomes: [(Blocklists.Category, BlocklistUpdater.Outcome)] = []
        BlocklistUpdater.updateEnabled { results in
            outcomes = results
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)

        XCTAssertEqual(outcomes.count, 1, "only the switched-on lists are fetched")
        XCTAssertEqual(outcomes.first?.0, .ads)
        XCTAssertEqual(outcomes.first?.1, .updated)
        XCTAssertTrue(try XCTUnwrap(Blocklists.activeSource(.ads)).tag.hasPrefix("ads.d"))
        XCTAssertNotNil(UserDefaults.standard.object(forKey: "perch.blocklistLastCheck"))
    }

    func testFailedDownloadKeepsTheCurrentList() {
        setEnabled(.trackers, false)
        setEnabled(.cookieBanners, false)
        BlocklistUpdater.fetch = { _, done in done(.failure(URLError(.notConnectedToInternet))) }

        let finished = expectation(description: "update finished")
        var outcomes: [(Blocklists.Category, BlocklistUpdater.Outcome)] = []
        BlocklistUpdater.updateEnabled { results in
            outcomes = results
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)

        guard case .failed = outcomes.first?.1 else {
            return XCTFail("a network failure must be reported, not applied")
        }
        XCTAssertNil(UserDefaults.standard.string(forKey: "perch.blocklistDownloadTag.ads"))
    }

    func testWeeklyCheckSkipsWhenRecent() {
        Settings.shared.autoUpdateLists = true
        UserDefaults.standard.set(Date(), forKey: "perch.blocklistLastCheck")
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: "perch.blocklistLastCheck") }
        var fetched = false
        BlocklistUpdater.fetch = { _, _ in fetched = true }

        BlocklistUpdater.checkIfDue()
        XCTAssertFalse(fetched, "a check within the last week does nothing")
    }

    func testDownloadedRulesCompileAndReplaceTheBundledOnes() throws {
        try Blocklists.installDownload(validList("compiled.example"), for: .ads)
        XCTAssertTrue(pump(until: { Blocklists.compiled[.ads] != nil }), "the new text is compiled by WebKit")
        XCTAssertFalse(Blocklists.ruleLists(forHost: "news.test").isEmpty)
    }
}
