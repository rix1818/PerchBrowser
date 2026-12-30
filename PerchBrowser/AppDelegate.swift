import AppKit

/// App lifecycle. Launch = menu bar icon ONLY: no window, no web view (those are created lazily on first open).
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: BrowserModeCoordinator!
    private var statusItemController: StatusItemController!
    private var hotKey: GlobalHotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Blocklists.prepare()                   // converts + compiles the filter lists in the background
        BlocklistUpdater.checkIfDue()          // only if the user opted in: at most one check a week
        HistoryStore.shared.applyRetention(Settings.shared.historyRetention)  // drops visits past the limit
        coordinator = BrowserModeCoordinator() // restores tab metadata only
        coordinator.startKeptAliveTabs()       // the only web views created at launch: tabs marked "keep running"
        installMainMenu()

        statusItemController = StatusItemController()
        statusItemController.onClick = { [weak self] in self?.coordinator.statusItemClicked() }
        coordinator.statusButton = statusItemController.button

        hotKey = GlobalHotKey(keyCode: Config.hotKeyCode, modifiers: Config.hotKeyModifiers) { [weak self] in
            self?.coordinator.toggleFromHotKey()
        }
        coordinator.isHotKeyRegistered = (hotKey != nil)
        if hotKey == nil {
            NSLog("PerchBrowser: could not register the global hotkey (already taken by another app?)")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.tabManager.flushPendingPersist()
    }

    // MARK: Main menu
    //
    // An LSUIElement (accessory) app has no menu bar by default, so standard editing shortcuts would never
    // reach the first responder. This minimal menu stays invisible, but its key equivalents (⌘A/C/V/X/Z,
    // ⌘Q, tab and navigation shortcuts) drive the responder chain.

    private func installMainMenu() {
        let main = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "PerchBrowser")
        let settings = NSMenuItem(title: "Settings…", action: #selector(BrowserModeCoordinator.openSettings(_:)), keyEquivalent: ",")
        settings.target = coordinator
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit PerchBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        // Edit menu: nil targets → standard responder-chain selectors
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)

        // Browser menu: targets the coordinator explicitly so it works regardless of first responder.
        let browserItem = NSMenuItem()
        let browser = NSMenu(title: "Browser")
        func add(_ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = [.command]) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = coordinator
            browser.addItem(item)
        }
        add("New Tab", #selector(BrowserModeCoordinator.newTab(_:)), "t")
        add("New Private Tab", #selector(BrowserModeCoordinator.newPrivateTab(_:)), "n", [.command, .shift])
        add("Close Tab", #selector(BrowserModeCoordinator.closeTab(_:)), "w")
        add("Next Tab", #selector(BrowserModeCoordinator.nextTab(_:)), "]", [.command, .shift])
        add("Previous Tab", #selector(BrowserModeCoordinator.previousTab(_:)), "[", [.command, .shift])
        add("Next Tab (⌃Tab)", #selector(BrowserModeCoordinator.nextTab(_:)), "\t", [.control])
        add("Previous Tab (⌃⇧Tab)", #selector(BrowserModeCoordinator.previousTab(_:)), "\t", [.control, .shift])
        browser.addItem(.separator())
        add("Back", #selector(BrowserModeCoordinator.goBack(_:)), "[")
        add("Forward", #selector(BrowserModeCoordinator.goForward(_:)), "]")
        add("Reload", #selector(BrowserModeCoordinator.reloadPage(_:)), "r")
        add("Open Address Bar", #selector(BrowserModeCoordinator.focusAddressBar(_:)), "l")
        add("Tear Off / Re-dock", #selector(BrowserModeCoordinator.toggleTearOff(_:)), "d", [.command, .shift])
        add("Keep Tab Running in Background", #selector(BrowserModeCoordinator.toggleKeepAlive(_:)), "k", [.command, .shift])
        browser.addItem(.separator())
        add("Quick Switcher…", #selector(BrowserModeCoordinator.openQuickSwitcher(_:)), "k")
        add("Find in Page…", #selector(BrowserModeCoordinator.find(_:)), "f")
        add("Find Next", #selector(BrowserModeCoordinator.findNext(_:)), "g")
        add("Find Previous", #selector(BrowserModeCoordinator.findPrevious(_:)), "g", [.command, .shift])
        browser.addItem(.separator())
        add("Zoom In", #selector(BrowserModeCoordinator.zoomIn(_:)), "=")
        add("Zoom Out", #selector(BrowserModeCoordinator.zoomOut(_:)), "-")
        add("Actual Size", #selector(BrowserModeCoordinator.actualSize(_:)), "0")
        browser.addItem(.separator())
        add("Save as PDF…", #selector(BrowserModeCoordinator.savePDF(_:)), "s", [.command, .shift])
        add("Picture in Picture", #selector(BrowserModeCoordinator.togglePictureInPicture(_:)), "p", [.command, .shift])
        add("Reader Mode", #selector(BrowserModeCoordinator.toggleReaderMode(_:)), "r", [.command, .shift])
        add("Print…", #selector(BrowserModeCoordinator.printPage(_:)), "p")
        browserItem.submenu = browser
        main.addItem(browserItem)

        NSApp.mainMenu = main
    }
}
