import Foundation

/// Converts Adblock Plus-syntax filter lists (EasyList, EasyPrivacy, the EasyList Cookie List) into WebKit
/// content-blocker JSON.
///
/// Rule of thumb: when a filter cannot be expressed exactly, it is SKIPPED, never approximated. A skipped rule
/// means a little less blocking; an approximated rule could block something the list did not ask for.
///
/// Rules are written as JSON text as they are produced, not built as dictionaries. EasyList alone is ~80,000
/// rules; dictionaries for all of them peaked above 120 MB, which would stay in the app's memory for good.
enum ABPConverter {
    /// Ceiling for one WebKit rule list. Larger sources are split into several lists.
    static let defaultMaxRulesPerList = 50_000

    struct Stats: Equatable {
        var blocking = 0
        var exceptions = 0
        var elementHiding = 0
        var skipped = 0
    }

    struct Result {
        /// One WebKit rule list (UTF-8 JSON array) per entry. Compile each with `WKContentRuleListStore`.
        let lists: [Data]
        let stats: Stats
    }

    /// Resource types WebKit understands, keyed by the ABP option name.
    private static let resourceTypes: [String: [String]] = [
        "script": ["script"],
        "image": ["image"],
        "stylesheet": ["style-sheet"],
        "font": ["font"],
        "media": ["media"],
        "xmlhttprequest": ["raw"],
        "websocket": ["raw"],
        "ping": ["raw"],
        "object": ["raw"],
        "object-subrequest": ["raw"],
        "other": ["raw"],
        "subdocument": ["document"],
    ]

    private static let allWebKitTypes = ["document", "image", "style-sheet", "script", "font", "raw", "media"]

    static func convert(_ text: String, maxRulesPerList: Int = defaultMaxRulesPerList) -> Result {
        var blocking: [String] = []
        var exceptions: [String] = []
        var hiding: [String] = []
        var stats = Stats()

        text.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { return }

            // Element hiding: `domains##selector`. Exceptions (#@#), extended (#?#) and scriptlets (#$#, #%#) are skipped.
            if line.contains("#@#") || line.contains("#?#") || line.contains("#$#") || line.contains("#%#") {
                stats.skipped += 1
                return
            }
            if let range = line.range(of: "##") {
                if let rule = elementHideRule(domains: String(line[..<range.lowerBound]),
                                              selector: String(line[range.upperBound...])) {
                    hiding.append(rule)
                    stats.elementHiding += 1
                } else {
                    stats.skipped += 1
                }
                return
            }

            // Network filters.
            guard let parsed = networkRule(line) else {
                stats.skipped += 1
                return
            }
            if parsed.isException {
                exceptions.append(parsed.rule)
                stats.exceptions += 1
            } else {
                blocking.append(parsed.rule)
                stats.blocking += 1
            }
        }

