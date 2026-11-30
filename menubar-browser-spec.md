# Build Spec: "PerchBrowser" — A Lightweight Menu Bar Web Browser for macOS

> **Role & goal.** You are an expert macOS/AppKit engineer. Generate a complete, compilable Xcode project for a native menu bar web browser named **PerchBrowser**. The app must be minimal in RAM, resizable, and switch between a menu-bar popover and a detachable floating window. Favor correctness and low memory over features. Produce the full project (not snippets): all Swift files, `Info.plist`, entitlements, asset catalog, and an `Xcode` project structure that builds and runs. After the code, include a short "How to build & run" section and a "Memory notes" section explaining each memory decision you made.

---

## 1. Summary

PerchBrowser is a single-purpose, low-footprint web browser that lives in the macOS menu bar. Clicking its menu bar icon opens a compact browsing panel; the panel can be torn off into a resizable, movable floating window. It supports a small number of lightweight tabs (inactive tabs are suspended to reclaim RAM). The address bar doubles as search. The chrome is minimal and appears on hover/focus. A system-wide global hotkey toggles visibility. The user can switch between a persistent (stay-logged-in) session and a private/ephemeral session.

The defining constraint is **low RAM usage**. Every architectural choice should be justified against that goal.

---

## 2. Hard requirements (non-negotiable)

1. **Language / framework:** Swift + **AppKit** (not SwiftUI). Use `NSStatusItem` for the menu bar, `NSPopover` for the anchored panel, and a custom **`NSWindow`** (a plain titled+resizable window, not `NSPanel`) for the floating mode. AppKit is chosen for fine-grained control over window lifecycle and memory.
2. **Rendering engine:** Use **WKWebView (WebKit)** — Apple's system engine. Rationale to state in code comments: it shares the system WebKit process infrastructure, has the smallest incremental RAM cost of any embeddable engine on macOS, needs no bundled binaries (keeps app size tiny), and integrates natively with macOS. Do **not** bundle Chromium/CEF — it would directly contradict the low-RAM goal.
3. **Target:** Latest macOS only (use newest stable APIs freely). Personal use / sideload — **no App Store sandbox required**, but still request only the entitlements actually needed.
4. **Window modes — both, toggleable:**
   - **Popover mode (default, and the mode the app ALWAYS launches in):** `NSPopover` anchored to the `NSStatusItem` button, drops down below the menu bar icon, dismisses on click-outside. The menu bar icon click must always control the popover; it must never leave a stale/empty floating window behind, and it must always provide a way back to the popover from floating mode.
   - **Floating mode:** a "tear off" action detaches the current content into a standalone, freely **resizable**, movable window. Use a **plain `NSWindow`** (NOT `NSPanel`) for the floating window — `NSPanel`/title-less/`fullSizeContentView` configurations broke edge/corner resizing. Provide a visible control to tear off and to re-dock. Floating is a temporary choice and must NOT become the persistent default (always relaunch in popover mode).
5. **Resizable floating window (critical, historically hard):** The floating window must be resizable from **all four edges AND all four corners**. A full-bleed `WKWebView` swallows AppKit's native edge/corner resize hit-testing, so a naive `.resizable` `NSWindow` will NOT resize. The working solution (verified; use it):
   - **Intercept in the window, not in a view.** Subclass `NSWindow` (`FloatingWindow`) and override `sendEvent(_:)`. On `leftMouseDown` within ~6pt of any edge/corner, start the resize **before** the event reaches the web view; also swallow `mouseMoved` near the edges and set the resize cursor (`NSCursor.frameResize(position:directions:)`, macOS 15+). A `hitTest(_:)`/`resetCursorRects` approach on the content view was tried and does NOT work, because the web view's own tracking areas win.
   - **Modal tracking loop.** Run the resize as a loop using `NSApp.nextEvent(matching:[.leftMouseDragged,.leftMouseUp], until:.distantFuture, inMode:.eventTracking, dequeue:true)`, computing the delta from **absolute screen mouse position** (`NSEvent.mouseLocation`) — NOT `event.deltaX/deltaY` (raw device deltas that read ~0). Respect a sensible minimum size, anchoring the opposite edge.
   - **Never set `preferredContentSize`** on the content view controller. Auto Layout turns it into priority-501 size constraints that lock the window and snap it back to its original size on mouse-up. Size the popover with `popover.contentSize` instead, and host the content in the window through a plain container `contentView` (not `contentViewController`), pinned with constraints; when the content leaves the window, remove it and restore `translatesAutoresizingMaskIntoConstraints = true`.
   - The popover itself is not user-resizable (a macOS limitation) — that is expected.

