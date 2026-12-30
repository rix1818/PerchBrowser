import Foundation

/// Opt-in updates of the filter lists from their upstream sites.
///
/// Off by default, and then nothing is downloaded. When on, the lists that are switched on are fetched at most once
/// a week (checked at launch) and whenever the user presses "Update now". Each download is checked before it replaces
/// anything, and each category is handled on its own, so one failure does not block the others. Turning updates off
/// goes back to the bundled lists and deletes the downloads.
enum BlocklistUpdater {
    enum Outcome: Equatable {
        case updated
        case unchanged
        case failed(String)
    }

    static let checkInterval: TimeInterval = 7 * 24 * 60 * 60
    static let minimumBytes = 1_000
    static let maximumBytes = 20_000_000

    private static let lastCheckKey = "perch.blocklistLastCheck"

    /// Fetches a URL and returns its body. Replaced in tests. The default session keeps no cookies and no cache.
    static var fetch: (URL, @escaping (Result<Data, Error>) -> Void) -> Void = { url, done in
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 180
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        session.dataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()
            if let error {
                done(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data else {
                done(.failure(URLError(.badServerResponse)))
                return
            }
            done(.success(data))
        }.resume()
    }

    /// A filter list starts with its `[Adblock Plus …]` header and has a sensible size. Anything else (an HTML error
    /// page, an empty body, a redirect page) is refused.
    static func isFilterList(_ data: Data) -> Bool {
        guard data.count >= minimumBytes, data.count <= maximumBytes else { return false }
        let head = String(decoding: data.prefix(64), as: UTF8.self)
        return head.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Adblock Plus")
    }

    /// When the lists were last checked (nil if never).
    static var lastCheck: Date? {
        UserDefaults.standard.object(forKey: lastCheckKey) as? Date
    }

    /// Launch hook: checks for updates when the user opted in and the last check is more than a week old.
    static func checkIfDue(now: Date = Date()) {
        guard Settings.shared.autoUpdateLists else { return }
        if let lastCheck, now.timeIntervalSince(lastCheck) < checkInterval { return }
        updateEnabled { _ in }
    }

    /// Downloads and installs every category that is switched on, one after another. Completion runs on the main
    /// queue with one outcome per category.
    static func updateEnabled(completion: @escaping ([(Blocklists.Category, Outcome)]) -> Void) {
        UserDefaults.standard.set(Date(), forKey: lastCheckKey)
        let categories = Blocklists.Category.allCases.filter(\.isEnabled)
        var outcomes: [(Blocklists.Category, Outcome)] = []

        func next(_ remaining: ArraySlice<Blocklists.Category>) {
            guard let category = remaining.first else {
                completion(outcomes)
                return
            }
            fetch(category.upstreamURL) { result in
                DispatchQueue.main.async {
                    outcomes.append((category, outcome(for: result, category: category)))
                    next(remaining.dropFirst())
                }
            }
        }
        next(categories[...])
    }

    /// Goes back to the bundled lists for every category and deletes the downloads.
    static func disable() {
        for category in Blocklists.Category.allCases {
            Blocklists.revertToBundled(category)
        }
    }

    private static func outcome(for result: Result<Data, Error>, category: Blocklists.Category) -> Outcome {
        switch result {
        case .failure(let error):
            return .failed(error.localizedDescription)
        case .success(let data):
            guard isFilterList(data) else { return .failed("the download is not a filter list") }
            do {
                return try Blocklists.installDownload(data, for: category) ? .updated : .unchanged
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }
}
