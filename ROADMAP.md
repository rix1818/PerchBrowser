# PerchBrowser Roadmap

This roadmap compares PerchBrowser with *What a Modern Web Browser Should Have* (privacy, performance,
tab ergonomics, built-in tools, AI). The decisions below come from a design interview held on 2026-12-29.
PerchBrowser stays a small, low-memory menu bar browser built on the system `WKWebView`.

## Ground rules

- **Who uses it:** media (YouTube, music), web apps kept running, developer work, reading, and use as a secondary browser.
- **Distribution:** GitHub releases. There is no Developer ID yet, so builds are ad-hoc signed and the README
  explains the first-launch *right-click → Open* step.
- **Every feature can be turned off.** Each feature has a switch in the Settings window. Next to it, Settings
  shows the documented memory cost (while idle, while active, on disk), plus a **Measure** button that records
  the app's footprint before and after toggling.
- **Settings:** a new SwiftUI Settings window (⌘,), loaded only when opened. The `•••` menu keeps only quick toggles.
- **Network:** the app makes its own requests (e.g. blocklist updates) only when the user opts in.
- **Delivery:** one phase at a time, each on its own branch with a pull request, tests, a version bump and a
  README update.

## Phases

### Phase 1: Foundation (v1.3)
- [x] SwiftUI Settings window (⌘,), built only when opened, with a Measure button and cost notes. (Simplified: the
      cost notes are in the Settings view, not a generic feature registry yet.)
- [x] Idle-suspend presets: 2, 5, 10 or 30 minutes, or never (default 10).
- [x] Manual battery-saver switch: caps the idle timeout at 2 minutes, releases background tabs (they keep their
      mark) and pauses media when the browser is hidden.
- [x] Up to 16 tabs, with a scrolling tab strip (tabs keep at least 72 pt each).
- [x] Find in page (⌘F, ⌘G, ⇧⌘G, Esc).
- [x] Page zoom (⌘= / ⌘− / ⌘0), remembered per site (not stored in private mode).
- [x] Save page as PDF (⇧⌘S) and print (⌘P).
- [x] Safari Web Inspector for pages (`isInspectable`).

### Phase 2: Privacy (v1.4)
- [x] Content blocking with `WKContentRuleList`, using EasyList (ads), EasyPrivacy (trackers) and EasyList Cookie
      (cookie banners). Each category can be switched on or off. (Lists are bundled; optional updates are in Settings ▸ Filter lists.)
- [x] A converter from Adblock Plus filter syntax to WebKit's JSON format, written in Swift (`ABPConverter.swift`).
      Deviation: it runs at launch on the bundled lists, not at build time; the compiled rules are cached by WebKit.
      Lists are split into 50,000-rule chunks. Filters WebKit cannot express exactly (scriptlets, `$popup`,
      `$redirect`, `:has-text`, `{n,m}` repetition, alternation) are skipped, never approximated.
      [x] Opt-in updates from the upstream list sites (`BlocklistUpdater.swift`). Off by default. When on: checked at
          launch at most once a week, and on "Update now". Each download must start with `[Adblock Plus` and be
          1 KB to 20 MB before it replaces the bundled copy. Downloads are stored in Application Support, named by
          their content, so a new version compiles fresh. Turning it off returns to the bundled lists.
          Not done: signature checks (upstream publishes none), and a timer that runs while the app is open.
