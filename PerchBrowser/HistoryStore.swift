import Foundation
import SQLite3

/// How long visits are kept. `off` stops recording and removes what is stored.
enum HistoryRetention: Int, CaseIterable, Identifiable {
    case thirtyDays = 30
    case ninetyDays = 90
    case forever = 0
    case off = -1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .thirtyDays: return "30 days"
        case .ninetyDays: return "90 days"
        case .forever: return "Forever"
        case .off: return "No history"
        }
    }

    /// Visits older than this are removed. Nil when visits are kept forever or not recorded at all.
    var maximumAgeDays: Int? {
        switch self {
        case .thirtyDays, .ninetyDays: return rawValue
        case .forever, .off: return nil
        }
    }
}

/// Local browsing history in SQLite, using the system `libsqlite3` with FTS5 for search.
///
/// Visits are never recorded in a private tab, and never for pages the user has not actually seen (see the callers).
/// Every database call runs on one serial queue, so writes and searches happen in the order they were requested.
/// The database opens on first use: an app that never loads a page never creates it.
final class HistoryStore {
    static let shared = HistoryStore(path: defaultPath)

    /// Posted on the main queue whenever visits are added, pruned, or cleared.
    static let didChange = Notification.Name("perch.historyDidChange")

    struct Entry: Identifiable, Equatable {
        let id: Int64
        let url: String
        let title: String
        let visitedAt: Date
    }

    /// A reload, or the same URL requested again within this window, is not a new visit.
    static let duplicateWindow: TimeInterval = 30
    /// Old visits are removed at most this often while the app runs (and always at launch).
    private static let pruneInterval: TimeInterval = 60 * 60

