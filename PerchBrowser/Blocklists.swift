import Foundation
import WebKit

/// Content blocking: the bundled EasyList filter lists, converted by `ABPConverter` and compiled by WebKit.
///
/// WebKit caches compiled rule lists on disk under versioned identifiers. After the first launch, a launch only
/// looks those identifiers up: the list text is not read and not converted again. Nothing here touches the network.
enum Blocklists {
    enum Category: String, CaseIterable {
        case ads, trackers, cookieBanners

        /// Bundled file name (without extension) in `Blocklists/`, copied into the app's Resources by build-app.sh.
        var resourceName: String {
            switch self {
            case .ads: return "easylist"
            case .trackers: return "easyprivacy"
            case .cookieBanners: return "easylist-cookie"
            }
        }

        /// UserDefaults key shared with the Settings window.
        var settingsKey: String {
            switch self {
            case .ads: return Settings.Key.blockAds
            case .trackers: return Settings.Key.blockTrackers
            case .cookieBanners: return Settings.Key.hideCookieBanners
            }
        }

        var isEnabled: Bool { Settings.shared.isBlocklistEnabled(self) }
    }

    /// Bump when the converter or the bundled lists change, so WebKit compiles fresh rule lists.
    static let cacheVersion = 1

    /// Posted on the main queue whenever compiled rules or the enabled categories change.
    static let didChange = Notification.Name("perch.blocklistsDidChange")

    /// Compiled rule lists per category. A category is absent until its rules are ready.
    static var compiled: [Category: [WKContentRuleList]] = [:]
    /// Categories being prepared right now (main queue only).
    private static var preparing: Set<Category> = []

    /// Makes the enabled categories ready: first from WebKit's cache, otherwise by converting the bundled text.
    /// Categories are handled ONE AT A TIME, because a conversion holds a few tens of MB while it runs.
    /// Disabled categories are skipped; they are prepared when switched on. Safe to call repeatedly. Main queue only.
    static func prepare() {
        let pending = Category.allCases.filter { $0.isEnabled && compiled[$0] == nil && !preparing.contains($0) }
        guard !pending.isEmpty else { return }
        preparing.formUnion(pending)
        prepareNext(pending[...])
    }

    /// Makes `controller` apply the rules for a page on `host`, replacing whatever it had before.
    static func install(into controller: WKUserContentController, host: String?) {
        controller.removeAllContentRuleLists()
        for list in ruleLists(forHost: host) {
            controller.add(list)
        }
    }

    /// The compiled lists that apply to a page on `host`: the enabled categories, or none when the user turned
    /// blocking off for that site.
    static func ruleLists(forHost host: String?) -> [WKContentRuleList] {
        guard !Settings.shared.isBlockingOff(forHost: host) else { return [] }
        return Category.allCases.filter(\.isEnabled).flatMap { compiled[$0] ?? [] }
    }

    /// Called after a category switch changes. Turning a category on prepares it; live pages follow via `didChange`.
    static func settingsDidChange() {
        prepare()
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    // MARK: - Private

    private static func prepareNext(_ remaining: ArraySlice<Category>) {
        guard let category = remaining.first else { return }
        let rest = remaining.dropFirst()
        let finish = {
            preparing.remove(category)
            prepareNext(rest)
        }

        lookUpCached(category) { cached in
            if let cached {
                store(cached, for: category)
                finish()
                return
            }
            DispatchQueue.global(qos: .utility).async {
                let result = loadSource(category).map { ABPConverter.convert($0) }
                DispatchQueue.main.async {
                    guard let result else {
                        NSLog("PerchBrowser: missing blocklist \(category.resourceName)")
                        finish()
                        return
                    }
                    compile(result.lists, for: category) { lists in
                        store(lists, for: category)
                        finish()
                    }
                }
            }
        }
    }

    private static func store(_ lists: [WKContentRuleList]?, for category: Category) {
        guard let lists, !lists.isEmpty else { return }
        compiled[category] = lists
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    private static func loadSource(_ category: Category) -> String? {
        guard let url = Bundle.main.url(forResource: category.resourceName, withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// `UserDefaults` key holding how many rule lists the category was compiled into (for this cache version).
    private static func chunkCountKey(_ category: Category) -> String {
        "perch.blocklistChunks.\(category.rawValue).v\(cacheVersion)"
    }

    private static func identifier(_ category: Category, _ index: Int) -> String {
        "perch.\(category.rawValue).v\(cacheVersion).\(index)"
    }

    /// Looks up the lists WebKit already compiled for this category. Completion is called on the main queue with
    /// all of them, or nil when any is missing (then the category must be converted again).
    private static func lookUpCached(_ category: Category, completion: @escaping ([WKContentRuleList]?) -> Void) {
        guard let count = UserDefaults.standard.object(forKey: chunkCountKey(category)) as? Int, count > 0,
              let store = WKContentRuleListStore.default() else {
            completion(nil)
            return
        }
        let group = DispatchGroup()
        var found = [WKContentRuleList?](repeating: nil, count: count)
        for index in 0..<count {
            group.enter()
            store.lookUpContentRuleList(forIdentifier: identifier(category, index)) { list, _ in
                found[index] = list
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion(found.allSatisfy { $0 != nil } ? found.compactMap { $0 } : nil)
        }
    }

    /// Compiles converted rule lists, reusing any that WebKit already has. Completion runs on the main queue with
    /// the compiled lists, or nil when at least one failed (the count is then not remembered, so the next launch
    /// converts again).
    private static func compile(_ lists: [Data], for category: Category,
                                completion: @escaping ([WKContentRuleList]?) -> Void) {
        let store = WKContentRuleListStore.default()
        let group = DispatchGroup()
        var slots = [WKContentRuleList?](repeating: nil, count: lists.count)

        for (index, data) in lists.enumerated() {
            group.enter()
            let id = identifier(category, index)
            store?.lookUpContentRuleList(forIdentifier: id) { existing, _ in
                if let existing {
                    slots[index] = existing
                    group.leave()
                    return
                }
                guard let json = String(data: data, encoding: .utf8) else {
                    group.leave()
                    return
                }
                store?.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) { list, error in
                    if let error {
                        NSLog("PerchBrowser: could not compile \(id): \(error.localizedDescription)")
                    }
                    slots[index] = list
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            let all = slots.compactMap { $0 }
            if all.count == lists.count {
                UserDefaults.standard.set(lists.count, forKey: chunkCountKey(category))
                completion(all)
            } else {
                completion(nil)
            }
        }
    }
}
