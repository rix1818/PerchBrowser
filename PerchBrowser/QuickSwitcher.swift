import AppKit
import SwiftUI

/// One row in the quick switcher: an open tab, or a page from history.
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
}

enum QuickSwitcherSearch {
    /// Open tabs first, then history. An empty query lists them in that order. Otherwise rows are ranked by fuzzy
    /// score over title and URL, with a small boost for open tabs. A history page that is already open in a tab is
    /// left out, so each page appears once.
    static func rank(query: String, tabs: [QuickSwitcherItem], history: [QuickSwitcherItem],
                     limit: Int = 50) -> [QuickSwitcherItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var seen = Set(tabs.map(\.subtitle).filter { !$0.isEmpty })
        let pages = history.filter { !$0.subtitle.isEmpty && seen.insert($0.subtitle).inserted }
        let candidates = tabs + pages

        if trimmed.isEmpty {
            return Array(candidates.prefix(limit))
        }

        var scored: [(item: QuickSwitcherItem, score: Int, order: Int)] = []
        for (order, item) in candidates.enumerated() {
            guard let score = FuzzyMatch.score(trimmed, in: item.title + " " + item.subtitle) else { continue }
            scored.append((item, score + (item.isOpenTab ? 5 : 0), order))
        }
        scored.sort { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.order < rhs.order
        }
        return scored.prefix(limit).map(\.item)
    }
}

/// The switcher's contents: a search field over the open tabs and recent history. Reads the 500 most recent history
/// entries once when it opens, then filters them in memory, so typing never waits on the database.
struct QuickSwitcherView: View {
    let tabs: [QuickSwitcherItem]
    let onPick: (QuickSwitcherItem) -> Void
    let onDismiss: () -> Void

    @State private var query = ""
    @State private var pages: [QuickSwitcherItem] = []
    @State private var selection: String?
    @FocusState private var fieldFocused: Bool

    private var results: [QuickSwitcherItem] {
        QuickSwitcherSearch.rank(query: query, tabs: tabs, history: pages)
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
                            if item.isOpenTab {
                                Text("Open tab")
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
            selection = results.first?.id
            loadPages()
        }
        .onChange(of: query) { _, _ in
            selection = results.first?.id
        }
    }

    private func loadPages() {
        guard !Settings.shared.privateMode else { return }
        HistoryStore.shared.search("", limit: 500) { entries in
            pages = entries.compactMap { entry in
                guard let url = URL(string: entry.url) else { return nil }
                return QuickSwitcherItem(id: "page-\(entry.id)", target: .page(url),
                                         title: entry.title.isEmpty ? entry.url : entry.title,
                                         subtitle: entry.url, isOpenTab: false)
            }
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

    func show(tabs: [QuickSwitcherItem], onPick: @escaping (QuickSwitcherItem) -> Void) {
        close()

        let view = QuickSwitcherView(
            tabs: tabs,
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