        // Each block list carries the exceptions after its own blocks, so `ignore-previous-rules` can only
        // cancel blocks in the same list. Hiding rules go in separate lists: exceptions must not cancel them.
        let blockCapacity = max(1, maxRulesPerList - exceptions.count)
        var lists: [Data] = []
        for chunk in stride(from: 0, to: blocking.count, by: blockCapacity) {
            let end = min(chunk + blockCapacity, blocking.count)
            lists.append(encode(blocking[chunk..<end] + exceptions))
        }
        for chunk in stride(from: 0, to: hiding.count, by: maxRulesPerList) {
            let end = min(chunk + maxRulesPerList, hiding.count)
            lists.append(encode(hiding[chunk..<end]))
        }
        return Result(lists: lists, stats: stats)
    }

    // MARK: - Network filters

    private static func networkRule(_ raw: String) -> (rule: String, isException: Bool)? {
        let isException = raw.hasPrefix("@@")
        var body = isException ? String(raw.dropFirst(2)) : raw

        var optionText: String?
        if let dollar = body.lastIndex(of: "$") {
            let tail = String(body[body.index(after: dollar)...])
            if !tail.isEmpty, tail.allSatisfy({ $0.isLetter || $0.isNumber || "_~,=|.-".contains($0) }) {
                optionText = tail
                body = String(body[..<dollar])
            }
        }

        guard let filter = urlFilter(from: body) else { return nil }
        var trigger = Trigger(urlFilter: filter)

        if let optionText {
            guard let options = parseOptions(optionText) else { return nil }
            if let thirdParty = options.thirdParty {
                trigger.loadType = thirdParty ? "third-party" : "first-party"
            }
            trigger.caseSensitive = options.matchCase
            // WebKit allows only one of if-domain / unless-domain per trigger. Mixed lists are skipped.
            if !options.ifDomains.isEmpty && !options.unlessDomains.isEmpty { return nil }
            trigger.ifDomains = options.ifDomains
            trigger.unlessDomains = options.unlessDomains

            if !options.types.isEmpty {
                trigger.resourceTypes = Array(options.types).sorted()
            } else if !options.negatedTypes.isEmpty {
                trigger.resourceTypes = allWebKitTypes.filter { !options.negatedTypes.contains($0) }
            }
        }

        let type = isException ? "ignore-previous-rules" : "block"
        return ("{\"trigger\":\(trigger.json),\"action\":{\"type\":\"\(type)\"}}", isException)
    }

    private struct Options {
        var types: Set<String> = []
        var negatedTypes: Set<String> = []
        var thirdParty: Bool?
        var matchCase = false
        var ifDomains: [String] = []
        var unlessDomains: [String] = []
    }

    /// Returns nil when an option changes what the rule means and cannot be reproduced (e.g. `$popup`,
    /// `$redirect`, `$csp`, `$document`, `$generichide`). Such rules are skipped.
    private static func parseOptions(_ text: String) -> Options? {
        var options = Options()
        for part in text.split(separator: ",").map(String.init) {
            switch part {
            case "third-party", "3p": options.thirdParty = true
            case "~third-party", "~3p", "first-party", "1p": options.thirdParty = false
            case "match-case": options.matchCase = true
            case "important": break // priority is not modelled; the rule still blocks
            default:
                if part.hasPrefix("domain=") {
                    for entry in part.dropFirst("domain=".count).split(separator: "|").map(String.init) {
                        let negated = entry.hasPrefix("~")
                        let host = negated ? String(entry.dropFirst()) : entry
                        guard isPlainHost(host) else { return nil }
                        if negated { options.unlessDomains.append("*" + host) } else { options.ifDomains.append("*" + host) }
                    }
                } else if part.hasPrefix("~"), let mapped = resourceTypes[String(part.dropFirst())] {
                    options.negatedTypes.formUnion(mapped)
                } else if let mapped = resourceTypes[part] {
                    options.types.formUnion(mapped)
                } else {
                    return nil
                }
            }
        }
        return options
    }

    /// Converts the ABP pattern (`||domain^`, `|start`, `end|`, `*`, `^`) into a WebKit url-filter regex.
    private static func urlFilter(from pattern: String) -> String? {
        guard pattern.allSatisfy(\.isASCII) else { return nil }

        // A /regex/ pattern is already a regular expression. WebKit's dialect is smaller than ABP's: it rejects
        // counted repetition ({n,m}) and alternation (a|b) with "not supported", which fails the whole list.
        if pattern.count > 2, pattern.hasPrefix("/"), pattern.hasSuffix("/") {
            let inner = String(pattern.dropFirst().dropLast())
            let unsupported = ["{", "}", "|", "(?"]
            return unsupported.contains { inner.contains($0) } ? nil : inner
        }

        var rest = pattern
        var out = ""
        if rest.hasPrefix("||") {
            out += "^[^:]+://([^/]+\\.)?"
            rest.removeFirst(2)
        } else if rest.hasPrefix("|") {
            out += "^"
            rest.removeFirst()
        }
        var anchoredEnd = false
        if rest.hasSuffix("|") {
            anchoredEnd = true
            rest.removeLast()
        }
        if rest.isEmpty || rest == "*" { return nil } // would match every request: not a useful, precise rule

        for ch in rest {
            switch ch {
            case "*": out += ".*"
            case "^": out += "[^a-zA-Z0-9_.%-]"
            case ".", "?", "+", "(", ")", "[", "]", "{", "}", "\\", "$", "|": out += "\\" + String(ch)
            default: out.append(ch)
            }
        }
        if anchoredEnd { out += "$" }
        return out
    }

    // MARK: - Element hiding

    private static func elementHideRule(domains: String, selector: String) -> String? {
        guard isSafeSelector(selector) else { return nil }
        var trigger = Trigger(urlFilter: ".*")

        let entries = domains.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for entry in entries {
            let negated = entry.hasPrefix("~")
            let host = negated ? String(entry.dropFirst()) : entry
            guard isPlainHost(host) else { return nil }
            if negated { trigger.unlessDomains.append("*" + host) } else { trigger.ifDomains.append("*" + host) }
        }
        if !trigger.ifDomains.isEmpty && !trigger.unlessDomains.isEmpty { return nil }

        return "{\"trigger\":\(trigger.json),\"action\":{\"type\":\"css-display-none\",\"selector\":\(jsonString(selector))}}"
    }

    /// Selectors that rely on ABP extensions (`:has-text`, `:-abp-*`, `+js(…)`, `:xpath`, …) cannot be done by WebKit.
    private static func isSafeSelector(_ selector: String) -> Bool {
        guard !selector.isEmpty, !selector.hasPrefix("^"), selector.allSatisfy(\.isASCII) else { return false }
        let unsupported = [":has-text", ":-abp-", ":has(", ":xpath", ":matches-", ":style(", ":remove(",
                           ":upward", ":nth-ancestor", ":min-", ":watch-attr", "+js(", ":others("]
        return !unsupported.contains { selector.contains($0) }
    }

    /// A plain host name: letters, digits, dots and hyphens. Wildcards and paths are not supported.
    private static func isPlainHost(_ host: String) -> Bool {
        !host.isEmpty && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    // MARK: - JSON output

    /// The `trigger` object of a WebKit rule. Keys are written in one fixed order.
    private struct Trigger {
        var urlFilter: String
        var caseSensitive = false
        var loadType: String?
        var resourceTypes: [String] = []
        var ifDomains: [String] = []
        var unlessDomains: [String] = []

        var json: String {
            var parts = ["\"url-filter\":\(ABPConverter.jsonString(urlFilter))"]
            if caseSensitive { parts.append("\"url-filter-is-case-sensitive\":true") }
            if let loadType { parts.append("\"load-type\":[\(ABPConverter.jsonString(loadType))]") }
            if !resourceTypes.isEmpty { parts.append("\"resource-type\":\(ABPConverter.jsonArray(resourceTypes))") }
            if !ifDomains.isEmpty { parts.append("\"if-domain\":\(ABPConverter.jsonArray(ifDomains))") }
            if !unlessDomains.isEmpty { parts.append("\"unless-domain\":\(ABPConverter.jsonArray(unlessDomains))") }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    private static func encode<C: Collection>(_ rules: C) -> Data where C.Element == String {
        var json = "["
        json.reserveCapacity(rules.reduce(2) { $0 + $1.utf8.count + 1 })
        var first = true
        for rule in rules {
            if !first { json.append(",") }
            json.append(rule)
            first = false
        }
        json.append("]")
        return Data(json.utf8)
    }

    /// A JSON string literal. Filter patterns are ASCII, but control characters and quotes are escaped anyway.
    static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    private static func jsonArray(_ values: [String]) -> String {
        "[" + values.map(jsonString).joined(separator: ",") + "]"
    }
}
