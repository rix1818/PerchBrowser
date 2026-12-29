import AppKit
import Carbon.HIToolbox

// MARK: - Constants (everything tunable lives here)

enum Config {
    /// Single configurable search template. `%@` is replaced by the percent-encoded query.
    static let defaultSearchTemplate = "https://www.google.com/search?q=%@"
    static let homeURL = URL(string: "https://www.google.com")!

    /// Soft cap on the number of tabs. Only ONE of them is ever backed by a live WKWebView.
    static let maxTabs = 8

    /// How many tabs the user may mark "keep running in background". Each one is a whole web process that
    /// never sleeps, so the default is small to protect the low-RAM goal. The user can change it in the
    /// `•••` menu, within `1...maxTabs`.
    static let defaultMaxKeptAliveTabs = 3

    /// How long the UI may stay hidden before even the foreground tab is suspended.
    /// Conservative on purpose so a normal quick reopen never reloads.
    static let idleSuspendInterval: TimeInterval = 10 * 60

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
///  - maxKeptAliveTabs   = 3 (clamped to 1…Config.maxTabs)
///  - privateMode        = false (persistent session)
///  - searchEngine       = Google
///
/// The window mode is deliberately NOT persisted: the app always launches in popover mode.
final class Settings {
    static let shared = Settings()

    private let defaults = UserDefaults.standard

    private enum Key {
        static let alwaysOnTop = "perch.alwaysOnTop"
        static let hideTitleBar = "perch.hideTitleBar"
        static let rememberFrame = "perch.rememberFrame"
        static let snapToEdges = "perch.snapToEdges"
        static let opacity = "perch.opacity"
        static let privateMode = "perch.privateMode"
        static let maxKeptAliveTabs = "perch.maxKeptAliveTabs"
        static let searchEngine = "perch.searchEngine"
        static let floatingFrame = "perch.floatingFrame"
        static let savedTabs = "perch.savedTabs"
        static let savedSelectedIndex = "perch.savedSelectedIndex"
    }

    private init() {
        defaults.register(defaults: [
            Key.alwaysOnTop: false,
            Key.hideTitleBar: false,
            Key.rememberFrame: true,
            Key.snapToEdges: false,
            Key.opacity: 1.0,
            Key.privateMode: false,
            Key.maxKeptAliveTabs: Config.defaultMaxKeptAliveTabs,
            Key.searchEngine: SearchEngine.google.rawValue,
        ])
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

    var privateMode: Bool {
        get { defaults.bool(forKey: Key.privateMode) }
        set { defaults.set(newValue, forKey: Key.privateMode) }
    }

    /// Upper bound for tabs marked "keep running in background". Lowering it never stops tabs that are
    /// already marked; it only blocks marking more.
    var maxKeptAliveTabs: Int {
        get { min(Config.maxTabs, max(1, defaults.integer(forKey: Key.maxKeptAliveTabs))) }
        set { defaults.set(min(Config.maxTabs, max(1, newValue)), forKey: Key.maxKeptAliveTabs) }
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
