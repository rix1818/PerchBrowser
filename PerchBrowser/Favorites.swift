import Foundation

/// A page the user chose to keep. Unlike history, favorites are deliberate, so they are kept until removed.
struct Favorite: Codable, Identifiable, Equatable {
    let id: UUID
    var title: String
    /// Absolute http or https URL.
    var url: String
}

/// The favorites list, stored as JSON in UserDefaults. Kept in memory after the first read.
/// Adding is refused in a private tab (see `BrowserContentViewController`), so nothing is written from there.
final class FavoritesStore {
    static let shared = FavoritesStore(defaults: .standard)

    /// Posted on the main queue whenever the list changes.
    static let didChange = Notification.Name("perch.favoritesDidChange")

    /// The most favorites kept. Keeps the menu and the switcher manageable.
    static let limit = 200

    private static let key = "perch.favorites"

    private let defaults: UserDefaults
    private(set) var all: [Favorite]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([Favorite].self, from: data) {
            all = decoded
        } else {
            all = []
        }
    }

    func contains(_ url: URL) -> Bool {
        all.contains { $0.url == url.absoluteString }
    }

    /// Only web pages can be favorites. Internal pages, file URLs and the like cannot.
    static func canFavorite(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Adds a page. Returns false when it is already a favorite or the list is full. Only http and https pages
    /// qualify. An empty title is replaced by the host.
    @discardableResult
    func add(url: URL, title: String) -> Bool {
        guard Self.canFavorite(url), !contains(url), all.count < Self.limit else { return false }
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        all.append(Favorite(id: UUID(), title: cleaned.isEmpty ? (url.host ?? url.absoluteString) : cleaned,
                            url: url.absoluteString))
        save()
        return true
    }

    func remove(url: URL) {
        let before = all.count
        all.removeAll { $0.url == url.absoluteString }
        if all.count != before { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: Self.key)
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
