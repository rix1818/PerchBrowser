import WebKit
import XCTest
@testable import PerchBrowser

final class BlocklistUpdaterTests: XCTestCase {

    private var folder: URL!
    private var priorFolder: URL!
    private var priorFetch: ((URL, @escaping (Result<Data, Error>) -> Void) -> Void)!
    private var priorSwitches: [Blocklists.Category: Bool] = [:]
    private var priorUpdates: Bool!
    private var priorLastCheck: Date?

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("perch-updates-\(UUID().uuidString)")
        priorFolder = Blocklists.downloadsDirectory
        priorFetch = BlocklistUpdater.fetch
        for category in Blocklists.Category.allCases {
            priorSwitches[category] = category.isEnabled
        }
        priorUpdates = Settings.shared.autoUpdateLists
        priorLastCheck = BlocklistUpdater.lastCheck
        Blocklists.downloadsDirectory = folder
        Settings.shared.autoUpdateLists = true
        UserDefaults.standard.removeObject(forKey: "perch.blocklistLastCheck")
        setEnabled(.ads, true)
        addTeardownBlock {
            for category in Blocklists.Category.allCases {
                Blocklists.revertToBundled(category)
                self.setEnabled(category, self.priorSwitches[category] ?? true)
            }
            Blocklists.downloadsDirectory = self.priorFolder
            BlocklistUpdater.fetch = self.priorFetch
            Settings.shared.autoUpdateLists = self.priorUpdates
            if let priorLastCheck = self.priorLastCheck {
                UserDefaults.standard.set(priorLastCheck, forKey: "perch.blocklistLastCheck")
            } else {
                UserDefaults.standard.removeObject(forKey: "perch.blocklistLastCheck")
            }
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

    func testUpdateInstallsValidListsAndReportsBadOnes() throws {
        setEnabled(.trackers, false)
        setEnabled(.cookieBanners, true)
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

        XCTAssertEqual(outcomes.count, 2, "only the switched-on lists are fetched")
        XCTAssertEqual(outcomes.first(where: { $0.0 == .ads })?.1, .updated)
        if case .failed = outcomes.first(where: { $0.0 == .cookieBanners })?.1 {
            // expected
        } else {
            XCTFail("HTML response for cookie banners must be reported as failed")
        }
        XCTAssertTrue(try XCTUnwrap(Blocklists.activeSource(.ads)).tag.hasPrefix("ads.d"))
        XCTAssertNil(UserDefaults.standard.string(forKey: "perch.blocklistDownloadTag.cookieBanners"))
        XCTAssertNotNil(BlocklistUpdater.lastCheck)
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
        XCTAssertNil(BlocklistUpdater.lastCheck, "an offline failure must not suppress updates for a week")
    }

    func testDisablingMidDownloadDoesNotInstallInFlightResult() {
        setEnabled(.trackers, false)
        setEnabled(.cookieBanners, false)
        let list = validList("late.example")
        var deliver: ((Result<Data, Error>) -> Void)?
        BlocklistUpdater.fetch = { _, done in deliver = done }

        let finished = expectation(description: "update cancelled")
        var outcomes: [(Blocklists.Category, BlocklistUpdater.Outcome)] = [(.ads, .updated)]
        BlocklistUpdater.updateEnabled { results in
            outcomes = results
            finished.fulfill()
        }

        // User turns updates OFF before the network responds.
        Settings.shared.autoUpdateLists = false
        BlocklistUpdater.disable()
        deliver?(.success(list))
        wait(for: [finished], timeout: 5)
        _ = pump(until: { false }, timeout: 0.1)

        XCTAssertTrue(outcomes.isEmpty)
        XCTAssertNil(UserDefaults.standard.string(forKey: "perch.blocklistDownloadTag.ads"))
    }

    func testLateResultOfCancelledRunDoesNotFinishTheNewRun() {
        setEnabled(.trackers, false)
        setEnabled(.cookieBanners, false)
        var deliveries: [(Result<Data, Error>) -> Void] = []
        BlocklistUpdater.fetch = { _, done in deliveries.append(done) }

        BlocklistUpdater.updateEnabled { _ in }            // run 1
        Settings.shared.autoUpdateLists = false            // OFF cancels run 1
        BlocklistUpdater.disable()
        Settings.shared.autoUpdateLists = true             // ON starts run 2
        var secondFinished = false
        BlocklistUpdater.updateEnabled { _ in secondFinished = true }
        XCTAssertEqual(deliveries.count, 2)

        deliveries[0](.success(validList("stale.example")))  // run 1 answers late
        _ = pump(until: { false }, timeout: 0.2)
        XCTAssertFalse(secondFinished, "a cancelled run must not finish the newer run")
        XCTAssertNil(UserDefaults.standard.string(forKey: "perch.blocklistDownloadTag.ads"))

        deliveries[1](.success(validList("fresh.example")))
        XCTAssertTrue(pump(until: { secondFinished }, timeout: 5))
    }

    func testConcurrentUpdateCallsCoalesceIntoOneRun() {
        setEnabled(.trackers, false)
        setEnabled(.cookieBanners, false)
        let list = validList("coalesce.example")
        var fetchCount = 0
        var deliver: ((Result<Data, Error>) -> Void)?
        BlocklistUpdater.fetch = { _, done in
            fetchCount += 1
            deliver = done
        }

        let firstDone = expectation(description: "first")
        let secondDone = expectation(description: "second")
        BlocklistUpdater.updateEnabled { _ in firstDone.fulfill() }
        BlocklistUpdater.updateEnabled { _ in secondDone.fulfill() }

        XCTAssertEqual(fetchCount, 1, "concurrent callers must share the in-flight run")
        deliver?(.success(list))
        wait(for: [firstDone, secondDone], timeout: 5)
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
        XCTAssertFalse(Blocklists.ruleLists(forHost: "news.test", isPrivate: false).isEmpty)
    }
}
