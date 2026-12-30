import AppKit
import Carbon.HIToolbox

// MARK: - Constants (everything tunable lives here)

enum Config {
    /// Single configurable search template. `%@` is replaced by the percent-encoded query.
    static let defaultSearchTemplate = "https://www.google.com/search?q=%@"
    static let homeURL = URL(string: "https://www.google.com")!

    /// Soft cap on the number of tabs. Only ONE of them is ever backed by a live WKWebView; the rest are
    /// plain data, so a long tab strip costs almost nothing. The strip scrolls past the popover width.
    static let maxTabs = 16

    /// How many tabs the user may mark "keep running in background". Each one is a whole web process that
    /// never sleeps, so the cap is small to protect the low-RAM goal.
    static let maxKeptAliveLimit = 8
    static let defaultMaxKeptAliveTabs = 3

    /// Hidden-browser idle suspend. 10 minutes is conservative on purpose so a normal quick reopen never reloads.
    /// Presets offered in Settings; 0 means "never".
    static let idleSuspendPresets = [2, 5, 10, 30, 0]
    static let defaultIdleSuspendMinutes = 10

    /// Battery saver: the idle timeout is capped at this while it is on, and hidden media is paused.
    static let batterySaverIdleMinutes = 2

    /// Page zoom steps, applied per ⌘+ / ⌘−.
    static let zoomRange: ClosedRange<Double> = 0.3...3.0
    static let zoomStep = 1.1

    /// Global hotkey: ⌘⌥B (kVK_ANSI_B = 11).
    static let hotKeyCode: UInt32 = UInt32(kVK_ANSI_B)
    static let hotKeyModifiers: UInt32 = UInt32(cmdKey | optionKey)

    static let popoverSize = NSSize(width: 440, height: 580)
    static let floatingMinSize = NSSize(width: 340, height: 280)

    /// Delay before the chromeless nav bar appears when the pointer reaches the top edge.
    static let chromeRevealDelay: TimeInterval = 0.45
    static let chromeHideDelay: TimeInterval = 0.5
    static let topRevealZone: CGFloat = 10

    static let snapThreshold: CGFloat = 16
    static let minOpacity: Double = 0.4

    /// Schemes handed off to the system. Everything else that is not http(s)/about/data/blob/file is dropped.
    static let externalSchemes: Set<String> = ["mailto", "tel", "facetime", "sms"]

    /// Desktop Safari UA so sites (YouTube, Google…) serve the regular desktop experience.
    /// Reads the installed Safari's version so it doesn't go stale over time.
    static let desktopUserAgent: String = {
        let safariVersion = (Bundle(path: "/Applications/Safari.app")?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "18.5"
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion) Safari/605.1.15"
    }()

    /// How long title/URL updates may wait before the tab list is written to UserDefaults. Pages that keep
    /// changing their title (chat unread counts, SPA routes) would otherwise rewrite it on every change.
    static let tabPersistDelay: TimeInterval = 1.0
}

enum AppInfo {
    static let repositoryURL = URL(string: "https://github.com/rix1818/PerchBrowser")!

    /// "1.1 (2)" from Info.plist; "dev" when run without a bundle (e.g. `swift run`).
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (short, build) {
        case let (s?, b?) where b != s: return "\(s) (\(b))"
        case let (s?, _): return s
        default: return "dev"
        }
    }
}

enum SearchEngine: String, CaseIterable {
    case google, duckDuckGo, bing

    var displayName: String {
        switch self {
        case .google: return "Google"
        case .duckDuckGo: return "DuckDuckGo"
        case .bing: return "Bing"
        }
    }

    var template: String {
        switch self {
        case .google: return Config.defaultSearchTemplate
        case .duckDuckGo: return "https://duckduckgo.com/?q=%@"
        case .bing: return "https://www.bing.com/search?q=%@"
        }
    }
}

/// Tab metadata that survives relaunch. Page content / interaction state is never written to disk.
struct SavedTab: Codable {
    var url: String?
    var title: String
    /// Optional so tab lists saved by earlier versions still decode (nil = false).
    var keepAlive: Bool? = nil
    /// The tab's profile id. nil means Default. Private tabs are never saved.
    var profile: String? = nil
}

// MARK: - Settings

