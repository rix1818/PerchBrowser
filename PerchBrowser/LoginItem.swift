import AppKit
import ServiceManagement

/// "Open at Login" backed by `SMAppService.mainApp` (macOS 13+).
///
/// The system is the source of truth: nothing is stored in UserDefaults, so the toggle always matches
/// Login Items in System Settings. Only a copy in /Applications (or ~/Applications) is registered, because
/// registering a folder under `build/` would break as soon as the app is rebuilt or moved.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static var isInstalledInApplications: Bool {
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
    }

    static func toggle() {
        if isEnabled { disable() } else { enable() }
    }

    private static func enable() {
        guard isInstalledInApplications else {
            showAlert(title: "Install PerchBrowser first",
                      message: "\"Open at Login\" only works from a copy in /Applications. Run Scripts/install-app.sh and try again.")
            return
        }
        do {
            try SMAppService.mainApp.register()
        } catch {
            showAlert(title: "Could not enable Open at Login", message: error.localizedDescription)
            return
        }
        // macOS may ask the user to approve the item in System Settings before it takes effect.
        if SMAppService.mainApp.status == .requiresApproval {
            let alert = NSAlert()
            alert.messageText = "Approve PerchBrowser in System Settings"
            alert.informativeText = "Go to General → Login Items and turn on PerchBrowser."
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Close")
            if alert.runModal() == .alertFirstButtonReturn {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    }

    private static func disable() {
        do {
            try SMAppService.mainApp.unregister()
        } catch {
            showAlert(title: "Could not disable Open at Login", message: error.localizedDescription)
        }
    }

    private static func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
