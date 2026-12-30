import AppKit
import SwiftUI

/// One row in the quick switcher: an open tab, a favorite, or a page from history.
struct QuickSwitcherItem: Identifiable, Equatable {
    enum Target: Equatable {
        case tab(Int)
        case page(URL)
    }
    let id: String
    let target: Target
    let title: String
    /// The URL, shown under the title.
    let subtitle: String
    let isOpenTab: Bool
    var isFavorite: Bool = false
}

extension QuickSwitcherItem {
    /// Rows for saved favorites. A favorite whose URL cannot be parsed is skipped.
    static func favorites(from favorites: [Favorite]) -> [QuickSwitcherItem] {
        favorites.compactMap { fav in
            guard let url = URL(string: fav.url) else { return nil }
            return QuickSwitcherItem(id: "favorite-\(fav.id.uuidString)", target: .page(url), title: fav.title,
                                     subtitle: fav.url, isOpenTab: false, isFavorite: true)
        }
    }

    /// Rows for recent history. A title-less visit shows its URL.
    static func pages(from entries: [HistoryStore.Entry]) -> [QuickSwitcherItem] {
        entries.compactMap { entry in
            guard let url = URL(string: entry.url) else { return nil }
            return QuickSwitcherItem(id: "page-\(entry.id)", target: .page(url),
                                     title: entry.title.isEmpty ? entry.url : entry.title,
                                     subtitle: entry.url, isOpenTab: false)
        }
    }
}

enum QuickSwitcherSearch {
    /// Open tabs first, then favorites, then history. An empty query lists them in that order. Otherwise rows are
    /// ranked by fuzzy score over title and URL, with a boost for open tabs and a smaller one for favorites. Each URL
    /// appears once: a page already open in a tab, or saved as a favorite, is left out of the lower sources.
    static func rank(query: String, tabs: [QuickSwitcherItem], favorites: [QuickSwitcherItem] = [],
                     history: [QuickSwitcherItem], limit: Int = 50) -> [QuickSwitcherItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var seen = Set(tabs.map(\.subtitle).filter { !$0.isEmpty })
        let saved = favorites.filter { !$0.subtitle.isEmpty && seen.insert($0.subtitle).inserted }
        let pages = history.filter { !$0.subtitle.isEmpty && seen.insert($0.subtitle).inserted }
        let candidates = tabs + saved + pages

        if trimmed.isEmpty {
            return Array(candidates.prefix(limit))
        }

        var scored: [(item: QuickSwitcherItem, score: Int, order: Int)] = []
        for (order, item) in candidates.enumerated() {
            guard let score = FuzzyMatch.score(trimmed, in: item.title + " " + item.subtitle) else { continue }
            let boost = item.isOpenTab ? 5 : (item.isFavorite ? 3 : 0)
            scored.append((item, score + boost, order))
        }
        scored.sort { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.order < rhs.order
        }
        return scored.prefix(limit).map(\.item)
    }
}

/// The switcher's contents: a search field over open tabs, favorites and recent history. Reads the 500 most recent
/// history entries and the favorites once when it opens, then filters them in memory, so typing never waits on the
/// database.
struct QuickSwitcherView: View {
    let tabs: [QuickSwitcherItem]
    /// False while the selected tab is private: history is not searched or shown then.
    let includeHistory: Bool
    let onPick: (QuickSwitcherItem) -> Void
    let onDismiss: () -> Void

    @State private var query = ""
    @State private var favorites: [QuickSwitcherItem] = []
    @State private var pages: [QuickSwitcherItem] = []
    @State private var selection: String?
    @FocusState private var fieldFocused: Bool

    private var results: [QuickSwitcherItem] {
        QuickSwitcherSearch.rank(query: query, tabs: tabs, favorites: favorites, history: pages)
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Switch to a tab or page", text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .padding(12)
                .focused($fieldFocused)
                .onSubmit(activateSelection)
                .onKeyPress(.downArrow) { move(by: 1) }
                .onKeyPress(.upArrow) { move(by: -1) }
                .onKeyPress(.escape) {
                    onDismiss()
                    return .handled
                }
            Divider()
            ScrollViewReader { proxy in
                List(results, selection: $selection) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(item.title).lineLimit(1)
                            if let badge = badge(for: item) {
                                Text(badge)
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                        Text(item.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .id(item.id)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selection = item.id
                        onPick(item)
                    }
                }
                .listStyle(.plain)
                .onChange(of: selection) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .overlay {
                    if results.isEmpty {
                        Text(query.isEmpty ? "No open tabs or history yet" : "No matches")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(width: 560, height: 380)
        .onAppear {
            fieldFocused = true
            loadFavorites()
            selection = results.first?.id
            loadPages()
        }
        .onChange(of: query) { _, _ in
            selection = results.first?.id
        }
    }

    private func badge(for item: QuickSwitcherItem) -> String? {
        if item.isOpenTab { return "Open tab" }
        if item.isFavorite { return "Favorite" }
        return nil
    }

    private func loadFavorites() {
        favorites = QuickSwitcherItem.favorites(from: FavoritesStore.shared.all)
    }

    private func loadPages() {
        guard includeHistory else { return }
        HistoryStore.shared.search("", limit: 500) { entries in
            pages = QuickSwitcherItem.pages(from: entries)
            selection = selection ?? results.first?.id
        }
    }

    private func move(by delta: Int) -> KeyPress.Result {
        guard !results.isEmpty else { return .handled }
        let current = results.firstIndex { $0.id == selection } ?? 0
        let next = min(max(current + delta, 0), results.count - 1)
        selection = results[next].id
        return .handled
    }

    private func activateSelection() {
        let chosen = results.first { $0.id == selection } ?? results.first
        if let chosen { onPick(chosen) }
    }
}

/// Owns the switcher panel. It is built each time it opens and closes when it loses focus or a choice is made.
final class QuickSwitcherController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?

    func show(tabs: [QuickSwitcherItem], includeHistory: Bool, onPick: @escaping (QuickSwitcherItem) -> Void) {
        close()

        let view = QuickSwitcherView(
            tabs: tabs,
            includeHistory: includeHistory,
            onPick: { [weak self] item in
                self?.close()
                onPick(item)
            },
            onDismiss: { [weak self] in self?.close() }
        )
        let hosting = NSHostingController(rootView: view)
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380),
                        styleMask: [.titled, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.isFloatingPanel = true
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.contentViewController = hosting
        p.delegate = self
        p.setContentSize(NSSize(width: 560, height: 380))
        if let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            p.setFrameTopLeftPoint(NSPoint(x: frame.midX - 280, y: frame.maxY - frame.height / 5))
        }
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        panel = p
    }

    func close() {
        guard let p = panel else { return }
        panel = nil
        p.delegate = nil
        p.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}
