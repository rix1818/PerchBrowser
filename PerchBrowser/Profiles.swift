import Foundation
import WebKit

/// A browsing profile: its own cookies, storage and cache. Every tab belongs to exactly one profile.
///
/// - **Default**: the standard persistent store. This is what the app already used, so existing data is kept.
/// - **Named** (up to `ProfileStore.maxNamed`): a persistent store identified by the profile's UUID.
/// - **Private**: one non-persistent store shared by all private tabs. It exists only while a private tab is open.
///   When the last private tab closes, its data is erased and its session-only site exceptions are dropped.
struct Profile: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
}

/// Owns the list of named profiles and the data store each profile uses.
final class ProfileStore {
    static let shared = ProfileStore(defaults: .standard)

    /// Posted when the profile list or the open-tab counts change.
    static let didChange = Notification.Name("perch.profilesDidChange")
    /// Posted just before a named profile is deleted, so tabs that use it can close first. `userInfo["id"]` is the UUID.
    static let willRemove = Notification.Name("perch.profileWillRemove")

    static let defaultID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static let privateID = UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!
    static let defaultName = "Default"
    static let privateName = "Private"

    /// Each named profile keeps its own WebKit storage, which costs memory while it has open tabs. The cap keeps that bounded.
    static let maxNamed = 5
    static let maxNameLength = 40

    private static let storeKey = "perch.profiles"

    private let defaults: UserDefaults
    private(set) var named: [Profile]
    private var namedStores: [UUID: WKWebsiteDataStore] = [:]
    private var privateStore: WKWebsiteDataStore?
    /// Open tabs per profile id (Default, Private and named). Kept up to date by `TabManager`.
    private(set) var openTabCounts: [UUID: Int] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let decoded = defaults.data(forKey: Self.storeKey)
            .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        named = Array(decoded.filter { $0.id != Self.defaultID && $0.id != Self.privateID }.prefix(Self.maxNamed))
    }

    /// Every profile that can be chosen for a tab, Default first. Private is listed separately by the UI.
    var all: [Profile] { [Profile(id: Self.defaultID, name: Self.defaultName)] + named }

    func name(for id: UUID) -> String {
        if id == Self.privateID { return Self.privateName }
        return named.first { $0.id == id }?.name ?? Self.defaultName
    }

    /// True for Default, Private, and any named profile. Unknown ids (for example from an older save) are not valid.
    func exists(_ id: UUID) -> Bool {
        id == Self.defaultID || id == Self.privateID || named.contains { $0.id == id }
    }

    /// Adds a named profile. Returns nil for an empty or too-long name, a name already in use (ignoring case,
    /// including "Default" and "Private"), or when the limit is reached.
    @discardableResult
    func add(name raw: String) -> Profile? {
        guard let name = Self.validName(raw), named.count < Self.maxNamed, !isNameTaken(name, except: nil) else {
            return nil
        }
        let profile = Profile(id: UUID(), name: name)
        named.append(profile)
        save()
        return profile
    }

    /// Renames a named profile. Returns false for an invalid or duplicate name, or for an id that is not a named profile.
    @discardableResult
    func rename(_ id: UUID, to raw: String) -> Bool {
        guard let name = Self.validName(raw), let index = named.firstIndex(where: { $0.id == id }),
              !isNameTaken(name, except: id) else { return false }
        named[index].name = name
        save()
        return true
    }

    /// Deletes a named profile and its stored data. Tabs that use it close first (see `willRemove`).
    func remove(_ id: UUID) {
        guard let index = named.firstIndex(where: { $0.id == id }) else { return }
        NotificationCenter.default.post(name: Self.willRemove, object: self, userInfo: ["id": id])
        named.remove(at: index)
        namedStores[id] = nil
        save()
        WKWebsiteDataStore.remove(forIdentifier: id) { _ in }
    }

    /// The data store that tabs in profile `id` use. Named stores and the private store are shared by their tabs.
    func dataStore(for id: UUID) -> WKWebsiteDataStore {
        if id == Self.privateID {
            if let privateStore { return privateStore }
            let store = WKWebsiteDataStore.nonPersistent()
            privateStore = store
            return store
        }
        guard id != Self.defaultID, named.contains(where: { $0.id == id }) else { return .default() }
        if let store = namedStores[id] { return store }
        let store = WKWebsiteDataStore(forIdentifier: id)
        namedStores[id] = store
        return store
    }

    /// Ends the private session: erases its in-memory website data and drops its session-only site exceptions.
    /// Call when the last private tab closes. A later private tab starts from an empty store.
    func endPrivateSession() {
        privateStore?.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        privateStore = nil
        Settings.shared.clearPrivateSessionExemptions()
    }

    /// Records how many tabs use each profile, for the Settings window. Posts `didChange` only when a count changes.
    func noteOpenTabs(_ profileIDs: [UUID]) {
        var counts: [UUID: Int] = [:]
        for id in profileIDs { counts[id, default: 0] += 1 }
        guard counts != openTabCounts else { return }
        openTabCounts = counts
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    // MARK: Private helpers

    private func save() {
        if let data = try? JSONEncoder().encode(named) { defaults.set(data, forKey: Self.storeKey) }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// The trimmed name, or nil when it is empty or longer than `maxNameLength`.
    static func validName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= maxNameLength else { return nil }
        return name
    }

    private func isNameTaken(_ name: String, except id: UUID?) -> Bool {
        let lower = name.lowercased()
        if lower == Self.defaultName.lowercased() || lower == Self.privateName.lowercased() { return true }
        return named.contains { $0.id != id && $0.name.lowercased() == lower }
    }
}

extension WKWebView {
    /// True when this web view keeps its data only in memory, which is the case for a private tab.
    var isPrivateSession: Bool { !configuration.websiteDataStore.isPersistent }
}
