import XCTest
@testable import PerchBrowser

final class HistoryStoreTests: XCTestCase {

    private var file: URL!
    private var store: HistoryStore!
    private var priorPrivate: Bool!
    private var priorRetention: HistoryRetention!

    override func setUp() {
        super.setUp()
        file = FileManager.default.temporaryDirectory.appendingPathComponent("perch-history-\(UUID().uuidString).sqlite")
        store = HistoryStore(path: file)
        priorPrivate = Settings.shared.privateMode
        priorRetention = Settings.shared.historyRetention
        Settings.shared.privateMode = false
        Settings.shared.historyRetention = .ninetyDays
        addTeardownBlock {
            Settings.shared.privateMode = self.priorPrivate
            Settings.shared.historyRetention = self.priorRetention
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: self.file.path + suffix)
            }
        }
    }

    /// Waits for every queued database call, then returns the entries for `query`.
    private func results(_ query: String = "") -> [HistoryStore.Entry] {
        var found: [HistoryStore.Entry]?
        store.search(query) { found = $0 }
        XCTAssertTrue(pump(until: { found != nil }))
        return found ?? []
    }

    func testVisitsAreSearchableByWordPrefixInTitleOrURL() {
        store.recordVisit(url: URL(string: "https://www.example.com/guide")!, title: "Swift Concurrency Guide")
        store.recordVisit(url: URL(string: "https://news.test/today")!, title: "Headlines")

        XCTAssertEqual(results().count, 2, "an empty query lists recent visits")
        XCTAssertEqual(results("concur").map(\.url), ["https://www.example.com/guide"], "prefix of a title word")
        XCTAssertEqual(results("example").map(\.url), ["https://www.example.com/guide"], "word in the URL")
        XCTAssertTrue(results("zzz-nothing").isEmpty)
    }

    func testQueriesWithQuotesAndOperatorsDoNotBreakSearch() {
        store.recordVisit(url: URL(string: "https://quotes.test/a")!, title: "She said \"hi\" AND left")
        XCTAssertEqual(results("\"hi\"").count, 1, "quotes in the query are literal")
        XCTAssertTrue(results("NOT *").isEmpty, "operators are plain words, not FTS syntax")
        XCTAssertTrue(results("???").isEmpty, "punctuation-only queries do not break FTS5")
        XCTAssertTrue(results("---").isEmpty, "hyphen-only queries do not break FTS5")
    }

    func testRetentionAndClearDoNotCreateDatabaseWhenUnused() {
        store.applyRetention(.off)
        store.clear()
        // Drain the serial queue by running a short wait on the main run loop.
        _ = pump(until: { false }, timeout: 0.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                       "unused history store must stay lazy when no visits were ever recorded")
    }

    func testRepeatedLoadOfSameURLIsOneVisit() {
        let url = URL(string: "https://repeat.test/page")!
        let start = Date()
        store.recordVisit(url: url, title: "Page", at: start)
        store.recordVisit(url: url, title: "Page", at: start.addingTimeInterval(5))
        XCTAssertEqual(results().count, 1, "a reload within the window is not a new visit")

        store.recordVisit(url: url, title: "Page", at: start.addingTimeInterval(120))
        XCTAssertEqual(results().count, 2, "a later visit is recorded")
    }

    func testPrivateModeRecordsNothing() {
        Settings.shared.privateMode = true
        store.recordVisit(url: URL(string: "https://private.test/")!, title: "Secret")
        XCTAssertTrue(results().isEmpty)
    }

    func testOnlyWebPagesAreRecorded() {
        store.recordVisit(url: URL(string: "file:///Users/someone/doc.html")!, title: "Local")
        store.recordVisit(url: URL(string: "about:blank")!, title: "")
        XCTAssertTrue(results().isEmpty)
    }

    func testNoHistorySettingStopsRecording() {
        Settings.shared.historyRetention = .off
        store.recordVisit(url: URL(string: "https://off.test/")!, title: "Off")
        XCTAssertTrue(results().isEmpty)
    }

    func testRetentionRemovesOlderVisits() {
        let now = Date()
        store.recordVisit(url: URL(string: "https://old.test/")!, title: "Old",
                          at: now.addingTimeInterval(-40 * 86_400))
        store.recordVisit(url: URL(string: "https://recent.test/")!, title: "Recent", at: now)
        XCTAssertEqual(results().count, 2)

        store.applyRetention(.thirtyDays)
        XCTAssertEqual(results().map(\.title), ["Recent"])
        XCTAssertTrue(results("old").isEmpty, "the search index drops removed visits too")
    }

    func testForeverKeepsOldVisits() {
        store.recordVisit(url: URL(string: "https://ancient.test/")!, title: "Ancient",
                          at: Date().addingTimeInterval(-900 * 86_400))
        store.applyRetention(.forever)
        XCTAssertEqual(results().count, 1)
    }

    func testNoHistoryDeletesWhatIsStored() {
        store.recordVisit(url: URL(string: "https://kept.test/")!, title: "Kept")
        XCTAssertEqual(results().count, 1)
        store.applyRetention(.off)
        XCTAssertTrue(results().isEmpty)
    }

    func testClearRemovesEverything() {
        store.recordVisit(url: URL(string: "https://a.test/")!, title: "A")
        store.recordVisit(url: URL(string: "https://b.test/")!, title: "B")
        store.clear()
        XCTAssertTrue(results().isEmpty)
        XCTAssertTrue(results("a").isEmpty)
    }
}
