import WebKit
import XCTest
@testable import PerchBrowser

// Profiles: names and limits on an isolated store, data-store identity, and how tabs use profiles.
// Tests that touch `ProfileStore.shared` or `Settings.shared` restore what they change.

final class ProfileStoreTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var store: ProfileStore!

    override func setUp() {
        super.setUp()
        suite = "perch-profile-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        store = ProfileStore(defaults: defaults)
    }

    override func tearDown() {
        // Named profiles own WebKit storage on disk. Remove it before dropping the suite.
        for profile in store.named { store.remove(profile.id) }
        defaults.removePersistentDomain(forName: suite)
        store = nil
        super.tearDown()
    }

    func testValidNameTrimsAndRejectsEmptyOrLong() {
        XCTAssertEqual(ProfileStore.validName("  Work  "), "Work")
        XCTAssertNil(ProfileStore.validName("   "))
        XCTAssertNil(ProfileStore.validName(""))
        XCTAssertEqual(ProfileStore.validName(String(repeating: "x", count: ProfileStore.maxNameLength)),
                       String(repeating: "x", count: ProfileStore.maxNameLength))
        XCTAssertNil(ProfileStore.validName(String(repeating: "x", count: ProfileStore.maxNameLength + 1)))
    }

    func testAddRejectsDuplicatesIgnoringCaseAndReservedNames() {
        XCTAssertNotNil(store.add(name: "Work"))
        XCTAssertNil(store.add(name: "work"), "names are unique ignoring case")
        XCTAssertNil(store.add(name: "Default"), "Default is reserved")
        XCTAssertNil(store.add(name: "private"), "Private is reserved")
        XCTAssertNil(store.add(name: "   "))
        XCTAssertEqual(store.named.map(\.name), ["Work"])
    }

    func testRenameKeepsNamesUniqueAndReportsFailure() {
        let work = store.add(name: "Work")!
        let play = store.add(name: "Play")!

        XCTAssertTrue(store.rename(work.id, to: "Office"))
        XCTAssertEqual(store.name(for: work.id), "Office")
        XCTAssertTrue(store.rename(work.id, to: "office"), "renaming to its own name, in other case, is allowed")
        XCTAssertFalse(store.rename(play.id, to: "OFFICE"), "clashes with another profile")
        XCTAssertFalse(store.rename(play.id, to: "Default"))
        XCTAssertFalse(store.rename(ProfileStore.defaultID, to: "Anything"), "Default cannot be renamed")
        XCTAssertEqual(store.name(for: play.id), "Play")
    }

    func testLimitIsFiveNamedProfiles() {
        for index in 1...ProfileStore.maxNamed {
            XCTAssertNotNil(store.add(name: "P\(index)"))
        }
        XCTAssertNil(store.add(name: "One too many"))

        store.remove(store.named[0].id)
        XCTAssertNotNil(store.add(name: "Replacement"), "deleting one frees a slot")
    }

    func testNamedProfilesPersistAcrossStores() {
        let work = store.add(name: "Work")!
        let reloaded = ProfileStore(defaults: defaults)
        XCTAssertEqual(reloaded.named, [work])
        XCTAssertTrue(reloaded.exists(work.id))
        XCTAssertFalse(reloaded.exists(UUID()))
    }

    func testDefaultAndPrivateAlwaysExist() {
        XCTAssertTrue(store.exists(ProfileStore.defaultID))
        XCTAssertTrue(store.exists(ProfileStore.privateID))
        XCTAssertEqual(store.name(for: ProfileStore.defaultID), "Default")
        XCTAssertEqual(store.name(for: ProfileStore.privateID), "Private")
        XCTAssertEqual(store.all.map(\.id), [ProfileStore.defaultID])
    }

    func testRemoveDropsTheProfile() {
        let work = store.add(name: "Work")!
        store.remove(work.id)
        XCTAssertFalse(store.exists(work.id))
        XCTAssertTrue(store.named.isEmpty)
        XCTAssertFalse(ProfileStore(defaults: defaults).exists(work.id))
    }

    func testRemoveAnnouncesBeforeRemovingData() {
        let work = store.add(name: "Work")!
        var announced: UUID?
        var existedWhenAnnounced = false
        let token = NotificationCenter.default.addObserver(forName: ProfileStore.willRemove, object: nil,
                                                           queue: nil) { [weak self] note in
            announced = note.userInfo?["id"] as? UUID
            existedWhenAnnounced = self?.store.exists(work.id) ?? false
        }
        addTeardownBlock { NotificationCenter.default.removeObserver(token) }

        store.remove(work.id)
        XCTAssertEqual(announced, work.id)
        XCTAssertTrue(existedWhenAnnounced, "tabs close while the profile still exists")
    }

    func testDataStoreIdentityPerProfile() {
        let work = store.add(name: "Work")!

        XCTAssertTrue(store.dataStore(for: ProfileStore.defaultID) === WKWebsiteDataStore.default())
        XCTAssertTrue(store.dataStore(for: UUID()) === WKWebsiteDataStore.default(), "unknown ids fall back to Default")

        let workStore = store.dataStore(for: work.id)
        XCTAssertTrue(workStore.isPersistent)
        XCTAssertEqual(workStore.identifier, work.id)
        XCTAssertTrue(workStore === store.dataStore(for: work.id), "a named profile shares one store")

        let privateStore = store.dataStore(for: ProfileStore.privateID)
        XCTAssertFalse(privateStore.isPersistent)
        XCTAssertTrue(privateStore === store.dataStore(for: ProfileStore.privateID))
    }

    func testEndPrivateSessionStartsAFreshPrivateStore() {
        let before = store.dataStore(for: ProfileStore.privateID)
        store.endPrivateSession()
        let after = store.dataStore(for: ProfileStore.privateID)
        XCTAssertFalse(after.isPersistent)
        XCTAssertFalse(before === after, "a later private tab must not see the erased session")
    }

    func testOpenTabCountsAreTracked() {
        let work = store.add(name: "Work")!
        store.noteOpenTabs([ProfileStore.defaultID, ProfileStore.defaultID, work.id, ProfileStore.privateID])
        XCTAssertEqual(store.openTabCounts[ProfileStore.defaultID], 2)
        XCTAssertEqual(store.openTabCounts[work.id], 1)
        XCTAssertEqual(store.openTabCounts[ProfileStore.privateID], 1)

        store.noteOpenTabs([])
        XCTAssertTrue(store.openTabCounts.isEmpty)
    }

    func testDidChangeFiresOnlyWhenSomethingChanges() {
        var fired = 0
        let token = NotificationCenter.default.addObserver(forName: ProfileStore.didChange, object: nil,
                                                           queue: nil) { _ in fired += 1 }
        addTeardownBlock { NotificationCenter.default.removeObserver(token) }

        store.noteOpenTabs([ProfileStore.defaultID])
        XCTAssertEqual(fired, 1)
        store.noteOpenTabs([ProfileStore.defaultID])
        XCTAssertEqual(fired, 1, "same counts: no notification")
        _ = store.add(name: "Work")
        XCTAssertEqual(fired, 2)
    }
}

