import AppKit

/// The dropdown under the address field: open tabs, favorites and history that match what is typed.
///
/// The table refuses first responder, so the address field keeps focus while the list is clicked or moved through
/// with the arrow keys. `AddressBarController` drives it from the field's delegate methods.
final class AddressSuggestionsView: NSVisualEffectView, NSTableViewDataSource, NSTableViewDelegate {
    static let maxRows = 6
    static let rowHeight: CGFloat = 38

    /// Called with the row that was clicked.
    var onPick: ((QuickSwitcherItem) -> Void)?

    private(set) var items: [QuickSwitcherItem] = []
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var heightConstraint: NSLayoutConstraint?

    private static let cellID = NSUserInterfaceItemIdentifier("suggestionCell")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        isHidden = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("suggestion"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .regular
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked(_:))

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let height = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint = height
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            height,
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var selectedItem: QuickSwitcherItem? {
        let row = table.selectedRow
        return items.indices.contains(row) ? items[row] : nil
    }

    /// Shows the rows, or hides the list when there are none. Nothing is highlighted until the arrow keys move, unless
    /// `preserveSelection` is true and the previously highlighted item is still present.
    func show(_ rows: [QuickSwitcherItem], preserveSelection: Bool = false) {
        let previousID = preserveSelection ? selectedItem?.id : nil
        items = Array(rows.prefix(Self.maxRows))
        table.reloadData()
        if let previousID, let index = items.firstIndex(where: { $0.id == previousID }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        isHidden = items.isEmpty
        heightConstraint?.constant = CGFloat(items.count) * Self.rowHeight
    }

    func hide() {
        guard !items.isEmpty || !isHidden else { return }
        items = []
        table.reloadData()
        isHidden = true
        heightConstraint?.constant = 0
    }

    /// Moves the highlight. From no highlight, Down selects the first row and Up selects the last.
    func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let current = table.selectedRow
        let next: Int
        if current < 0 {
            next = delta > 0 ? 0 : items.count - 1
        } else {
            next = min(max(current + delta, 0), items.count - 1)
        }
        table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    @objc private func rowClicked(_ sender: Any?) {
        let row = table.clickedRow
        guard items.indices.contains(row) else { return }
        onPick?(items[row])
    }

    // MARK: NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: self) as? SuggestionCell
            ?? SuggestionCell(identifier: Self.cellID)
        cell.configure(items[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { Self.rowHeight }
}

/// One suggestion: the title, and under it a badge (if any) and the URL.
private final class SuggestionCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        title.font = .systemFont(ofSize: 12)
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 10)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle

        let stack = NSStackView(views: [title, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            detail.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ item: QuickSwitcherItem) {
        title.stringValue = item.title
        let badge = item.isOpenTab ? "Open tab · " : (item.isFavorite ? "Favorite · " : "")
        detail.stringValue = badge + item.subtitle
    }
}
