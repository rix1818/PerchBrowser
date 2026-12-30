import AppKit
import SwiftUI

/// Owns the Settings window. The SwiftUI view tree is built only when the window is opened, and it is released
/// when the window closes, so an app that is never configured pays nothing for it.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView())
            let w = NSWindow(contentViewController: hosting)
            w.title = "PerchBrowser Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Deferred: the window is still in its own close call when this runs.
        DispatchQueue.main.async { [weak self] in
            self?.window?.contentViewController = nil
            self?.window = nil
        }
    }
}

/// Feature switches with their memory cost. Costs are documented estimates: most of a page's memory lives in
/// WebKit's separate processes, which macOS does not let the app measure per feature.
struct SettingsView: View {
    @AppStorage(Settings.Key.idleSuspendMinutes) private var idleMinutes = Config.defaultIdleSuspendMinutes
    @AppStorage(Settings.Key.batterySaver) private var batterySaver = false
    @AppStorage(Settings.Key.blockAds) private var blockAds = true
    @AppStorage(Settings.Key.blockTrackers) private var blockTrackers = true
    @AppStorage(Settings.Key.hideCookieBanners) private var hideCookieBanners = true
    @AppStorage(Settings.Key.httpsOnly) private var httpsOnly = true
    @AppStorage(Settings.Key.autoRejectCookies) private var autoRejectCookies = true

    @State private var lastSample: UInt64?
    @State private var lastDelta: String?

    var body: some View {
        Form {
            Section("Memory") {
                Picker("Suspend hidden tab after", selection: $idleMinutes) {
                    ForEach(Config.idleSuspendPresets, id: \.self) { minutes in
                        Text(minutes == 0 ? "Never" : "\(minutes) minutes").tag(minutes)
                    }
                }
                Text("Idle cost: none. The tab is unloaded and its page state is kept, so it reloads when reopened.")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Battery saver", isOn: $batterySaver)
                Text("Suspends hidden tabs after \(Config.batterySaverIdleMinutes) minutes, releases background "
                     + "tabs (they keep their mark), and pauses media when the browser is hidden.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Privacy") {
                Toggle("Block ads", isOn: $blockAds)
                Toggle("Block trackers", isOn: $blockTrackers)
                Toggle("Hide cookie banners", isOn: $hideCookieBanners)
                Toggle("HTTPS-only", isOn: $httpsOnly)
                Toggle("Reject cookies automatically", isOn: $autoRejectCookies)
                Text("Clicks \"Reject all\" on cookie banners that offer it. Applies to pages loaded from now on. "
                     + "Per-site blocking: use the ••• menu on the site.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Filter lists: EasyList, EasyPrivacy and EasyList Cookie, bundled and converted on this Mac. "
                     + "Nothing is downloaded. Changes apply to pages loaded from now on. HTTPS-only upgrades "
                     + "http:// pages and shows a warning instead of loading them unencrypted.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Measure memory") {
                LabeledContent("App process now", value: MemoryReporter.formattedFootprint())
                HStack {
                    Button("Measure") { measure() }
                    if let lastDelta {
                        Text(lastDelta).font(.callout).foregroundStyle(.secondary)
                    }
                }
                Text("Press Measure, turn a feature on or open a page, then press Measure again to see the change in "
                     + "the app process. Page memory lives in WebKit processes and is not included.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Costs at a glance") {
                costRow("Background tab (kept running)", "one web process, about 10–30 MB or more")
                costRow("Extra profile in use (planned)", "one networking process, about 10–30 MB")
                costRow("Find in page, page zoom, PDF, Web Inspector", "none while idle")
            }
        }
        .formStyle(.grouped)
        .onChange(of: blockAds) { _, _ in Blocklists.settingsDidChange() }
        .onChange(of: blockTrackers) { _, _ in Blocklists.settingsDidChange() }
        .onChange(of: hideCookieBanners) { _, _ in Blocklists.settingsDidChange() }
        .onChange(of: autoRejectCookies) { _, _ in Blocklists.settingsDidChange() }
        .frame(width: 480, height: 680)
    }

    private func costRow(_ title: String, _ cost: String) -> some View {
        LabeledContent(title) { Text(cost).font(.callout).foregroundStyle(.secondary) }
    }

    private func measure() {
        let current = MemoryReporter.footprintBytes()
        defer { lastSample = current }
        guard let previous = lastSample, let current else {
            lastDelta = "Measurement started. Change something, then press Measure again."
            return
        }
        let change = (Double(current) - Double(previous)) / 1_048_576.0
        lastDelta = String(format: "%+.1f MB since the last measurement", change)
    }
}
