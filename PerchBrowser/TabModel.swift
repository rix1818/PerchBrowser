import Foundation

/// Plain tab data. A tab NEVER owns a WKWebView: the single live web view is owned by `TabManager`.
/// A suspended tab is just this small struct (URL + title + serialized `interactionState`).
final class Tab {
    let id = UUID()
    var url: URL?
    var title: String
    /// `WKWebView.interactionState` captured when the tab was suspended (back/forward list, scroll, form state).
    /// Kept in memory only; never persisted.
    var interactionState: Any?
    /// User-marked "keep running in background": the tab keeps its web view (and page state) alive even
    /// when it is not on screen. Persisted as a flag only; the page itself starts again after relaunch.
    var keepAlive = false

    init(url: URL? = nil, title: String = "") {
        self.url = url
        self.title = title
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if let host = url?.host { return host }
        return "New Tab"
    }
}