/// `UserDefaults`-backed settings with typed accessors and documented defaults.
///
/// Defaults:
///  - alwaysOnTop        = false
///  - hideTitleBar       = false (hides the title and the close/minimize/zoom buttons)
///  - rememberFrame      = true
///  - snapToEdges        = false
///  - opacity            = 1.0 (clamped to 0.4…1.0)
///  - maxKeptAliveTabs   = 3 (clamped to 1…Config.maxKeptAliveLimit)
///  - idleSuspendMinutes = 10 (presets in Config.idleSuspendPresets; 0 = never)
///  - batterySaver       = false
///  - pageZooms          = {} (per host; never written in private mode)
///  - profiles           = [] (named profiles; Default and Private are built in, see ProfileStore)
///  - searchEngine       = Google
///
/// The window mode is deliberately NOT persisted: the app always launches in popover mode.
final class Settings {
    static let shared = Settings()

    private let defaults = UserDefaults.standard

    /// Keys are shared with the SwiftUI Settings window (`@AppStorage`), so they must stay in sync with it.
    enum Key {
        static let idleSuspendMinutes = "perch.idleSuspendMinutes"
        static let batterySaver = "perch.batterySaver"
        static let pageZooms = "perch.pageZooms"
        static let alwaysOnTop = "perch.alwaysOnTop"
        static let hideTitleBar = "perch.hideTitleBar"
        static let rememberFrame = "perch.rememberFrame"
        static let snapToEdges = "perch.snapToEdges"
        static let opacity = "perch.opacity"
        static let maxKeptAliveTabs = "perch.maxKeptAliveTabs"
        static let searchEngine = "perch.searchEngine"
        static let floatingFrame = "perch.floatingFrame"
        static let savedTabs = "perch.savedTabs"
        static let savedSelectedIndex = "perch.savedSelectedIndex"
        static let blockAds = "perch.blockAds"
        static let blockTrackers = "perch.blockTrackers"
        static let hideCookieBanners = "perch.hideCookieBanners"
        static let httpsOnly = "perch.httpsOnly"
        static let autoRejectCookies = "perch.autoRejectCookies"
        static let autoUpdateLists = "perch.autoUpdateLists"
        static let historyRetention = "perch.historyRetention"
        static let blockingOffHosts = "perch.blockingOffHosts"
        static let mediaPauseHosts = "perch.mediaPauseHosts"
        /// Retired: the app-wide Private Mode switch. Read once by `consumeLegacyPrivateMode`, then deleted.
        static let legacyPrivateMode = "perch.privateMode"
        static let readerFont = "perch.readerFont"
        static let readerFontSize = "perch.readerFontSize"
    }

    private init() {
        defaults.register(defaults: [
            Key.alwaysOnTop: false,
            Key.hideTitleBar: false,
            Key.rememberFrame: true,
            Key.snapToEdges: false,
            Key.opacity: 1.0,
            Key.maxKeptAliveTabs: Config.defaultMaxKeptAliveTabs,
            Key.searchEngine: SearchEngine.google.rawValue,
            Key.idleSuspendMinutes: Config.defaultIdleSuspendMinutes,
            Key.batterySaver: false,
            Key.blockAds: true,
            Key.blockTrackers: true,
            Key.hideCookieBanners: true,
            Key.httpsOnly: true,
            Key.autoRejectCookies: true,
            Key.autoUpdateLists: false,
            Key.historyRetention: HistoryRetention.ninetyDays.rawValue,
            Key.readerFont: ReaderMode.Font.serif.rawValue,
            Key.readerFontSize: ReaderMode.defaultSize,
        ])
    }

    /// Reader mode text: serif or sans-serif.
    var readerFont: ReaderMode.Font {
        get { ReaderMode.Font(rawValue: defaults.string(forKey: Key.readerFont) ?? "") ?? .serif }
        set { defaults.set(newValue.rawValue, forKey: Key.readerFont) }
    }

    /// Reader mode text size in points (see `ReaderMode.sizeRange`).
    var readerFontSize: Int {
        get { ReaderMode.clampedSize(defaults.integer(forKey: Key.readerFontSize)) }
        set { defaults.set(ReaderMode.clampedSize(newValue), forKey: Key.readerFontSize) }
    }

    /// Clicks "Reject all" on cookie banners that offer it (see `CookieConsent`).
    var autoRejectCookies: Bool {
        get { defaults.bool(forKey: Key.autoRejectCookies) }
        set { defaults.set(newValue, forKey: Key.autoRejectCookies) }
    }

    /// How long browsing history is kept (see HistoryStore).
    var historyRetention: HistoryRetention {
        get { HistoryRetention(rawValue: defaults.integer(forKey: Key.historyRetention)) ?? .ninetyDays }
        set { defaults.set(newValue.rawValue, forKey: Key.historyRetention) }
    }

    /// Opt-in: download the filter lists from their upstream sites (weekly at launch, and on "Update now").
    var autoUpdateLists: Bool {
        get { defaults.bool(forKey: Key.autoUpdateLists) }
        set { defaults.set(newValue, forKey: Key.autoUpdateLists) }
    }

