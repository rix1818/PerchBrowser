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

    /// The dropdown under the field. The owner adds it to the view hierarchy.
    let suggestions = AddressSuggestionsView()

    var onNavigate: ((URL) -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onCancel: (() -> Void)?
    /// Picked a suggestion, by Return or by click.
    var onSuggestionPick: ((QuickSwitcherItem) -> Void)?
    /// The open tabs as rows, in tab-strip order.
    var tabItems: (() -> [QuickSwitcherItem])?

    /// Recent history, loaded when focus enters the field. Empty in a private tab.
    private var historyItems: [QuickSwitcherItem] = []
    private var userHasTyped = false
    private var dismissedByEscape = false

    var isFocused: Bool { field.currentEditor() != nil }
    var suggestionsVisible: Bool { !suggestions.isHidden }

    override init() {
        super.init()
        field.delegate = self
        field.target = self
        field.action = #selector(submit(_:))
        field.placeholderString = "Search or enter address"
        suggestions.onPick = { [weak self] item in self?.onSuggestionPick?(item) }
        NotificationCenter.default.addObserver(self, selector: #selector(historyDidChange),
                                               name: HistoryStore.didChange, object: nil)
        field.bezelStyle = .roundedBezel
        field.controlSize = .small
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.onFocusGained = { [weak self] in
            guard let self else { return }
            self.userHasTyped = false
            self.dismissedByEscape = false
            self.loadHistory()
            self.onFocusChanged?(true)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Ranks the typed text against open tabs, favorites and history. Empty text gives no rows.
    static func suggestions(for typed: String, tabs: [QuickSwitcherItem], favorites: [QuickSwitcherItem],
                            history: [QuickSwitcherItem]) -> [QuickSwitcherItem] {
        let query = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return QuickSwitcherSearch.rank(query: query, tabs: tabs, favorites: favorites, history: history,
                                        limit: AddressSuggestionsView.maxRows)
    }

    func hideSuggestions() {
        suggestions.hide()
    }

    private func refreshSuggestions(preserveSelection: Bool = false) {
        guard isFocused, userHasTyped, !dismissedByEscape else {
            hideSuggestions()
            return
        }
        let rows = Self.suggestions(
            for: field.stringValue,
            tabs: tabItems?() ?? [],
            favorites: QuickSwitcherItem.favorites(from: FavoritesStore.shared.all),
            history: historyItems)
        suggestions.show(rows, preserveSelection: preserveSelection)
    }

    private func loadHistory() {
        historyItems = []
        guard !isPrivateSession else { return }
        HistoryStore.shared.search("", limit: 500) { [weak self] entries in
            guard let self, !self.isPrivateSession else { return }
            self.historyItems = QuickSwitcherItem.pages(from: entries)
            if self.isFocused && self.userHasTyped && !self.dismissedByEscape {
                self.refreshSuggestions(preserveSelection: true)
            }
        }
    }

    @objc private func historyDidChange() {
        guard isFocused else { return }
        loadHistory()
    }

    /// True while the selected tab is private. Private tabs never show history suggestions.
    private(set) var isPrivateSession = false

    func setPlaceholder(private isPrivate: Bool) {
        isPrivateSession = isPrivate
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

    func controlTextDidChange(_ obj: Notification) {
        userHasTyped = true
        dismissedByEscape = false
        refreshSuggestions()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        userHasTyped = false
        dismissedByEscape = false
        hideSuggestions()
        onFocusChanged?(false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // With the list open: arrows move the highlight, Return opens it, and Escape closes it before it cancels.
        if suggestionsVisible {
            if selector == #selector(NSResponder.moveDown(_:)) {
                suggestions.moveSelection(by: 1)
                return true
            }
            if selector == #selector(NSResponder.moveUp(_:)) {
                suggestions.moveSelection(by: -1)
                return true
            }
            if selector == #selector(NSResponder.insertNewline(_:)), let item = suggestions.selectedItem {
                onSuggestionPick?(item)
                return true
            }
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            if suggestionsVisible {
                dismissedByEscape = true
                hideSuggestions()
            } else {
                onCancel?()
            }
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