final class ProfileTabTests: XCTestCase {
    private var savedTabs: [SavedTab]!
    private var savedIndex: Int!
    private var addedProfiles: [UUID] = []

    override func setUp() {
        super.setUp()
        savedTabs = Settings.shared.savedTabs
        savedIndex = Settings.shared.savedSelectedIndex
    }

    override func tearDown() {
        for id in addedProfiles { ProfileStore.shared.remove(id) }
        Settings.shared.savedTabs = savedTabs
        Settings.shared.savedSelectedIndex = savedIndex
        UserDefaults.standard.removeObject(forKey: Settings.Key.legacyPrivateMode)
        super.tearDown()
    }

    /// A named profile in the shared store, removed again when the test ends.
    private func makeSharedProfile(_ name: String) -> Profile {
        let profile = ProfileStore.shared.add(name: name + " " + UUID().uuidString.prefix(6))!
        addedProfiles.append(profile.id)
        return profile
    }

    func testPrivateTabsAreNeverSaved() {
        let manager = TabManager()
        XCTAssertTrue(manager.newTab(url: URL(string: "https://private-only.test/"), profileID: ProfileStore.privateID))

        let persisted = Settings.shared.savedTabs
        XCTAssertEqual(persisted.count, manager.tabs.filter { !$0.isPrivate }.count)
        XCTAssertFalse(persisted.contains { $0.url?.contains("private-only.test") == true })
    }

    func testSavedProfileRestoresAndUnknownFallsBackToDefault() {
        let work = makeSharedProfile("Work")
        Settings.shared.savedTabs = [
            SavedTab(url: "https://a.test/", title: "A", profile: work.id.uuidString),
            SavedTab(url: "https://b.test/", title: "B", profile: "not-a-uuid"),
            SavedTab(url: "https://c.test/", title: "C", profile: ProfileStore.privateID.uuidString),
            SavedTab(url: "https://d.test/", title: "D", profile: nil),
        ]
        Settings.shared.savedSelectedIndex = 0

        let manager = TabManager()
        XCTAssertEqual(manager.tabs.map(\.profileID),
                       [work.id, ProfileStore.defaultID, ProfileStore.defaultID, ProfileStore.defaultID])
        XCTAssertFalse(manager.tabs.contains { $0.isPrivate }, "a private id in a saved list is not restored")
    }

