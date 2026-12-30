import AppKit
import SwiftUI

/// Owns the History window. Built on first open and released when it closes, like the Settings window.
final class HistoryWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    /// `open` is called with the URL the user picked; the caller opens it in a new tab.
    func show(open: @escaping (URL) -> Void) {
        if window == nil {
            let hosting = NSHostingController(rootView: HistoryView(onOpen: open))
            let w = NSWindow(contentViewController: hosting)
            w.title = "History"
            w.styleMask = [.titled, .closable, .resizable]
            w.setContentSize(NSSize(width: 520, height: 560))
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Deferred: the window is still in its own close call when this runs.
        DispatchQueue.main.async { [weak self] in
            self?.window?.contentViewController = nil
            self?.window = nil
        }
    }
}

struct HistoryView: View {
    let onOpen: (URL) -> Void

    @State private var query = ""
    @State private var entries: [HistoryStore.Entry] = []

    var body: some View {
        List(entries) { entry in
            Button {
                if let url = URL(string: entry.url) { onOpen(url) }
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title.isEmpty ? entry.url : entry.title)
                            .lineLimit(1)
                        Text(entry.url)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 12)
                    Text(entry.visitedAt, format: .dateTime.month().day().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open in a new tab")
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Search history")
        .onChange(of: query) { _, _ in reload() }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: HistoryStore.didChange)) { _ in reload() }
        .overlay {
            if entries.isEmpty {
                Text(query.isEmpty ? "No history yet" : "No matches")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func reload() {
        let requested = query
        HistoryStore.shared.search(requested) { results in
            if query == requested {
                entries = results
            }
        }
    }
}