---

## 3. Memory strategy (the core of this app)

**Chosen strategy: "keep alive, minimal" at the app level, combined with per-tab suspension.** Resolve the apparent tension explicitly as follows:

- Keep **exactly one** web process / active `WKWebView` alive **on screen** at a time — the foreground tab. The only exception is the opt-in **keep-running-in-background tabs** of §15, which the user marks explicitly and which are capped. Do **not** tear down the whole app's web stack when the window hides, so the foreground page keeps its in-page state (scroll position, form input, logged-in view) when the user reopens the panel.
- **Inactive tabs are suspended, not kept live** (unless marked keep-alive, §15). A suspended tab must not hold a live `WKWebView`. Implement suspension by one of:
  - serializing the tab's `WKWebView.interactionState` (or at minimum its URL + `backForwardList` + scroll offset), then **releasing the `WKWebView` entirely** (`webView.removeFromSuperview()` and drop all strong references so it deallocs), and
  - lazily recreating the `WKWebView` and restoring `interactionState` only when the tab is reactivated.
- Share a single `WKWebsiteDataStore` across tabs (one persistent, one non-persistent for private mode) so you don't spin up redundant storage infrastructure. Do **not** create or configure a `WKProcessPool`: it is deprecated and has no effect on current macOS.
- Configure `WKWebViewConfiguration` for minimal footprint: disable unneeded features, set `suppressesIncrementalRendering` conservatively, and cap the number of simultaneously live web views to 1 foreground plus the capped keep-alive tabs of §15. Use `URLCache` with a small memory/disk capacity.
- When the window is fully hidden for an extended, configurable idle period (e.g. a few minutes), optionally suspend even the foreground tab the same way, and show a lightweight "tap to reload" state on reopen. Make this idle-suspend threshold a constant that is easy to tune; default it conservatively so normal quick reopen never reloads. A foreground tab marked keep-alive is **parked** (kept running off screen), never unloaded, so no "tap to reload" state applies to it.
- Expose the current approximate RAM use somewhere unobtrusive (e.g. a tooltip or a line in a small "About/Debug" area) so the user can verify the app is behaving. Use `task_info` / `mach_task_basic_info` (resident size) for this; keep it optional and cheap.

State in comments the tradeoff: suspending inactive tabs saves the most RAM but means reactivation re-runs page JS from the restored state; keeping the foreground tab live costs one web process worth of RAM but preserves perceived instant reopen. This balance is the intended design.

---

## 4. Browsing scope: lightweight tabs

- Support a small set of tabs (default soft cap, e.g. up to ~8; make it a constant). Only the foreground tab is live per section 3, plus any tabs the user marked keep-alive (§15).
- Minimal tab UI: a slim tab strip that is part of the hover/focus-revealed chrome (see section 5). New tab, close tab, and switch tab via both UI and keyboard (`⌘T`, `⌘W`, `⌘⇧]`/`⌘⇧[` or `⌃Tab`). Right-clicking a tab offers **Keep Running in Background** (§15); marked tabs show a small badge.
- Each tab persists: URL, title/favicon (favicon optional and cheap), the keep-alive flag, and serialized `interactionState` for suspension/restore (`interactionState` is memory-only, never written to disk).

---

## 5. UI / navigation chrome

**Chromeless by default, revealed on hover/focus.** Maximize content area; show controls only when the user moves the pointer to the top edge, focuses the address field, or presses a reveal hotkey. Controls to include:

- **Address/URL bar** that doubles as **search**: if the input parses as a URL (has a scheme, or looks like `host.tld[/path]`), navigate to it; otherwise treat it as a query and send it to a configurable search engine (default Google; store the template as a constant like `https://www.google.com/search?q=%@`). Handle `about:blank`, `localhost`, and bare IPs reasonably.
- **Back / Forward / Reload** buttons, also bound to keyboard (`⌘[`, `⌘]`, `⌘R`). These may be keyboard-only-visible is acceptable, but include the buttons in the revealed chrome.
- A **tear-off / re-dock** control, a **tab strip**, and a small **menu** (gear or `•••`) exposing the toggles in section 7.
- Respect **Dark Mode / system appearance** automatically (AppKit does this if you avoid hardcoded colors; use semantic `NSColor`s like `.windowBackgroundColor`, `.labelColor`). Provide a compact, tight visual density suited to a small window. Support `effectiveAppearance` changes live.

