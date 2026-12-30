import XCTest
@testable import PerchBrowser

final class FavoritesStoreTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "perch.tests.favorites.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func store() -> FavoritesStore { FavoritesStore(defaults: defaults) }

    func testAddContainsAndRemove() throws {
        let store = store()
        let url = try XCTUnwrap(URL(string: "https://example.test/page"))
        XCTAssertFalse(store.contains(url))
        XCTAssertTrue(store.add(url: url, title: "Example"))
        XCTAssertTrue(store.contains(url))
        store.remove(url: url)
        XCTAssertFalse(store.contains(url))
        XCTAssertTrue(store.all.isEmpty)
    }

    func testFavoritesSurviveANewStoreInstance() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/kept"))
        store().add(url: url, title: "Kept")
        let reloaded = store()
        XCTAssertEqual(reloaded.all.map(\.url), [url.absoluteString])
        XCTAssertEqual(reloaded.all.first?.title, "Kept")
    }

    func testDuplicateIsRefused() throws {
        let store = store()
        let url = try XCTUnwrap(URL(string: "https://example.test/"))
        XCTAssertTrue(store.add(url: url, title: "One"))
        XCTAssertFalse(store.add(url: url, title: "Again"))
        XCTAssertEqual(store.all.count, 1)
    }

    func testOnlyWebPagesQualify() throws {
        let store = store()
        for raw in ["file:///tmp/a.html", "about:blank", "mailto:someone@example.test"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertFalse(FavoritesStore.canFavorite(url), raw)
            XCTAssertFalse(store.add(url: url, title: "x"), raw)
        }
        XCTAssertTrue(store.all.isEmpty)
    }

    func testEmptyTitleFallsBackToHost() throws {
        let store = store()
        store.add(url: try XCTUnwrap(URL(string: "https://untitled.test/x")), title: "   ")
        XCTAssertEqual(store.all.first?.title, "untitled.test")
    }

    func testListIsCapped() throws {
        let store = store()
        for n in 0..<FavoritesStore.limit {
            XCTAssertTrue(store.add(url: try XCTUnwrap(URL(string: "https://f\(n).test/")), title: "F\(n)"))
        }
        XCTAssertFalse(store.add(url: try XCTUnwrap(URL(string: "https://overflow.test/")), title: "No"))
        XCTAssertEqual(store.all.count, FavoritesStore.limit)
    }

    func testChangesPostNotification() throws {
        let store = store()
        let expectation = expectation(forNotification: FavoritesStore.didChange, object: store)
        store.add(url: try XCTUnwrap(URL(string: "https://notify.test/")), title: "N")
        wait(for: [expectation], timeout: 1)
    }
}

final class FavoritesSwitcherTests: XCTestCase {

    private func tab(_ title: String, _ url: String, index: Int) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "tab-\(index)", target: .tab(index), title: title, subtitle: url, isOpenTab: true)
    }

    private func favorite(_ title: String, _ url: String, id: String) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "favorite-\(id)", target: .page(URL(string: url)!), title: title, subtitle: url,
                          isOpenTab: false, isFavorite: true)
    }

    private func page(_ title: String, _ url: String, id: Int64) -> QuickSwitcherItem {
        QuickSwitcherItem(id: "page-\(id)", target: .page(URL(string: url)!), title: title, subtitle: url,
                          isOpenTab: false)
    }

    func testEmptyQueryOrdersTabsThenFavoritesThenHistory() {
        let results = QuickSwitcherSearch.rank(
            query: "",
            tabs: [tab("Open", "https://open.test/", index: 0)],
            favorites: [favorite("Saved", "https://saved.test/", id: "a")],
            history: [page("Old", "https://old.test/", id: 1)])
        XCTAssertEqual(results.map(\.id), ["tab-0", "favorite-a", "page-1"])
    }

    func testFavoriteAlsoInHistoryAppearsOnceAsFavorite() {
        let results = QuickSwitcherSearch.rank(
            query: "",
            tabs: [],
            favorites: [favorite("Docs", "https://docs.test/", id: "d")],
            history: [page("Docs", "https://docs.test/", id: 5), page("Other", "https://other.test/", id: 6)])
        XCTAssertEqual(results.map(\.id), ["favorite-d", "page-6"])
    }

    func testFavoriteOpenInTabAppearsOnceAsTab() {
        let results = QuickSwitcherSearch.rank(
            query: "",
            tabs: [tab("Docs", "https://docs.test/", index: 0)],
            favorites: [favorite("Docs", "https://docs.test/", id: "d")],
            history: [])
        XCTAssertEqual(results.map(\.id), ["tab-0"])
    }

    func testFavoriteRanksAheadOfEqualHistoryMatch() {
        let results = QuickSwitcherSearch.rank(
            query: "guide",
            tabs: [],
            favorites: [favorite("Guide", "https://guide.test/", id: "g")],
            history: [page("Guide", "https://guide.test/other", id: 2)])
        XCTAssertEqual(results.first?.id, "favorite-g")
        XCTAssertEqual(results.count, 2)
    }
}