- [ ] Cookie banners: hidden with CSS (done, via the EasyList Cookie List). Automatic "Reject all" (`CookieConsent.swift`,
      on by default, Settings ▸ Privacy): done for OneTrust, Cookiebot and Didomi by selector, and for other tools by a
      visible "Reject all" button inside a consent-like container. Usercentrics: the deny button is searched in its
      open shadow root, which is also watched for late banners. Quantcast ("Disagree") and TrustArc ("Continue without
      accepting") use the label rule inside their containers. Covered by fixture tests only. Live check: the current Usercentrics markup (`aside#usercentrics-cmp-ui`, deny button `.uc-deny-button`) and
      TrustArc's "Reject Optional" (`#truste-consent-required`) were missing and are now covered, with fixtures copied
      from those pages. TrustArc's preferences dialog (ibm.com: "More options", then "Accept required") is covered too. Still open: a live check of Quantcast, and closed shadow roots, which stay out of reach.
- [x] Per site: turn blocking off for a site (remembered, applies to its subdomains), from the ••• menu.
- [-] Per site: a count of blocked items in the toolbar, and a list of what was blocked on the page. Dropped: WebKit
      content blockers expose no statistics and page scripts cannot see blocked requests. An estimate from the page's
      markup was considered and rejected (approximate, and it needs a URL index in memory).
- [x] HTTPS-only mode: upgrade `http://` to HTTPS; if HTTPS fails, show a warning page with **Continue with HTTP**.
      `localhost` and IP addresses are exempt. The Continue choice lasts until the app quits.
- [x] Attribution and license notices for the lists (GPLv3 / CC BY-SA): `PerchBrowser/Blocklists/NOTICE.txt`.

### Phase 3: History and navigation (v1.5)
- [x] Local history in SQLite with full-text search (FTS5), using the system `libsqlite3` with no extra
      dependency (`HistoryStore.swift`). Never recorded in Private Mode, the HTTPS warning page, or popups.
      One store shared by all profiles; private tabs never record.
- [x] Clear history (••• menu, with confirmation), and a retention setting: 30 days (default is 90), 90 days, forever,
      or no history. "No history" also deletes what is stored.
- [x] Favorites list in the ••• menu (add or remove the current page, open or remove any favorite). Adding is off in
      Private Mode. Stored in `UserDefaults` (`Favorites.swift`), up to 200 entries.
- [x] Address bar suggestions from open tabs, favorites and history, as you type (↑/↓, Return opens, Esc closes the
      list first). Uses the same ranking as ⌘K (`AddressSuggestions.swift`, `AddressBarController.suggestions`).
- [x] ⌘K quick switcher with fuzzy search over open tabs, favorites and the 500 most recent history pages
      (`QuickSwitcher.swift`, `FuzzyMatch.swift`).

### Phase 4: Media, reading and developer tools (v1.6)
- [x] What happens to playing media when the browser is hidden, chosen per site (default: keep playing). The idle
      timer does not suspend a tab while its page plays media; "Pause Media When Hidden" (••• menu) pauses on hide.
      Battery saver still pauses everywhere (`MediaControls.swift`).
- [x] Picture-in-picture (••• menu and ⌘⇧P) for the playing video. Not yet verified in the running app: WebKit may
      refuse PiP without a user gesture, and the error is shown if so.
- [x] Reader mode using bundled Readability.js (Apache-2.0), with font and size options (••• ▸ Reader Mode, ⌘⇧R; `ReaderMode.swift`).
      Article HTML is sanitized, the reader view runs no JavaScript, and its Content-Security-Policy blocks scripts. Find in page
      still searches the page underneath, not the article. Not yet verified on live sites.
- [x] Screenshots of the visible area or the full page, to the clipboard or a file (••• ▸ Screenshot; `PageScreenshot.swift`).
      The whole page uses the same capture as Save as PDF.
- [x] Custom CSS and JS per site: ••• ▸ Custom CSS & JavaScript for <host>… (`SiteStyles.swift`, `SiteStyleEditor.swift`).
      Keyed by exact host. CSS is injected at document start, JavaScript at document end, main frame only. Saving
      reloads the page.

### Phase 5: Per-tab profiles (v1.7)
- [x] Profiles (e.g. Work, Personal) backed by `WKWebsiteDataStore(forIdentifier:)`. Each tab picks a profile from the
      profile button or ••• ▸ New Tab in Profile. Up to 5 named profiles, renamed or deleted in Settings
      (`Profiles.swift`). Changing a tab's profile reloads its address with a fresh history.
- [x] "Private" is a profile any tab can use, with a non-persistent store erased when its last tab closes (⌘⇧N).
      It replaces the app-wide private switch; an old switch that was on opens one private tab, once. Private tabs
      are never saved, and their site exceptions last only for the session.
- [x] Settings shows each profile's open tabs and memory cost (a profile in use may add a WebKit networking process,
      roughly 10–30 MB, an estimate).

### Phase 6: AI, opt-in (v1.8)
- [ ] Engines: on-device Apple Foundation Models (macOS 26+ with Apple Intelligence; hidden on older systems),
      or optionally the cloud with the user's own key (Gemini, Anthropic, or any OpenAI-compatible endpoint,
      which also covers Ollama and LM Studio). Keys are stored in the Keychain.
- [ ] Answers appear in a dismissible panel that slides up over the bottom of the page.
- [ ] Features: summarize the page, ask questions about it, explain selected text, search history in plain
      language, and suggest which tabs to close or keep running.
- [ ] Guardrails: a master switch, off by default (when off, no AI interface at all); runs only when the user
      clicks; never available in private tabs; for cloud models, shows the exact text before sending it.
- [ ] Long pages are summarized in chunks, because the on-device model's context window is small.

## Not planned

| Feature | Reason |
|---|---|
| Vertical tabs, workspaces, split view | No room in a 440-point popover. |
| Browser extensions | `WKWebView` cannot run them. |
| Anti-fingerprinting (canvas/WebGL/font noise) | `WKWebView` doesn't expose the controls for it. |
| Passkeys / WebAuthn | Third-party browsers need an Apple-approved entitlement. System-wide password manager autofill still works. |
| Cross-device sync | Needs servers and a mobile app. |
| DNS over HTTPS | A macOS system setting, not something the app controls. |
| Actions on pages (agents) | Not chosen in the interview. |
| Switching to an already-open tab instead of opening a duplicate | Not chosen in the interview. |
| Safari/Chrome bookmark import, favorites tiles on new tabs | Not chosen in the interview. |
| Automatic battery saver on Low Power Mode | A manual switch was chosen instead. |

Already provided by WebKit or macOS: process sandboxing and site isolation, per-site partitioning of third-party
cookies (Intelligent Tracking Prevention), WebAssembly, WebGPU, hardware AV1/HEVC decoding, throttling of
background timers, and security patches delivered with macOS updates.

## Risks and concerns

- **In-app list conversion** is the riskiest part: Adblock Plus syntax is large. It needs heavy tests, shared with
  the build-time conversion. Recompiling the lists costs a few seconds of CPU per update.
- **Automatic "Reject all"** needs a script for each consent tool, and those scripts need upkeep as the tools change.
- **On-device AI** needs macOS 26+ with Apple Intelligence; the app keeps supporting macOS 15. The small context
  window means long pages are processed in chunks.
- **Profiles** may each add a WebKit networking process; the cost is shown in Settings.
- **No notarization yet:** first launch needs *right-click → Open*.