Keep the chrome lightweight — no heavyweight animations or timers that would keep the CPU/GPU awake.

---

## 6. Global hotkey

- Register a **system-wide global hotkey** (default `⌘⌥B`, a constant in `Config`) that shows/hides the browser from any app.
- Implement with a modern approach: prefer a small, dependency-free `CGEvent`/`NSEvent.addGlobalMonitorForEvents` + Carbon `RegisterEventHotKey` shim, or an equivalently lightweight hotkey registration. If you use Carbon `RegisterEventHotKey`, isolate it in one small file with clear comments; do not pull in large third-party dependencies.
- The hotkey should toggle whichever mode is currently active (popover or floating window): if hidden, show and focus the address bar; if visible, hide.

---

## 7. Floating-window behaviors — all individually user-toggleable

When in floating mode, provide a settings menu where **each** of the following is an independent on/off toggle (persist each setting, see section 8):

1. **Always on top** — set `window.level` to `.floating` when on; `.normal` when off.
2. **Remember size & position** — persist frame on move/resize and restore on next open. Use `setFrameAutosaveName` or manual frame persistence in `UserDefaults`.
3. **Snap to screen edges / corners** — while dragging or on a snap command, snap the window to the nearest screen edge/corner within a threshold; respect the visible frame (menu bar / notch / Dock insets).
4. **Adjustable opacity** — a slider (e.g. 40%–100%) controlling `window.alphaValue`; clamp the minimum so the window never becomes un-grabbable.

All four default to **off** except "remember size & position", which is reasonable to default **on**. Document the defaults.

### 7.1 General settings (in the same `•••` menu)

These are not tied to floating mode and are always available:

- **Private Mode** (see §8).
- **Open at Login** — registers/unregisters the app as a login item (§14).
- **Background Tabs Limit** — a 1–8 submenu (default 3) that caps keep-alive tabs (§15). It must carry a visible note that every background tab keeps its own web process running, so RAM use grows with the number.
- **Search Engine** — Google (default), DuckDuckGo, Bing.
- Read-only lines: current app resident memory and `Live web views: N · Tabs: M`, evaluated only when the menu opens.
- **Quit**.

---

## 8. Persistence & privacy — user toggle

- Provide a **Private mode toggle**. Default = **persistent**.
  - **Persistent:** use a persistent `WKWebsiteDataStore` (`.default()`), so cookies/logins/localStorage survive launches.
  - **Private:** use `WKWebsiteDataStore.nonPersistent()` — nothing written to disk, cleared on exit, logged out next launch.
