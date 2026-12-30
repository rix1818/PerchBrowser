import Foundation
import WebKit

/// Custom CSS and JavaScript for one site. CSS is injected at the start of the page, JavaScript once the document
/// has loaded. Both run in the main frame only. The page's own content security policy does not apply to them.
struct SiteStyle: Codable, Equatable {
    var css: String
    var js: String

    /// Longest allowed text for each part, in characters.
    static let maxLength = 100_000

    private var hasCSS: Bool { !css.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var hasJS: Bool { !js.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// True when neither part has any text. Saving an empty style removes the site's entry.
    var isEmpty: Bool { !hasCSS && !hasJS }

    var isWithinLimits: Bool { css.count <= Self.maxLength && js.count <= Self.maxLength }

    /// The user scripts for this style: CSS first (document start), then JavaScript (document end).
    var userScripts: [WKUserScript] {
        var scripts: [WKUserScript] = []
        if hasCSS {
            scripts.append(WKUserScript(source: Self.cssScript(css), injectionTime: .atDocumentStart,
                                        forMainFrameOnly: true))
        }
        if hasJS {
            scripts.append(WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        return scripts
    }

    /// Wraps CSS in a `<style>` element. The CSS is passed as a JSON string literal, so quotes and line breaks in it
    /// cannot end the script early.
    static func cssScript(_ css: String) -> String {
        let literal = jsStringLiteral(css)
        return "(function () {"
            + " var style = document.createElement('style');"
            + " style.textContent = \(literal);"
            + " var root = document.head || document.documentElement;"
            + " if (root) {"
            + "   root.appendChild(style);"
            + " } else {"
            + "   document.addEventListener('DOMContentLoaded', function () {"
            + "     (document.head || document.documentElement).appendChild(style);"
            + "   }, { once: true });"
            + " }"
            + " })();"
    }

    /// A JavaScript string literal for `text`, built from JSON encoding of a one-element array (which accepts any
    /// string, including bare strings containing quotes or newlines).
    static func jsStringLiteral(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let json = String(data: data, encoding: .utf8),
              json.count >= 2 else { return "\"\"" }
        return String(json.dropFirst().dropLast())
    }
}

/// Stores each site's custom CSS and JavaScript, keyed by exact host (not its subdomains), as JSON in UserDefaults.
final class SiteStyleStore {
    static let shared = SiteStyleStore(defaults: .standard)

    private static let storeKey = "perch.siteStyles"

    private let defaults: UserDefaults
    private var styles: [String: SiteStyle]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storeKey),
           let decoded = try? JSONDecoder().decode([String: SiteStyle].self, from: data) {
            styles = decoded
        } else {
            styles = [:]
        }
    }

    /// The style saved for exactly this host (case-insensitive), or nil.
    func style(forHost host: String?) -> SiteStyle? {
        guard let key = host?.lowercased(), !key.isEmpty else { return nil }
        return styles[key]
    }

    /// Saves the style for `host`. An empty style removes the host's entry.
    func setStyle(_ style: SiteStyle, forHost host: String) {
        let key = host.lowercased()
        if style.isEmpty {
            styles[key] = nil
        } else {
            styles[key] = style
        }
        if let data = try? JSONEncoder().encode(styles) {
            defaults.set(data, forKey: Self.storeKey)
        }
    }
}
