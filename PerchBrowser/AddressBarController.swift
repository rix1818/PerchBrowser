import AppKit

/// Text field that reports focus so the chrome can reveal itself immediately.
final class AddressTextField: NSTextField {
    var onFocusGained: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusGained?() }
        return ok
    }
}

/// The address bar doubles as search: URL-vs-query parsing + navigation callback.
final class AddressBarController: NSObject, NSTextFieldDelegate {
    let field = AddressTextField()

    var onNavigate: ((URL) -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onCancel: (() -> Void)?

    var isFocused: Bool { field.currentEditor() != nil }

    override init() {
        super.init()
        field.delegate = self
        field.target = self
        field.action = #selector(submit(_:))
        field.placeholderString = "Search or enter address"
        field.bezelStyle = .roundedBezel
        field.controlSize = .small
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.onFocusGained = { [weak self] in self?.onFocusChanged?(true) }
    }

    func setPlaceholder(private isPrivate: Bool) {
        field.placeholderString = isPrivate ? "Private — search or enter address" : "Search or enter address"
    }

    /// Shows the current page URL unless the user is typing.
    func display(_ url: URL?) {
        guard !isFocused else { return }
        let s = url?.absoluteString ?? ""
        if field.stringValue != s { field.stringValue = s }
    }

    func focusAndSelectAll() {
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    @objc private func submit(_ sender: Any?) {
        guard let url = Self.resolve(field.stringValue, searchTemplate: Settings.shared.searchTemplate) else { return }
        onNavigate?(url)
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidEndEditing(_ obj: Notification) {
        onFocusChanged?(false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        return false
    }

    // MARK: Parsing

    private static let queryAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&+=#")
        return set
    }()

    /// Turns raw input into a URL: explicit URL, bare host (localhost / IP / host.tld[/path]) or a search query.
    static func resolve(_ raw: String, searchTemplate: String) -> URL? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }

        if input.lowercased() == "about:blank" { return URL(string: "about:blank") }

        let hasWhitespace = input.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
        if !hasWhitespace {
            // Explicit scheme://…
            if matches(input, #"^[A-Za-z][A-Za-z0-9+.\-]*://\S+$"#), let url = URL(string: input) { return url }
            // localhost[:port][/path], IPv4, [IPv6] → plain http (local/dev servers rarely have TLS).
            if matches(input, #"^localhost(:\d+)?([/?#].*)?$"#, caseInsensitive: true)
                || matches(input, #"^\d{1,3}(\.\d{1,3}){3}(:\d+)?([/?#].*)?$"#)
                || matches(input, #"^\[[0-9A-Fa-f:]+\](:\d+)?([/?#].*)?$"#) {
                return URL(string: "http://" + input)
            }
            // host.tld[:port][/path] → https
            if matches(input, #"^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}(:\d+)?([/?#].*)?$"#) {
                return URL(string: "https://" + input)
            }
        }

        guard let encoded = input.addingPercentEncoding(withAllowedCharacters: queryAllowed) else { return nil }
        return URL(string: searchTemplate.replacingOccurrences(of: "%@", with: encoded))
    }

    private static func matches(_ s: String, _ pattern: String, caseInsensitive: Bool = false) -> Bool {
        var options: String.CompareOptions = [.regularExpression]
        if caseInsensitive { options.insert(.caseInsensitive) }
        return s.range(of: pattern, options: options) != nil
    }
}
