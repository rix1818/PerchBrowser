import CryptoKit
import Foundation
import WebKit

/// Content blocking: the EasyList filter lists, converted by `ABPConverter` and compiled by WebKit.
///
/// The bundled copies are used unless the user opted in to updates (see `BlocklistUpdater`). Either way, WebKit
/// caches compiled rule lists on disk under identifiers that name the text they came from. After the first launch,
/// a launch only looks those identifiers up: the list text is not read and not converted again.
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

        /// Name shown in Settings.
        var displayName: String {
            switch self {
            case .ads: return "EasyList"
            case .trackers: return "EasyPrivacy"
            case .cookieBanners: return "EasyList Cookie"
            }
        }

        /// Where the same list is published upstream (used only when the user opted in to updates).
        var upstreamURL: URL {
            switch self {
            case .ads: return URL(string: "https://easylist.to/easylist/easylist.txt")!
            case .trackers: return URL(string: "https://easylist.to/easylist/easyprivacy.txt")!
            case .cookieBanners: return URL(string: "https://secure.fanboy.co.nz/fanboy-cookiemonster.txt")!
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

    /// Where downloaded lists are kept (Application Support, not the app bundle). Tests point it at a temp folder.
    static var downloadsDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PerchBrowser/Blocklists", isDirectory: true)
    }()

    /// Compiled rule lists per category. A category is absent until its rules are ready.
    static var compiled: [Category: [WKContentRuleList]] = [:]
    /// Source tag that produced `compiled[category]`, so hot-swapping a new download keeps the old rules active
    /// until the replacement finishes compiling.
    private static var compiledTag: [Category: String] = [:]
    /// Categories being prepared right now (main queue only).
    private static var preparing: Set<Category> = []

    /// The text a category is built from, and the tag that names its compiled rule lists in WebKit's store.
    /// The tag changes whenever the text changes, so a new download compiles fresh and the old copy can be removed.
    struct Source {
        let url: URL
        let tag: String
    }

    /// The downloaded copy when the user has one, otherwise the bundled copy. Nil when neither exists.
    static func activeSource(_ category: Category) -> Source? {
        if let tag = UserDefaults.standard.string(forKey: downloadTagKey(category)),
           FileManager.default.fileExists(atPath: downloadedFileURL(category).path) {
            return Source(url: downloadedFileURL(category), tag: tag)
        }
        guard let bundled = Bundle.main.url(forResource: category.resourceName, withExtension: "txt") else {
            return nil
        }
        return Source(url: bundled, tag: "\(category.rawValue).v\(cacheVersion)")
    }

    /// Makes the enabled categories ready: first from WebKit's cache, otherwise by converting the current text.
    /// Categories are handled ONE AT A TIME, because a conversion holds a few tens of MB while it runs.
    /// Disabled categories are skipped; they are prepared when switched on. Safe to call repeatedly. Main queue only.
    static func prepare() {
        let pending = Category.allCases.filter { category in
            guard category.isEnabled, !preparing.contains(category) else { return false }
            return compiled[category] == nil || compiledTag[category] != activeSource(category)?.tag
        }
        guard !pending.isEmpty else { return }
        preparing.formUnion(pending)
        prepareNext(pending[...])
    }

    /// Makes `controller` apply the rules for a page on `host`, replacing whatever it had before.
    static func install(into controller: WKUserContentController, host: String?, isPrivate: Bool) {
        controller.removeAllContentRuleLists()
        for list in ruleLists(forHost: host, isPrivate: isPrivate) {
            controller.add(list)
        }
    }

    /// The compiled lists that apply to a page on `host`: the enabled categories, or none when the user turned
    /// blocking off for that site.
    static func ruleLists(forHost host: String?, isPrivate: Bool) -> [WKContentRuleList] {
        guard !Settings.shared.isBlockingOff(forHost: host, isPrivate: isPrivate) else { return [] }
        return Category.allCases.filter(\.isEnabled).flatMap { compiled[$0] ?? [] }
    }

    /// Called after a category switch changes. Turning a category on prepares it; live pages follow via `didChange`.
    static func settingsDidChange() {
        prepare()
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    // MARK: - Downloaded lists (used by BlocklistUpdater)

    /// Stores downloaded text for `category` and recompiles it. Returns false when the text is the same as the copy
    /// already in use. Main queue only.
    @discardableResult
    static func installDownload(_ data: Data, for category: Category) throws -> Bool {
        let digest = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
        let tag = "\(category.rawValue).d\(digest)"
        if UserDefaults.standard.string(forKey: downloadTagKey(category)) == tag,
           FileManager.default.fileExists(atPath: downloadedFileURL(category).path) {
            return false
        }

        let previous = activeSource(category)?.tag
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try data.write(to: downloadedFileURL(category), options: .atomic)
        UserDefaults.standard.set(tag, forKey: downloadTagKey(category))
        if let previous, previous != tag { retire(previous) }
        refresh(category)
        return true
    }

    /// Drops the downloaded copy of `category` and goes back to the bundled list. Main queue only.
    static func revertToBundled(_ category: Category) {
        guard let tag = UserDefaults.standard.string(forKey: downloadTagKey(category)) else { return }
        UserDefaults.standard.removeObject(forKey: downloadTagKey(category))
        try? FileManager.default.removeItem(at: downloadedFileURL(category))
        retire(tag)
        refresh(category)
    }

    // MARK: - Private

    private static func downloadedFileURL(_ category: Category) -> URL {
        downloadsDirectory.appendingPathComponent("\(category.resourceName).txt")
    }

    private static func downloadTagKey(_ category: Category) -> String {
        "perch.blocklistDownloadTag.\(category.rawValue)"
    }

    /// Recompiles one category from its current source while keeping the previous rules active until ready.
    private static func refresh(_ category: Category) {
        prepare()
    }

    private static func prepareNext(_ remaining: ArraySlice<Category>) {
        guard let category = remaining.first else { return }
        let rest = remaining.dropFirst()
        let finish = {
            preparing.remove(category)
            prepareNext(rest)
        }

        guard let source = activeSource(category) else {
            NSLog("PerchBrowser: missing blocklist \(category.resourceName)")
            finish()
            return
        }

        // A download can replace the text while this category is converting. Then the result is stale: drop it
        // and prepare the new text instead.
        let complete: ([WKContentRuleList]?) -> Void = { lists in
            if activeSource(category)?.tag == source.tag {
                store(lists, tag: source.tag, for: category)
                finish()
            } else {
                finish()
                prepare()
            }
        }

        lookUpCached(source.tag) { cached in
            if let cached {
                complete(cached)
                return
            }
            DispatchQueue.global(qos: .utility).async {
                let result = (try? String(contentsOf: source.url, encoding: .utf8)).map { ABPConverter.convert($0) }
                DispatchQueue.main.async {
                    guard let result else {
                        NSLog("PerchBrowser: could not read blocklist \(category.resourceName)")
                        finish()
                        return
                    }
                    compile(result.lists, tag: source.tag, completion: complete)
                }
            }
        }
    }

    private static func store(_ lists: [WKContentRuleList]?, tag: String, for category: Category) {
        guard let lists, !lists.isEmpty else { return }
        compiled[category] = lists
        compiledTag[category] = tag
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// `UserDefaults` key holding how many rule lists a source was compiled into.
    private static func chunkCountKey(_ tag: String) -> String {
        "perch.blocklistChunks.\(tag)"
    }

    private static func identifier(_ tag: String, _ index: Int) -> String {
        "perch.\(tag).\(index)"
    }

    /// Looks up the lists WebKit already compiled for this source. Completion is called on the main queue with
    /// all of them, or nil when any is missing (then the source must be converted again).
    private static func lookUpCached(_ tag: String, completion: @escaping ([WKContentRuleList]?) -> Void) {
        guard let count = UserDefaults.standard.object(forKey: chunkCountKey(tag)) as? Int, count > 0,
              let store = WKContentRuleListStore.default() else {
            completion(nil)
            return
        }
        let group = DispatchGroup()
        var found = [WKContentRuleList?](repeating: nil, count: count)
        for index in 0..<count {
            group.enter()
            store.lookUpContentRuleList(forIdentifier: identifier(tag, index)) { list, _ in
                found[index] = list
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion(found.allSatisfy { $0 != nil } ? found.compactMap { $0 } : nil)
        }
    }

    /// Removes a source's compiled lists from WebKit's store. Lists already in memory keep working until replaced.
    private static func retire(_ tag: String) {
        let key = chunkCountKey(tag)
        let count = UserDefaults.standard.integer(forKey: key)
        if let store = WKContentRuleListStore.default() {
            for index in 0..<count {
                store.removeContentRuleList(forIdentifier: identifier(tag, index)) { _ in }
            }
        }
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// Compiles converted rule lists, reusing any that WebKit already has. Completion runs on the main queue with
    /// the compiled lists, or nil when at least one failed (the count is then not remembered, so the next launch
    /// converts again).
    private static func compile(_ lists: [Data], tag: String, completion: @escaping ([WKContentRuleList]?) -> Void) {
        let store = WKContentRuleListStore.default()
        let group = DispatchGroup()
        var slots = [WKContentRuleList?](repeating: nil, count: lists.count)

        for (index, data) in lists.enumerated() {
            group.enter()
            let id = identifier(tag, index)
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
                UserDefaults.standard.set(lists.count, forKey: chunkCountKey(tag))
                completion(all)
            } else {
                completion(nil)
            }
        }
    }
}