    private static var defaultPath: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("PerchBrowser/history.sqlite")
    }

    private let path: URL
    private let queue = DispatchQueue(label: "perch.history", qos: .utility)
    /// Touched only on `queue`.
    private var db: OpaquePointer?
    private var lastPrune = Date.distantPast

    init(path: URL) {
        self.path = path
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    // MARK: Writing

    /// Records a visit to `url`, unless the visit happened in a private tab, the user has turned history off, or the
    /// URL is not a web page. Main thread only (it reads Settings).
    func recordVisit(url: URL, title: String, at date: Date = Date(), isPrivate: Bool = false) {
        guard !isPrivate,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let retention = Settings.shared.historyRetention
        guard retention != .off else { return }

        let text = url.absoluteString
        queue.async { [self] in
            open()
            if let last = lastVisit(), last.url == text, date.timeIntervalSince(last.at) < Self.duplicateWindow {
                return
            }
            insert(url: text, title: title, at: date)
            pruneIfDue(retention, now: date)
            notifyDidChange()
        }
    }

    /// Applies the retention setting now: removes visits that are too old, or everything when history is off.
    /// Main thread only (called when the setting changes, and at launch).
    func applyRetention(_ retention: HistoryRetention) {
        queue.async { [self] in
            guard db != nil || FileManager.default.fileExists(atPath: path.path) else { return }
            open()
            if retention == .off {
                deleteAll()
            } else {
                prune(retention, now: Date())
            }
            lastPrune = Date()
            notifyDidChange()
        }
    }

    /// Removes the whole history.
    func clear() {
        queue.async { [self] in
            guard db != nil || FileManager.default.fileExists(atPath: path.path) else { return }
            open()
            deleteAll()
            notifyDidChange()
        }
    }

    private func notifyDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    // MARK: Reading

    /// Newest first. An empty query lists recent visits. Otherwise every word must match the start of a word in the
    /// title or the URL. Completion runs on the main queue.
    func search(_ query: String, limit: Int = 500, completion: @escaping ([Entry]) -> Void) {
        queue.async { [self] in
            open()
            let entries = fetch(query, limit: limit)
            DispatchQueue.main.async { completion(entries) }
        }
    }

    // MARK: - Database (queue only)

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func open() {
        guard db == nil else { return }
        try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            NSLog("PerchBrowser: could not open history database")
            sqlite3_close(db)
            db = nil
            return
        }
        sqlite3_busy_timeout(db, 2_000)
        execute("PRAGMA journal_mode = WAL")
        execute("CREATE TABLE IF NOT EXISTS visits (id INTEGER PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL, "
                + "visited_at REAL NOT NULL)")
        execute("CREATE INDEX IF NOT EXISTS visits_time ON visits (visited_at)")
        execute("CREATE VIRTUAL TABLE IF NOT EXISTS visits_fts USING fts5(title, url, tokenize = 'unicode61 remove_diacritics 2')")
    }

    private func statement(_ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }

    @discardableResult
    private func execute(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }) -> Bool {
        guard let stmt = statement(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func inTransaction(_ body: () -> Bool) {
        guard execute("BEGIN IMMEDIATE") else { return }
        if body() {
            execute("COMMIT")
        } else {
            execute("ROLLBACK")
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        _ = sqlite3_bind_text(stmt, index, value, -1, Self.transient)
    }

    private func insert(url: String, title: String, at date: Date) {
        inTransaction {
            guard execute("INSERT INTO visits (url, title, visited_at) VALUES (?1, ?2, ?3)", bind: { s in
                self.bindText(s, 1, url)
                self.bindText(s, 2, title)
                _ = sqlite3_bind_double(s, 3, date.timeIntervalSince1970)
            }), let db else { return false }
            let id = sqlite3_last_insert_rowid(db)
            // The search index is kept in step with the visits table: same rowid.
            return execute("INSERT INTO visits_fts (rowid, title, url) VALUES (?1, ?2, ?3)", bind: { s in
                _ = sqlite3_bind_int64(s, 1, id)
                self.bindText(s, 2, title)
                self.bindText(s, 3, url)
            })
        }
    }

    private func lastVisit() -> (url: String, at: Date)? {
        guard let s = statement("SELECT url, visited_at FROM visits ORDER BY id DESC LIMIT 1") else { return nil }
        defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { return nil }
        return (columnText(s, 0), Date(timeIntervalSince1970: sqlite3_column_double(s, 1)))
    }

    private func pruneIfDue(_ retention: HistoryRetention, now: Date) {
        guard now.timeIntervalSince(lastPrune) >= Self.pruneInterval else { return }
        lastPrune = now
        prune(retention, now: now)
    }

    private func prune(_ retention: HistoryRetention, now: Date) {
        guard let days = retention.maximumAgeDays else { return }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        inTransaction {
            let ftsOK = execute("DELETE FROM visits_fts WHERE rowid IN (SELECT id FROM visits WHERE visited_at < ?1)") { s in
                _ = sqlite3_bind_double(s, 1, cutoff)
            }
            let visitsOK = execute("DELETE FROM visits WHERE visited_at < ?1") { s in
                _ = sqlite3_bind_double(s, 1, cutoff)
            }
            return ftsOK && visitsOK
        }
    }

    private func deleteAll() {
        inTransaction {
            execute("DELETE FROM visits_fts") && execute("DELETE FROM visits")
        }
    }

    private func fetch(_ query: String, limit: Int) -> [Entry] {
        // Each word becomes a quoted prefix term, so punctuation in the query cannot break the search syntax.
        let terms = query.split(whereSeparator: \.isWhitespace).map { word in
            "\"" + String(word).replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
        }
        let sql = terms.isEmpty
            ? "SELECT id, url, title, visited_at FROM visits ORDER BY visited_at DESC, id DESC LIMIT ?1"
            : "SELECT v.id, v.url, v.title, v.visited_at FROM visits_fts f JOIN visits v ON v.id = f.rowid "
                + "WHERE visits_fts MATCH ?2 ORDER BY v.visited_at DESC, v.id DESC LIMIT ?1"
        guard let s = statement(sql) else { return [] }
        defer { sqlite3_finalize(s) }
        _ = sqlite3_bind_int(s, 1, Int32(clamping: limit))
        if !terms.isEmpty { bindText(s, 2, terms.joined(separator: " ")) }

        var entries: [Entry] = []
        while sqlite3_step(s) == SQLITE_ROW {
            entries.append(Entry(id: sqlite3_column_int64(s, 0),
                                 url: columnText(s, 1),
                                 title: columnText(s, 2),
                                 visitedAt: Date(timeIntervalSince1970: sqlite3_column_double(s, 3))))
        }
        return entries
    }

    private func columnText(_ s: OpaquePointer, _ index: Int32) -> String {
        guard let text = sqlite3_column_text(s, index) else { return "" }
        return String(cString: text)
    }
}
