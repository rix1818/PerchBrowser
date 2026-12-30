import XCTest
@testable import PerchBrowser

final class AddressSuggestionsTests: XCTestCase {

    private func tab(_ title: String, _ url: String, index: Int) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "tab-\(index)", target: .tab(index), title: title, subtitle: url, isOpenTab: true)
    }

    private func favorite(_ title: String, _ url: String) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "favorite-\(url)", target: .page(URL(string: url)!), title: title, subtitle: url,
                          isOpenTab: false, isFavorite: true)
    }

    private func page(_ title: String, _ url: String, id: Int64) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "page-\(id)", target: .page(URL(string: url)!), title: title, subtitle: url,
                          isOpenTab: false)
    }

    func testEmptyOrWhitespaceTextGivesNoSuggestions() {
        let tabs = [tab("Docs", "https://docs.test/", index: 0)]
        XCTAssertEqual(AddressBarController.suggestions(for: "", tabs: tabs, favorites: [], history: []), [])
        XCTAssertEqual(AddressBarController.suggestions(for: "   ", tabs: tabs, favorites: [], history: []), [])
    }

    func testNonMatchingTextGivesNoSuggestions() {
        let history = [page("Cooking", "https://food.test/", id: 1)]
        XCTAssertEqual(AddressBarController.suggestions(for: "zzq", tabs: [], favorites: [], history: history), [])
    }

    func testTypedTextMatchesTabsFavoritesAndHistory() {
        let rows = AddressBarController.suggestions(
            for: "guide",
            tabs: [tab("Swift Guide", "https://guide.test/tab", index: 0)],
            favorites: [favorite("Swift Guide Saved", "https://guide.test/saved")],
            history: [page("Old Guide", "https://guide.test/old", id: 3)])
        XCTAssertEqual(Set(rows.map(\.id)), ["tab-0", "favorite-https://guide.test/saved", "page-3"])
    }

    func testResultsAreCappedAtMaxRows() {
        let history = (0..<40).map { page("Note \($0)", "https://note\($0).test/", id: Int64($0)) }
        let rows = AddressBarController.suggestions(for: "note", tabs: [], favorites: [], history: history)
        XCTAssertEqual(rows.count, AddressSuggestionsView.maxRows)
    }

    func testFavoriteOpenInTabAppearsOnlyOnce() {
        let rows = AddressBarController.suggestions(
            for: "docs",
            tabs: [tab("Docs", "https://docs.test/", index: 0)],
            favorites: [favorite("Docs", "https://docs.test/")],
            history: [page("Docs", "https://docs.test/", id: 9)])
        XCTAssertEqual(rows.map(\.id), ["tab-0"])
    }

    func testFavoriteRowsSkipUnparseableURLs() {
        let favorites = [
            Favorite(id: UUID(), title: "Good", url: "https://good.test/"),
            Favorite(id: UUID(), title: "Bad", url: ""), // URL(string: "") is nil
        ]
        let rows = QuickSwitcherItem.favorites(from: favorites)
        XCTAssertEqual(rows.map(\.title), ["Good"])
        XCTAssertTrue(rows.allSatisfy(\.isFavorite))
    }
}