    /// Hosts where the user turned content blocking off. A host also covers its subdomains.
    var blockingOffHosts: [String] {
        get { defaults.stringArray(forKey: Key.blockingOffHosts) ?? [] }
        set { defaults.set(newValue.sorted(), forKey: Key.blockingOffHosts) }
    }

    /// Session-only per-site exemptions for private tabs, so private hostnames are never written to UserDefaults.
    /// Cleared when the private session ends (see `ProfileStore.endPrivateSession`).
    private var privateBlockingOffHosts: Set<String> = []

    /// Session-only media exemptions for private tabs, like `privateBlockingOffHosts`.
    private var privateMediaPauseHosts: Set<String> = []

    /// Clears the session-only private exemptions (blocking and media).
    func clearPrivateSessionExemptions() {
        privateBlockingOffHosts.removeAll()
        privateMediaPauseHosts.removeAll()
    }

    /// Hosts where playing media is paused when the browser is hidden. Every other site keeps playing (the default).
    /// A host also covers its subdomains.
    var mediaPauseHosts: [String] {
        get { defaults.stringArray(forKey: Key.mediaPauseHosts) ?? [] }
        set { defaults.set(newValue.sorted(), forKey: Key.mediaPauseHosts) }
    }

    /// Returns the stored host entry that pauses media when hidden for `host` (exact match or parent domain), or nil.
    /// `isPrivate` selects the session-only list used by private tabs.
    func mediaPauseMatch(forHost host: String?, isPrivate: Bool) -> String? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        let entries: [String] = isPrivate ? Array(privateMediaPauseHosts) : mediaPauseHosts
        return entries.first { off in host == off || host.hasSuffix("." + off) }
    }

    /// True when media on `host` (or a parent domain) is paused when the browser is hidden. Default: false.
    func pausesMediaWhenHidden(forHost host: String?, isPrivate: Bool) -> Bool {
        mediaPauseMatch(forHost: host, isPrivate: isPrivate) != nil
    }

    /// Sets whether media on `host` is paused when hidden. Turning it back off removes the parent-domain entry too,
    /// the same as `setBlockingOff`. Private tabs write only to memory.
    func setPausesMediaWhenHidden(_ pause: Bool, forHost host: String, isPrivate: Bool) {
        let key = host.lowercased()
        if isPrivate {
            privateMediaPauseHosts = Self.updatedHostList(privateMediaPauseHosts, key: key, on: pause)
        } else {
            mediaPauseHosts = Array(Self.updatedHostList(Set(mediaPauseHosts), key: key, on: pause))
        }
    }

    private static func updatedHostList(_ hosts: Set<String>, key: String, on: Bool) -> Set<String> {
        if on { return hosts.union([key]) }
        return hosts.filter { !(key == $0 || key.hasSuffix("." + $0)) }
    }

    /// Returns the stored host entry that disables blocking for `host` (exact match or parent domain), or nil.
    /// `isPrivate` selects the session-only list used by private tabs.
    func blockingOffMatch(forHost host: String?, isPrivate: Bool) -> String? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        let entries: [String] = isPrivate ? Array(privateBlockingOffHosts) : blockingOffHosts
        return entries.first { off in host == off || host.hasSuffix("." + off) }
    }

    /// True when blocking is off for `host` or for a parent domain of it (`news.example.com` ⟵ `example.com`).
    func isBlockingOff(forHost host: String?, isPrivate: Bool) -> Bool {
        blockingOffMatch(forHost: host, isPrivate: isPrivate) != nil
    }

    func setBlockingOff(_ off: Bool, forHost host: String, isPrivate: Bool) {
        let key = host.lowercased()
        if isPrivate {
            privateBlockingOffHosts = Self.updatedHostList(privateBlockingOffHosts, key: key, on: off)
            return
        }
        blockingOffHosts = Array(Self.updatedHostList(Set(blockingOffHosts), key: key, on: off))
    }

    /// Whether a content-blocking category (ads, trackers, cookie banners) is switched on.
    func isBlocklistEnabled(_ category: Blocklists.Category) -> Bool {
        defaults.bool(forKey: category.settingsKey)
    }

    /// Upgrades http:// page loads to https:// and warns (instead of failing silently) when https is unavailable.
    var httpsOnly: Bool {
        get { defaults.bool(forKey: Key.httpsOnly) }
        set { defaults.set(newValue, forKey: Key.httpsOnly) }
    }

    /// Minutes the browser may stay hidden before its tab is suspended; 0 = never.
    var idleSuspendMinutes: Int {
        get {
            let value = defaults.integer(forKey: Key.idleSuspendMinutes)
            return Config.idleSuspendPresets.contains(value) ? value : Config.defaultIdleSuspendMinutes
        }
        set { defaults.set(newValue, forKey: Key.idleSuspendMinutes) }
    }

    var batterySaver: Bool {
        get { defaults.bool(forKey: Key.batterySaver) }
        set { defaults.set(newValue, forKey: Key.batterySaver) }
    }

    /// The hidden-browser idle timeout in effect right now, or nil when suspension is off.
    /// Battery saver caps it (and "never" becomes the battery-saver timeout).
    var effectiveIdleInterval: TimeInterval? {
        let minutes = idleSuspendMinutes
        if batterySaver {
            let saver = Config.batterySaverIdleMinutes
            return TimeInterval(minutes == 0 ? saver : min(minutes, saver)) * 60
        }
        return minutes == 0 ? nil : TimeInterval(minutes) * 60
    }

    /// Zoom remembered per host (⌘+ / ⌘− / ⌘0). Never written in private mode.
    func pageZoom(forHost host: String) -> Double? {
        (defaults.dictionary(forKey: Key.pageZooms) as? [String: Double])?[host]
    }

    func setPageZoom(_ zoom: Double?, forHost host: String) {
        var all = (defaults.dictionary(forKey: Key.pageZooms) as? [String: Double]) ?? [:]
        if let zoom, abs(zoom - 1) > 0.001 { all[host] = zoom } else { all[host] = nil }
        defaults.set(all, forKey: Key.pageZooms)
    }

    var alwaysOnTop: Bool {
        get { defaults.bool(forKey: Key.alwaysOnTop) }
        set { defaults.set(newValue, forKey: Key.alwaysOnTop) }
    }

    var hideTitleBar: Bool {
        get { defaults.bool(forKey: Key.hideTitleBar) }
        set { defaults.set(newValue, forKey: Key.hideTitleBar) }
    }

    var rememberFrame: Bool {
        get { defaults.bool(forKey: Key.rememberFrame) }
        set { defaults.set(newValue, forKey: Key.rememberFrame) }
    }

    var snapToEdges: Bool {
        get { defaults.bool(forKey: Key.snapToEdges) }
        set { defaults.set(newValue, forKey: Key.snapToEdges) }
    }

    var opacity: Double {
        get { min(1.0, max(Config.minOpacity, defaults.double(forKey: Key.opacity))) }
        set { defaults.set(min(1.0, max(Config.minOpacity, newValue)), forKey: Key.opacity) }
    }

    /// Phase 5 replaced the app-wide Private Mode switch with a private profile. Returns true once if the old switch
    /// was on, so the app can open a private tab for the user, and deletes the retired key either way.
    func consumeLegacyPrivateMode() -> Bool {
        guard defaults.object(forKey: Key.legacyPrivateMode) != nil else { return false }
        let wasOn = defaults.bool(forKey: Key.legacyPrivateMode)
        defaults.removeObject(forKey: Key.legacyPrivateMode)
        return wasOn
    }

    /// Upper bound for tabs marked "keep running in background". Lowering it never stops tabs that are
    /// already marked; it only blocks marking more.
    var maxKeptAliveTabs: Int {
        get { min(Config.maxKeptAliveLimit, max(1, defaults.integer(forKey: Key.maxKeptAliveTabs))) }
        set { defaults.set(min(Config.maxKeptAliveLimit, max(1, newValue)), forKey: Key.maxKeptAliveTabs) }
    }

    var searchEngine: SearchEngine {
        get { SearchEngine(rawValue: defaults.string(forKey: Key.searchEngine) ?? "") ?? .google }
        set { defaults.set(newValue.rawValue, forKey: Key.searchEngine) }
    }

    var searchTemplate: String { searchEngine.template }

    var floatingFrame: NSRect? {
        get {
            guard let s = defaults.string(forKey: Key.floatingFrame) else { return nil }
            let r = NSRectFromString(s)
            return r.width > 0 && r.height > 0 ? r : nil
        }
        set {
            if let r = newValue { defaults.set(NSStringFromRect(r), forKey: Key.floatingFrame) }
            else { defaults.removeObject(forKey: Key.floatingFrame) }
        }
    }

    var savedTabs: [SavedTab] {
        get {
            guard let data = defaults.data(forKey: Key.savedTabs),
                  let tabs = try? JSONDecoder().decode([SavedTab].self, from: data) else { return [] }
            return tabs
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: Key.savedTabs) }
        }
    }

    var savedSelectedIndex: Int {
        get { defaults.integer(forKey: Key.savedSelectedIndex) }
        set { defaults.set(newValue, forKey: Key.savedSelectedIndex) }
    }
}
