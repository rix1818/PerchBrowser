import AppKit

// Entry point. `.accessory` == LSUIElement: no Dock icon, no app-menu bar.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
