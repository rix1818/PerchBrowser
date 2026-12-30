import XCTest
@testable import PerchBrowser

final class FuzzyMatchTests: XCTestCase {

    func testLettersMustAppearInOrder() {
        XCTAssertNil(FuzzyMatch.score("zz", in: "example"), "a letter missing from the text")
        XCTAssertNil(FuzzyMatch.score("ba", in: "ab"), "letters out of order")
        XCTAssertNotNil(FuzzyMatch.score("ae", in: "example"), "letters in order with gaps")
    }

    func testCaseAndSpacesAreIgnored() {
        XCTAssertNotNil(FuzzyMatch.score("SWIFT", in: "swift guide"))
        XCTAssertNotNil(FuzzyMatch.score("swift gu", in: "Swift Guide"))
        XCTAssertEqual(FuzzyMatch.score("", in: "anything"), 0, "an empty query matches everything")
    }

    func testContiguousMatchOutranksScatteredOne() throws {
        let contiguous = try XCTUnwrap(FuzzyMatch.score("exam", in: "example"))
        let scattered = try XCTUnwrap(FuzzyMatch.score("exam", in: "e x a m ple"))
        XCTAssertGreaterThan(contiguous, scattered)
    }

    func testWordStartOutranksMidWord() throws {
        // Both matches are contiguous "gu" runs; only the first starts a word.
        let wordStart = try XCTUnwrap(FuzzyMatch.score("gu", in: "Swift Guide"))
        let midWord = try XCTUnwrap(FuzzyMatch.score("gu", in: "Xxgux"))
        XCTAssertGreaterThan(wordStart, midWord)
    }
}

final class QuickSwitcherSearchTests: XCTestCase {

    private func tab(_ title: String, _ url: String, index: Int) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "tab-\(index)", target: .tab(index), title: title, subtitle: url, isOpenTab: true)
    }

    private func page(_ title: String, _ url: String, id: Int64) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "page-\(id)", target: .page(URL(string: url)!), title: title, subtitle: url,
                          isOpenTab: false)
    }

    func testEmptyQueryListsOpenTabsThenHistory() {
        let tabs = [tab("One", "https://one.test/", index: 0), tab("Two", "https://two.test/", index: 1)]
        let history = [page("Old", "https://old.test/", id: 1)]
        XCTAssertEqual(QuickSwitcherSearch.rank(query: "", tabs: tabs, history: history).map(\.id),
                       ["tab-0", "tab-1", "page-1"])
    }

    func testHistoryPageAlreadyOpenInATabAppearsOnce() {
        let tabs = [tab("Docs", "https://docs.test/", index: 0)]
        let history = [page("Docs", "https://docs.test/", id: 7), page("Other", "https://other.test/", id: 8)]
        let ids = QuickSwitcherSearch.rank(query: "", tabs: tabs, history: history).map(\.id)
        XCTAssertEqual(ids, ["tab-0", "page-8"])
    }

    func testDuplicateHistoryURLsAppearOnce() {
        let history = [
            page("Docs (newest)", "https://docs.test/", id: 10),
            page("Other", "https://other.test/", id: 9),
            page("Docs (older)", "https://docs.test/", id: 8),
        ]
        let ids = QuickSwitcherSearch.rank(query: "", tabs: [], history: history).map(\.id)
        XCTAssertEqual(ids, ["page-10", "page-9"])
    }

    func testQueryRanksByFuzzyScoreWithOpenTabBoost() {
        let tabs = [tab("Swift Guide", "https://guide.test/", index: 0)]
        let history = [page("Swift Guide", "https://guide.test/", id: 1),       // same page, already open: dropped
                       page("Weather today", "https://weather.test/", id: 2)]
        let results = QuickSwitcherSearch.rank(query: "swg", tabs: tabs, history: history)
        XCTAssertEqual(results.map(\.id), ["tab-0"])
    }

    func testNonMatchingRowsAreLeftOut() {
        let history = [page("Cooking", "https://food.test/", id: 1), page("Chess", "https://chess.test/", id: 2)]
        let results = QuickSwitcherSearch.rank(query: "chess", tabs: [], history: history)
        XCTAssertEqual(results.map(\.id), ["page-2"])
    }

    func testLimitIsApplied() {
        let history = (0..<100).map { page("Page \($0)", "https://p\($0).test/", id: Int64($0)) }
        XCTAssertEqual(QuickSwitcherSearch.rank(query: "", tabs: [], history: history, limit: 10).count, 10)
        XCTAssertEqual(QuickSwitcherSearch.rank(query: "page", tabs: [], history: history, limit: 5).count, 5)
    }
}
