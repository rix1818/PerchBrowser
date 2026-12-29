import AppKit

/// Slim tab strip. Rebuilt only when the tab count changes; otherwise labels are updated in place.
final class TabStripView: NSView {
    struct Item {
        let title: String
        let isSelected: Bool
        let keepAlive: Bool
    }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onNew: (() -> Void)?
    var onToggleKeepAlive: ((Int) -> Void)?

    /// Narrowest a tab may get before the strip scrolls instead of squeezing it further.
    private static let minTabWidth: CGFloat = 72

    private let scroll = NSScrollView()
    private let tabsStack = NSStackView()
    private var minStackWidth: NSLayoutConstraint!
    private let newButton = NSButton()
    private var itemViews: [TabItemView] = []
    private var lastSelectedIndex: Int?
    private var lastItemCount = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        tabsStack.orientation = .horizontal
        tabsStack.distribution = .fillEqually
        tabsStack.spacing = 2
        tabsStack.translatesAutoresizingMaskIntoConstraints = false
        minStackWidth = tabsStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)

        // Tabs share the visible width, but never shrink below `minTabWidth`: past that the stack grows
        // (see `update`) and the scroll view scrolls. Trackpad and scroll wheel scroll it sideways.
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = tabsStack
        scroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let clip = scroll.contentView
        let fill = tabsStack.widthAnchor.constraint(equalTo: clip.widthAnchor)
        fill.priority = .defaultLow
        NSLayoutConstraint.activate([
            tabsStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            tabsStack.topAnchor.constraint(equalTo: clip.topAnchor),
            tabsStack.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
            fill, minStackWidth,
        ])

        newButton.isBordered = false
        newButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")
        newButton.imagePosition = .imageOnly
        newButton.toolTip = "New Tab (⌘T)"
        newButton.target = self
        newButton.action = #selector(newPressed)
        newButton.setContentHuggingPriority(.required, for: .horizontal)
        newButton.widthAnchor.constraint(equalToConstant: 22).isActive = true

        let outer = NSStackView(views: [scroll, newButton])
        outer.orientation = .horizontal
        outer.spacing = 4
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor),
            outer.topAnchor.constraint(equalTo: topAnchor),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(items: [Item], canAddTab: Bool) {
        newButton.isEnabled = canAddTab
        if items.count != itemViews.count {
            itemViews.forEach { $0.removeFromSuperview() }
            itemViews = items.indices.map { i in
                let v = TabItemView()
                v.onSelect = { [weak self] in self?.onSelect?(i) }
                v.onClose = { [weak self] in self?.onClose?(i) }
                v.onToggleKeepAlive = { [weak self] in self?.onToggleKeepAlive?(i) }
                tabsStack.addArrangedSubview(v)
                return v
            }
        }
        for (view, item) in zip(itemViews, items) {
            view.configure(title: item.title, selected: item.isSelected, keepAlive: item.keepAlive)
        }
        minStackWidth.constant = CGFloat(items.count) * Self.minTabWidth

        // Keep the selected tab in view when selection or tab count changes (e.g. ⌘⇧]), without yanking the
        // strip back while the user is manually scrolling and an active page updates its title.
        let selectedIndex = items.firstIndex(where: { $0.isSelected })
        let selectionChanged = selectedIndex != lastSelectedIndex || items.count != lastItemCount
        lastSelectedIndex = selectedIndex
        lastItemCount = items.count
        if selectionChanged, let index = selectedIndex, itemViews.indices.contains(index) {
            let view = itemViews[index]
            DispatchQueue.main.async { view.scrollToVisible(view.bounds) }
        }
    }

    @objc private func newPressed() { onNew?() }
}

private final class TabItemView: NSView {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onToggleKeepAlive: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    /// Small marker shown only while the tab is kept running in background.
    private let keepAliveBadge = NSImageView()
    private let keepAliveItem = NSMenuItem(title: "Keep Running in Background", action: nil, keyEquivalent: "")
    private var isSelected = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5

        keepAliveBadge.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath",
                                       accessibilityDescription: "Running in background")
        keepAliveBadge.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        keepAliveBadge.toolTip = "Keeps running in background"
        keepAliveBadge.isHidden = true
        keepAliveBadge.setContentHuggingPriority(.required, for: .horizontal)

        keepAliveItem.target = self
        keepAliveItem.action = #selector(keepAlivePressed)
        let contextMenu = NSMenu()
        contextMenu.addItem(keepAliveItem)
        menu = contextMenu

        label.font = .systemFont(ofSize: 11)
        label.lineBreakMode = .byTruncatingTail
        label.textColor = .labelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")
        closeButton.imagePosition = .imageOnly
        closeButton.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        closeButton.toolTip = "Close Tab (⌘W)"
        closeButton.target = self
        closeButton.action = #selector(closePressed)

        let stack = NSStackView(views: [keepAliveBadge, label, closeButton])
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(title: String, selected: Bool, keepAlive: Bool) {
        if label.stringValue != title { label.stringValue = title }
        toolTip = title
        keepAliveBadge.isHidden = !keepAlive
        keepAliveItem.state = keepAlive ? .on : .off
        if selected != isSelected {
            isSelected = selected
            needsDisplay = true
        }
        updateBackground()
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateBackground() }
    override func viewDidChangeEffectiveAppearance() { updateBackground() }

    /// Semantic colors resolved against the CURRENT appearance, so Dark Mode switches apply live.
    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.28)
                : NSColor.quaternarySystemFill).cgColor
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onSelect?() }
    @objc private func closePressed() { onClose?() }
    @objc private func keepAlivePressed() { onToggleKeepAlive?() }
}
