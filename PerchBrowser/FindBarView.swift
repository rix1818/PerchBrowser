import AppKit

/// The find-in-page row shown under the toolbar (⌘F). Matching is done by `WKWebView.find`, so nothing here
/// touches the page itself; the owner decides what to search for and how to report the result.
final class FindBarView: NSView, NSSearchFieldDelegate {
    var onSearch: ((String, _ backwards: Bool) -> Void)?
    var onClose: (() -> Void)?

    private let field = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private let previous = NSButton()
    private let next = NSButton()
    private let done = NSButton()

    var isEditing: Bool { field.currentEditor() != nil }
    var query: String { field.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        field.placeholderString = "Find in page"
        field.controlSize = .small
        field.font = .systemFont(ofSize: 12)
        field.target = self
        field.action = #selector(searchChanged)
        field.delegate = self
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.setContentHuggingPriority(.required, for: .horizontal)

        configure(previous, symbol: "chevron.up", tip: "Previous match (⇧⌘G)", action: #selector(findPrevious))
        configure(next, symbol: "chevron.down", tip: "Next match (⌘G)", action: #selector(findNext))
        configure(done, symbol: "xmark", tip: "Close find bar (Esc)", action: #selector(closePressed))

        let row = NSStackView(views: [field, status, previous, next, done])
        row.orientation = .horizontal
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func configure(_ button: NSButton, symbol: String, tip: String, action: Selector) {
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        button.imagePosition = .imageOnly
        button.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        button.toolTip = tip
        button.target = self
        button.action = action
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.widthAnchor.constraint(equalToConstant: 20).isActive = true
    }

    /// Shows the bar, keeps the current query, and puts the cursor in the field.
    func open(focus: Bool = true) {
        isHidden = false
        if focus { window?.makeFirstResponder(field) }
        field.currentEditor()?.selectAll(nil)
    }

    func close() {
        isHidden = true
        status.stringValue = ""
    }

    /// Called by the owner with the result of the last search.
    func showResult(found: Bool, query: String) {
        status.stringValue = query.isEmpty ? "" : (found ? "" : "No matches")
        status.textColor = found ? .secondaryLabelColor : .systemRed
    }

    @objc private func searchChanged() { onSearch?(field.stringValue, false) }
    @objc private func findNext() { onSearch?(field.stringValue, false) }
    @objc private func findPrevious() { onSearch?(field.stringValue, true) }
    @objc private func closePressed() { onClose?() }

    /// Search as you type; Return (the field's action) jumps to the next match.
    func controlTextDidChange(_ obj: Notification) {
        onSearch?(field.stringValue, false)
    }

    /// Escape closes the bar.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onClose?()
            return true
        }
        return false
    }
}
