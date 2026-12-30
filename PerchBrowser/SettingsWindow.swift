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
    @AppStorage(Settings.Key.autoUpdateLists) private var autoUpdateLists = false
    @AppStorage(Settings.Key.historyRetention) private var historyRetention = HistoryRetention.ninetyDays.rawValue

    @State private var lastSample: UInt64?
    @State private var lastDelta: String?
    @State private var updateStatus: String?
    @State private var isUpdating = false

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
                Picker("Keep browsing history", selection: $historyRetention) {
                    ForEach(HistoryRetention.allCases) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                }
                .onChange(of: historyRetention) { _, value in
                    HistoryStore.shared.applyRetention(HistoryRetention(rawValue: value) ?? .ninetyDays)
                }
                Text("History stays on this Mac and is never recorded in a private tab. Choosing \"No history\" "
                     + "deletes what is stored. Clear it at any time from the ••• menu.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Clicks \"Reject all\" on cookie banners that offer it. Applies to pages loaded from now on. "
                     + "Per-site blocking: use the ••• menu on the site.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("HTTPS-only upgrades http:// pages and shows a warning instead of loading them unencrypted.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ProfilesSection()

            Section("Filter lists") {
                Toggle("Update filter lists from their sites", isOn: $autoUpdateLists)
                    .onChange(of: autoUpdateLists) { _, on in
                        if on {
                            runUpdate()
                        } else {
                            BlocklistUpdater.disable()
                            updateStatus = "Using the lists bundled with the app. Downloads were deleted."
                        }
                    }
                HStack {
                    Button("Update now") { runUpdate() }
                        .disabled(!autoUpdateLists || isUpdating)
                    if isUpdating { ProgressView().controlSize(.small) }
                }
                if let updateStatus {
                    Text(updateStatus).font(.callout).foregroundStyle(.secondary)
                }
                Text("Off by default: nothing is downloaded. When on, the lists you have switched on are fetched from "
                     + "easylist.to and secure.fanboy.co.nz at most once a week (checked at launch) and when you press "
                     + "Update now. Those servers see your IP address. No cookies or browsing data are sent. A download "
                     + "must be a valid filter list before it replaces the bundled one. Changes apply to pages loaded "
                     + "from now on.")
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
                costRow("Extra profile in use", "one networking process, about 10–30 MB")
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

    private func runUpdate() {
        guard autoUpdateLists else { return }
        isUpdating = true
        BlocklistUpdater.updateEnabled { outcomes in
            isUpdating = false
            guard autoUpdateLists else { return }
            updateStatus = Self.summary(outcomes)
        }
    }

    private static func summary(_ outcomes: [(Blocklists.Category, BlocklistUpdater.Outcome)]) -> String {
        if outcomes.isEmpty { return "Switch on a filter list first." }
        var parts: [String] = []
        let updated = outcomes.filter { $0.1 == .updated }.map { $0.0.displayName }
        if !updated.isEmpty { parts.append("Updated: " + updated.joined(separator: ", ") + ".") }
        if outcomes.allSatisfy({ $0.1 == .unchanged }) { parts.append("Already up to date.") }
        for (category, outcome) in outcomes {
            if case .failed(let reason) = outcome {
                parts.append("\(category.displayName) not updated: \(reason).")
            }
        }
        return parts.joined(separator: " ")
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

/// Profiles: Default and Private are fixed, named profiles can be renamed or deleted, up to `ProfileStore.maxNamed`.
/// Each row shows how many tabs use it now, and what that costs in memory.
private struct ProfilesSection: View {
    @State private var profiles: [Profile] = []
    @State private var counts: [UUID: Int] = [:]
    @State private var newName = ""
    @State private var message: String?
    @State private var pendingDelete: Profile?

    var body: some View {
        Section("Profiles") {
            LabeledContent(ProfileStore.defaultName, value: tabsText(ProfileStore.defaultID, memory: false))
            ForEach(profiles) { profile in
                ProfileRow(profile: profile, tabsText: tabsText(profile.id, memory: true)) { name in
                    let renamed = ProfileStore.shared.rename(profile.id, to: name)
                    if !renamed { message = "That name is empty, too long, or already used." }
                    return renamed
                } onDelete: {
                    pendingDelete = profile
                }
            }
            LabeledContent(ProfileStore.privateName, value: tabsText(ProfileStore.privateID, memory: true))

            if profiles.count < ProfileStore.maxNamed {
                HStack {
                    TextField("New profile name", text: $newName)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .disabled(ProfileStore.validName(newName) == nil)
                }
            } else {
                Text("You can have up to \(ProfileStore.maxNamed) named profiles. Delete one to add another.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            Text("Each profile has its own cookies, logins and site data. A profile with open tabs runs its own "
                 + "WebKit networking process, about 10–30 MB (estimate). A profile without open tabs uses no memory, "
                 + "and its data stays on disk. Private tabs keep nothing: their data is erased when the last one "
                 + "closes. Default is the browser's original store, so existing logins stay.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: ProfileStore.didChange)) { _ in reload() }
        .confirmationDialog(
            "Delete this profile?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { profile in
            Button("Delete \"\(profile.name)\"", role: .destructive) {
                ProfileStore.shared.remove(profile.id)
                message = nil
                reload()
            }
        } message: { profile in
            let open = counts[profile.id] ?? 0
            Text(open > 0
                 ? "Its cookies, logins and site data are erased. The \(open) open tab\(open == 1 ? "" : "s") in it will close."
                 : "Its cookies, logins and site data are erased.")
        }
    }

    private func reload() {
        profiles = ProfileStore.shared.named
        counts = ProfileStore.shared.openTabCounts
    }

    private func add() {
        guard ProfileStore.validName(newName) != nil else { return }
        if ProfileStore.shared.add(name: newName) != nil {
            newName = ""
            message = nil
        } else if ProfileStore.shared.named.count >= ProfileStore.maxNamed {
            message = "You already have \(ProfileStore.maxNamed) named profiles. Delete one first."
        } else {
            message = "That name is already used. Default and Private are reserved."
        }
        reload()
    }

    /// "2 tabs open · about 10–30 MB" for a profile in use, "Not in use" otherwise. The memory figure is an estimate.
    private func tabsText(_ id: UUID, memory: Bool) -> String {
        let open = counts[id] ?? 0
        if open == 0 { return memory ? "Not in use" : "No tabs open" }
        let tabs = "\(open) tab\(open == 1 ? "" : "s") open"
        return memory ? "\(tabs) · about 10–30 MB" : tabs
    }
}

/// One named profile: an editable name (Return saves; an invalid name reverts), its usage, and Delete.
private struct ProfileRow: View {
    let profile: Profile
    let tabsText: String
    let onRename: (String) -> Bool
    let onDelete: () -> Void

    @State private var draft = ""

    var body: some View {
        HStack {
            TextField("Name", text: $draft)
                .onSubmit {
                    if !onRename(draft) { draft = profile.name }
                }
            Text(tabsText)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize()
            Button("Delete", role: .destructive, action: onDelete)
        }
        .onAppear { draft = profile.name }
        .onChange(of: profile.name) { _, name in draft = name }
    }
}