    func testNewTabInheritsTheCurrentProfile() {
        let work = makeSharedProfile("Work")
        let manager = TabManager()
        XCTAssertTrue(manager.newTab(profileID: work.id))
        XCTAssertTrue(manager.newTab())
        XCTAssertEqual(manager.selectedTab.profileID, work.id)
    }

    func testSetProfileMovesTheTab() {
        let work = makeSharedProfile("Work")
        let manager = TabManager()
        manager.setProfile(work.id, at: manager.selectedIndex)
        XCTAssertEqual(manager.selectedTab.profileID, work.id)
        XCTAssertNil(manager.selectedTab.interactionState, "history is reset when the profile changes")

        manager.setProfile(UUID(), at: manager.selectedIndex)
        XCTAssertEqual(manager.selectedTab.profileID, work.id, "unknown profiles are refused")
    }

    func testDeletingAProfileClosesItsTabs() {
        let work = makeSharedProfile("Work")
        let manager = TabManager()
        XCTAssertTrue(manager.newTab(profileID: work.id))
        XCTAssertTrue(manager.newTab(profileID: ProfileStore.defaultID))
        XCTAssertEqual(manager.tabs.filter { $0.profileID == work.id }.count, 1)

        addedProfiles.removeAll { $0 == work.id } // removed below, so the teardown does not do it twice
        ProfileStore.shared.remove(work.id)

        XCTAssertFalse(manager.tabs.contains { $0.profileID == work.id })
        XCTAssertFalse(manager.tabs.isEmpty)
    }

    func testLegacyPrivateModeOpensOnePrivateTabOnce() {
        Settings.shared.savedTabs = []
        UserDefaults.standard.set(true, forKey: Settings.Key.legacyPrivateMode)

        let manager = TabManager()
        XCTAssertEqual(manager.tabs.last?.isPrivate, true)
        XCTAssertEqual(manager.selectedTab.profileID, ProfileStore.privateID)
        XCTAssertNil(UserDefaults.standard.object(forKey: Settings.Key.legacyPrivateMode), "the retired key is deleted")

        XCTAssertFalse(Settings.shared.consumeLegacyPrivateMode(), "the migration runs once")
    }

    func testLegacyFlagOffDoesNotOpenAPrivateTab() {
        Settings.shared.savedTabs = []
        UserDefaults.standard.set(false, forKey: Settings.Key.legacyPrivateMode)

        let manager = TabManager()
        XCTAssertFalse(manager.tabs.contains { $0.isPrivate })
        XCTAssertNil(UserDefaults.standard.object(forKey: Settings.Key.legacyPrivateMode))
    }

    func testPrivateWebViewIsNonPersistent() {
        let privateWeb = WebViewFactory.makeWebView(profileID: ProfileStore.privateID)
        XCTAssertTrue(privateWeb.isPrivateSession)

        let defaultWeb = WebViewFactory.makeWebView(profileID: ProfileStore.defaultID)
        XCTAssertFalse(defaultWeb.isPrivateSession)
    }

    func testInitReportsOpenTabCountsAtLaunch() {
        let work = makeSharedProfile("Work")
        Settings.shared.savedTabs = [
            SavedTab(url: "https://a.test/", title: "A", profile: work.id.uuidString),
            SavedTab(url: "https://b.test/", title: "B", profile: nil),
        ]
        Settings.shared.savedSelectedIndex = 0

        _ = TabManager()
        XCTAssertEqual(ProfileStore.shared.openTabCounts[work.id], 1)
        XCTAssertEqual(ProfileStore.shared.openTabCounts[ProfileStore.defaultID], 1)
    }

    func testLegacyMigrationRespectsMaxTabs() {
        Settings.shared.savedTabs = (0..<Config.maxTabs).map {
            SavedTab(url: "https://t\($0).test/", title: "T\($0)")
        }
        Settings.shared.savedSelectedIndex = 0
        UserDefaults.standard.set(true, forKey: Settings.Key.legacyPrivateMode)

        let manager = TabManager()
        XCTAssertEqual(manager.tabs.count, Config.maxTabs)
        XCTAssertNil(UserDefaults.standard.object(forKey: Settings.Key.legacyPrivateMode))
    }

    func testDeletingProfileBeforeFirstOpenDoesNotMaterializeWebView() {
        let work = makeSharedProfile("Work")
        Settings.shared.savedTabs = [
            SavedTab(url: "https://a.test/", title: "A", profile: work.id.uuidString),
        ]
        Settings.shared.savedSelectedIndex = 0

        let manager = TabManager()
        XCTAssertEqual(manager.liveWebViewCount, 0)

        addedProfiles.removeAll { $0 == work.id }
        ProfileStore.shared.remove(work.id)

        XCTAssertEqual(manager.liveWebViewCount, 0, "deleting a profile while hidden must not spawn a WKWebView")
        XCTAssertFalse(manager.tabs.contains { $0.profileID == work.id })
    }
}
