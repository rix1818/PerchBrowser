import Foundation
import WebKit

/// Content blocking: the bundled EasyList filter lists, converted by `ABPConverter` and compiled by WebKit.
///
/// Compiled rule lists are cached by WebKit on disk under versioned identifiers, so after the first launch only the
/// (fast) conversion runs again. Nothing here touches the network.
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

    /// Compiled rule lists per category, in the order they were produced. Empty until compilation finishes.
    private static var compiled: [Category: [WKContentRuleList]] = [:]
    private static var converting: Set<Category> = []

    /// Compiles every category in the background. Safe to call repeatedly; finished categories are skipped.
    /// Categories are converted ONE AT A TIME: each conversion holds a few tens of MB while it runs, and running
    /// them together would add those peaks up at launch.
    static func prepare() {
        let pending = Category.allCases.filter { compiled[$0] == nil && !converting.contains($0) }
        guard !pending.isEmpty else { return }
        converting.formUnion(pending)

        DispatchQueue.global(qos: .utility).async {
            for category in pending {
                let result = loadSource(category).map { ABPConverter.convert($0) }
                DispatchQueue.main.async {
                    converting.remove(category)
                    guard let result else {
                        NSLog("PerchBrowser: missing blocklist \(category.resourceName)")
                        return
                    }
                    compile(result.lists, for: category)
                }
            }
        }
    }

    /// Makes `controller` apply exactly the enabled categories. Replaces whatever it had before.
    static func install(into controller: WKUserContentController) {
        controller.removeAllContentRuleLists()
        for category in Category.allCases where category.isEnabled {
            for list in compiled[category] ?? [] {
                controller.add(list)
            }
        }
    }

    /// Called after the user flips a category switch: live pages pick up the change on their next load.
    static func settingsDidChange() {
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    // MARK: - Private

    private static func loadSource(_ category: Category) -> String? {
        guard let url = Bundle.main.url(forResource: category.resourceName, withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func compile(_ lists: [Data], for category: Category) {
        let store = WKContentRuleListStore.default()
        let group = DispatchGroup()
        var slots = [WKContentRuleList?](repeating: nil, count: lists.count)

        for (index, data) in lists.enumerated() {
            group.enter()
            let identifier = "perch.\(category.rawValue).v\(cacheVersion).\(index)"
            store?.lookUpContentRuleList(forIdentifier: identifier) { existing, _ in
                if let existing {
                    slots[index] = existing
                    group.leave()
                    return
                }
                guard let json = String(data: data, encoding: .utf8) else {
                    group.leave()
                    return
                }
                store?.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                    if let error {
                        NSLog("PerchBrowser: could not compile \(identifier): \(error.localizedDescription)")
                    }
                    slots[index] = list
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            compiled[category] = slots.compactMap { $0 }
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }
}
