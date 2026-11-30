import AppKit

/// Owns the menu bar icon. Left click → `onClick`; right/control click → a tiny context menu.
final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    var onClick: (() -> Void)?
    var onToggleTearOff: (() -> Void)?

    var button: NSStatusBarButton? { statusItem.button }

    override init() {
        super.init()
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: "globe", accessibilityDescription: "PerchBrowser")
        button.image?.isTemplate = true
        button.toolTip = "PerchBrowser"
        button.target = self
        button.action = #selector(clicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    deinit {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showContextMenu()
        } else {
            onClick?()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        let open = NSMenuItem(title: "Open / Re-dock", action: #selector(openItem), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit PerchBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil // keep left-click routed to our action
    }

    @objc private func openItem() { onClick?() }
}