- Switching modes should cleanly swap the data store for new web views and make the current state clear to the user (e.g. an indicator in the chrome). It's acceptable that toggling private mode starts a fresh web view/session rather than migrating state.
- Persist **app settings** (the section 7 toggles, chosen search engine, background-tabs limit, hotkey, tab list for restore including each tab's keep-alive flag) in `UserDefaults`. Do not persist page content in private mode; in private mode no tab list or keep-alive flag is written, and the persistent list is left intact for when the user leaves private mode. The window mode is deliberately **not** persisted (always launch in popover mode).
- Switching private mode releases every live web view, including kept-alive background ones, because they belong to the old data store.

---

## 9. Architecture & file layout

Produce a clean, documented structure. Suggested files (adapt as needed, but keep concerns separated):

- `AppDelegate.swift` — app lifecycle, `NSStatusItem` setup, owns the mode coordinator.
- `StatusItemController.swift` — menu bar icon, click handling, popover presentation.
- `BrowserModeCoordinator.swift` — switches between popover and floating window; owns the shared content view controller so content moves between hosts without rebuilding the web stack.
- `BrowserContentViewController.swift` — hosts the tab strip + chrome + current `WKWebView` container; the single reusable content unit moved between popover and window.
- `TabModel.swift` / `TabManager.swift` — tab data model, suspension/restore logic, soft cap, keep-alive parking (§15), and enforcement of the live-web-view rules.
- `TabStripView.swift` — slim tab strip, keep-alive badge and per-tab context menu.
- `WebViewFactory.swift` — builds minimal `WKWebViewConfiguration` (no `WKProcessPool`), data store selection (persistent vs private), `URLCache` sizing.
- `WebNavigationHandler.swift` — the single shared navigation/UI/download delegate (in-app navigation rules, JS dialogs, error filtering). Only the on-screen web view may drive the UI.
- `AddressBarController.swift` — URL-vs-search parsing, navigation.
- `FloatingWindow.swift` (plain `NSWindow` subclass, **not** `NSPanel`) — edge/corner resizing via `sendEvent`, min size, always-on-top, snapping, opacity, frame persistence.
- `GlobalHotKey.swift` — hotkey registration shim.
- `LoginItem.swift` — `SMAppService.mainApp` wrapper for Open at Login (§14).
- `Settings.swift` — `Config` constants plus `UserDefaults`-backed settings with typed accessors and defaults.
- `MemoryReporter.swift` — optional resident-size reporting.
- `Package.swift`, `Scripts/build-app.sh`, `Scripts/install-app.sh`, `Scripts/make-icon.swift`, `AppIcon.icon`, `AppIcon.icns` — command-line build, install and icon tooling (§14).
- `Info.plist` — `LSUIElement = YES` (menu bar app, no Dock icon / no main menu window), app name, versions.
- Entitlements — only what's needed (outgoing network is default for a non-sandboxed app; include `com.apple.security.network.client` if you choose to sandbox, otherwise none).

State clearly in comments where the live-web-view rules are enforced (`TabManager`: one foreground web view created only in `materialize`, background ones only for keep-alive tabs, all releases through `suspendForeground`/`destroy`).

---

## 10. Behavior details & edge cases to handle

- `LSUIElement`: app has no Dock icon and no standard menu bar app menu; all interaction is via the status item, popover, floating window, and global hotkey.
- Reopening the popover must reuse the existing content view controller (and thus the live foreground web view) — do not rebuild it each open.
- Tearing off must move the **same** content view controller from the popover into the floating window (and back) without reloading the live tab.
- **Keep ALL http/https navigation inside the app (critical).** Links must never escape to Safari or to an installed app (e.g. clicking a YouTube result in Google was opening the YouTube app / Safari via a macOS Universal Link). Required handling:
  - Use the modern 3-argument `decidePolicyFor navigationAction:preferences:decisionHandler:`.
  - For a **user-clicked link** (`navigationAction.navigationType == .linkActivated`) OR any navigation with **no target frame** (`target="_blank"`), `cancel` the action and re-issue it as a **programmatic** `webView.load(URLRequest(url:))`. A programmatic load is NOT treated as a Universal Link, so it stays in the web view (this is the key trick that stopped the jump to the YouTube app).
  - In `createWebViewWith` (WKUIDelegate) never create a separate OS window: load the URL in the current web view and return `nil`.
  - Also inject a `WKUserScript` (at document start, all frames) that forces every `<a target>` to `_self` and routes `window.open` through normal navigation, as a belt-and-suspenders for JS-driven clicks (e.g. Google results).
  - Allow only true external schemes (`mailto:`, `tel:`, `facetime:`, `sms:`) to hand off to the system.
- Handle TLS/errors gracefully with a simple inline error state and a retry.
- Keep timers, observers, and KVO minimal and always torn down on dealloc to avoid leaks that grow RAM over time.
- Respect reduced-motion and appearance changes.
- No telemetry, no network calls except user navigation and the chosen search engine.

---

## 11. Non-goals (explicitly out of scope for v1)

Browser extensions, sync, downloads manager UI beyond basic save, reader mode, history/bookmarks UI (search-in-address-bar only), multiple windows beyond one floating window at a time, PDF viewer customization, and ad/content blocking (may note as a future addition but do not implement).

---

## 12. Deliverables & acceptance

1. A complete Xcode project that **builds and runs** on the latest macOS with no third-party package dependencies.
2. Menu bar icon appears; clicking opens a resizable popover browser; a tear-off produces a resizable, movable floating window; re-dock returns it.
3. Address bar navigates URLs and searches queries; back/forward/reload work by button and keyboard.
4. Lightweight tabs with inactive-tab suspension; verify only one on-screen live `WKWebView` exists at a time, plus one per tab marked keep-alive (note how to verify in Activity Monitor / Web Content processes).
5. Global hotkey toggles visibility from any app.
6. All four floating-window behaviors toggle independently and persist; private/persistent toggle works.
7. Chromeless-by-default UI reveals controls on hover/focus; respects Dark Mode.
8. A short **"How to build & run"** and a **"Memory notes"** section explaining each memory decision and the measured/expected idle RAM.

Prioritize a small, clean, low-RAM implementation over feature completeness. When a tradeoff arises, choose the lower-memory option and note it in a comment.

---

## 13. Implementation refinements (explicit, user-requested)

These are concrete requirements gathered during implementation. Treat them as part of the acceptance criteria.

### 13.1 Search engine
- Default search engine is **Google**. Store the template as a constant: `https://www.google.com/search?q=%@` (replace `%@` with the percent-encoded query). Keep it a single configurable constant.

### 13.2 Launch behavior
- On launch show **only the menu bar icon** — no window, no blank/"frame" flash, and do **not** create the foreground `WKWebView` yet. Restore tab metadata only; create the foreground web view lazily the first time the user opens the browser. The one exception: tabs the user marked keep-alive (§15) are started off screen at launch, so they run without the popover being opened.
- The app must **always launch in popover mode**, even if the user was in floating mode (or had pinned a window) last session. Floating is never persisted as the default.

### 13.3 Menu bar icon click / returning to popover
- Clicking the menu bar icon toggles visibility respecting the current mode, and **always provides a way back to the popover**. If a floating window is open, clicking the icon re-docks the content back into the anchored popover (previously it only hid the window with no way back).
- Switching modes must never leave an empty/black "ghost" window: the single shared content view controller is moved between popover and floating window; whichever host is not currently showing it must relinquish it cleanly.

### 13.4 Keyboard shortcuts in text fields and web content
- Because an `LSUIElement` (accessory) app has no menu bar by default, standard editing shortcuts don't reach the first responder. Install a minimal **main menu** at launch (`NSApp.mainMenu`) with:
  - an application menu containing **Quit** (`⌘Q`), and
  - an **Edit** menu wiring the standard responder-chain selectors: **Undo** (`⌘Z`), **Redo** (`⇧⌘Z`), **Cut** (`⌘X`), **Copy** (`⌘C`), **Paste** (`⌘V`), **Select All** (`⌘A`).
  - a **Browser** menu targeting the mode coordinator explicitly (so it works regardless of first responder): New Tab `⌘T`, Close Tab `⌘W`, Next/Previous Tab `⌘⇧]`/`⌘⇧[` and `⌃Tab`/`⌃⇧Tab`, Back `⌘[`, Forward `⌘]`, Reload `⌘R`, Open Address Bar `⌘L`, Tear Off / Re-dock `⌘⇧D`, and Keep Tab Running in Background `⌘⇧K`.
- This makes `⌘A`/`⌘C`/`⌘V`/etc. work in the address field and inside web pages. The menu bar stays effectively hidden for an accessory app, but its key equivalents drive the first responder.

### 13.5 Navigation-bar reveal delay
- The chromeless nav bar reveals when the pointer reaches the top edge, but only after a short **delay (~0.45s)** so it doesn't flash open on quick passes. Cancel the pending reveal if the pointer leaves the top zone before the delay elapses. Focusing the address bar via hotkey still reveals it immediately.

### 13.6 Pin / "keep on top" button
- Add a visible **pin button** in the nav bar (next to the mode and menu buttons, i.e. beside Private) that toggles **always-on-top** for the floating window. Reflect state with a filled/accent icon when active. If pressed while in popover mode, tear off into a floating window and pin it.
- Always-on-top is implemented via `window.level = .floating` (vs `.normal`).

### 13.7 YouTube / Universal Links (see §10)
- Clicking a YouTube link from Google search must open **inside the app**, not in Safari or the YouTube app. Implemented via the cancel-and-reload-programmatically technique and the `window.open`/`target` user script described in §10.
- Set a desktop-Safari `customUserAgent` so sites (e.g. YouTube) serve the normal desktop experience, and ignore benign `WebKitErrorDomain` codes (101/102/204) so harmless redirects don't paint an error page over a page that is actually loading.

### 13.8 Acceptance additions
- Launch = icon only (no blank window); first open loads the Google home page lazily.
- `⌘A`/copy/paste/select-all work in the address field and web content.
- Nav bar appears after a short delay at the top edge, not instantly.
- Pin button toggles always-on-top and is visible next to the other nav controls.
- Floating window resizes from all four edges and corners (per §5).
- Clicking a Google → YouTube result stays in the app.

---

## 14. Packaging, app icon & Open at Login

### 14.1 Build and install without a full Xcode workflow
- The project builds two ways from the same sources: the Xcode project (`PerchBrowser.xcodeproj`) and SwiftPM (`Package.swift`, macOS 15, `swift build --disable-sandbox` is only needed inside restricted environments).
- `Scripts/build-app.sh` builds with SwiftPM and assembles `build/PerchBrowser.app` (Info.plist variable substitution, ad-hoc code signing with the entitlements). Keep SwiftPM's scratch directory outside iCloud-synced folders (default `~/Library/Caches/PerchBrowser-build`); a build database inside Documents/iCloud gets corrupted.
- `Scripts/install-app.sh` builds in release, quits a running copy, copies the app to `/Applications` and opens it. The app is a normal installable app (Launchpad/Spotlight) that still has `LSUIElement = YES`, so it shows no Dock icon.

### 14.2 App icon (customizable)
- Ship a layered **Icon Composer** icon, `AppIcon.icon` (blue background, white globe glyph). It is editable in Icon Composer and supports macOS's Default / Dark / Clear / Tinted icon styles, like the system's own icons.
- Also ship a flat `AppIcon.icns` fallback, written directly by `Scripts/make-icon.swift` (a plain PNG-in-ICNS container; no `iconutil` needed). `build-app.sh` compiles the `.icon` with `actool` when Xcode is available and otherwise uses the flat icon. `Info.plist` sets both `CFBundleIconFile` and `CFBundleIconName` to `AppIcon`.
- The Xcode target includes `AppIcon.icon` as a resource; do not also keep an empty `AppIcon.appiconset` (name clash).

### 14.3 Open at Login
- An **Open at Login** checkbox in the `•••` menu registers/unregisters `SMAppService.mainApp`. The checkmark always reflects the real system state (System Settings → General → Login Items).
- It works only from `/Applications`; otherwise show an alert asking the user to install first. If macOS reports `.requiresApproval`, show an alert that opens the Login Items settings pane.
- While these alerts are on screen the transient popover must not auto-dismiss.

---

## 15. Keep-running-in-background tabs (deliberate exception to §3)

The default design keeps one live web view. Some pages (chats, dashboards, music, long downloads) must keep running while the user looks at something else, so the user can opt specific tabs in.

### 15.1 Behavior
- **Marking:** right-click a tab → **Keep Running in Background** (checkmark when on), or `⌘⇧K` for the current tab. Marked tabs show a small circular-arrows badge in the tab strip. Marking a tab that is not on screen starts it immediately, off screen.
- **Staying alive:** a marked tab keeps its `WKWebView` (and web process) when the user switches tabs, when the popover closes, and past the idle-suspend interval. It is **parked** (removed from the UI, kept referenced by the tab manager), not unloaded, and switching back re-attaches the same web view with nothing reloaded.
- **Unmarking** a parked tab saves its `interactionState` and releases its web view like any suspended tab. Closing a tab, or toggling private mode, releases its web view for good.
- **Relaunch:** only the flag persists. Marked tabs are started off screen at launch (§13.2).

### 15.2 Limit and RAM
- Each kept-alive tab is a whole extra web process that never sleeps, so the number is capped. Default **3**, user-adjustable from **1 to 8** in `•••` → **Background Tabs Limit** (`Settings.maxKeptAliveTabs`; default constant `Config.defaultMaxKeptAliveTabs`).
- The submenu must state that RAM use grows with this number, and show "In use: N of M".
- Lowering the limit below the number of tabs already marked does **not** stop them; it only blocks marking more. Hitting the limit shows an alert explaining how to unmark a tab or raise the limit.

### 15.3 Off-screen safety
- Only the on-screen web view may drive the UI. For a parked web view, navigation errors and "did start" events are ignored, and JS dialogs are answered without UI (`alert` → dismissed, `confirm` → false, `prompt` → nil, file picker → cancelled) so nothing pops up over the visible tab.
- Parked web views keep the same navigation delegate, so in-app link rules (§10) still apply to them.

### 15.4 Known limits
- WebKit throttles timers and animation for web views that are not in a window, so heavy page JS can run slower off screen. Verify with the actual pages the user cares about.
- Web processes do not survive quitting the app; they are recreated at the next launch.

### 15.5 Acceptance additions
- Mark a tab, switch to another, wait: the marked page keeps updating and is unchanged when reselected.
- Activity Monitor shows one extra `WebContent` process per marked tab.
- Raising/lowering **Background Tabs Limit** persists across launches; trying to mark one tab past the limit shows the alert.
- With a marked tab selected, hiding the popover past the idle interval does not produce a "tap to reload" state.
