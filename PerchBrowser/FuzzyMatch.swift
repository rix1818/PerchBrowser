import Foundation

/// Subsequence matching for the quick switcher: every letter of the query must appear in the text, in order,
/// ignoring case and spaces. Runs of consecutive letters and matches at the start of a word score higher; gaps and
/// long candidates score lower. Pure, so it can be tested without any UI.
enum FuzzyMatch {
    /// Score for `query` against `text`, or nil when the query's letters do not all appear in order.
    /// An empty query matches everything with score 0.
    static func score(_ query: String, in text: String) -> Int? {
        let needle = Array(query.lowercased().filter { !$0.isWhitespace })
        guard !needle.isEmpty else { return 0 }
        let haystack = Array(text.lowercased())

        var score = 0
        var position = 0
        var previousMatch = -2
        for letter in needle {
            guard position < haystack.count,
                  let found = haystack[position...].firstIndex(of: letter) else { return nil }
            score += 10
            if found == previousMatch + 1 {
                score += 15                              // continues a run
            } else {
                score -= min(found - position, 5)        // skipped characters
            }
            if found == 0 || !(haystack[found - 1].isLetter || haystack[found - 1].isNumber) {
                score += 8                               // starts a word
            }
            previousMatch = found
            position = found + 1
        }
        return score - haystack.count / 20               // a little preference for shorter candidates
    }
}
