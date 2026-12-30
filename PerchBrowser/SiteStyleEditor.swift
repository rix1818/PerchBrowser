import AppKit
import SwiftUI

/// Owns the custom CSS and JavaScript editor. Built on each open and released when it closes.
final class SiteStyleWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    /// Opens the editor for `host`. `onSave` gets the style when the user saves; the window closes first.
    func show(host: String, onSave: @escaping (SiteStyle) -> Void) {
        window?.close()
        let initial = SiteStyleStore.shared.style(forHost: host) ?? SiteStyle(css: "", js: "")
        let view = SiteStyleEditorView(
            host: host,
            initial: initial,
            onSave: { [weak self] style in
                self?.window?.close()
                onSave(style)
            },
            onCancel: { [weak self] in self?.window?.close() }
        )
        let hosting = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: hosting)
        w.title = "Custom CSS & JavaScript: \(host)"
        w.styleMask = [.titled, .closable, .resizable]
        w.setContentSize(NSSize(width: 560, height: 540))
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Deferred, and only for this window: a quick reopen may already have replaced `window`.
        guard let closing = notification.object as? NSWindow else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window === closing else { return }
            closing.contentViewController = nil
            self.window = nil
        }
    }
}

struct SiteStyleEditorView: View {
    let host: String
    let onSave: (SiteStyle) -> Void
    let onCancel: () -> Void

    @State private var css: String
    @State private var js: String

    init(host: String, initial: SiteStyle, onSave: @escaping (SiteStyle) -> Void, onCancel: @escaping () -> Void) {
        self.host = host
        self.onSave = onSave
        self.onCancel = onCancel
        _css = State(initialValue: initial.css)
        _js = State(initialValue: initial.js)
    }

    private var style: SiteStyle { SiteStyle(css: css, js: js) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Applies to \(host) only, not to its subdomains. Saving reloads the page.")
                .font(.callout)
                .foregroundStyle(.secondary)

            editor(title: "CSS", text: $css,
                   caption: "Added to the page when it starts loading.")
            editor(title: "JavaScript", text: $js,
                   caption: "Runs once the page has loaded. It has the same access as the page, so only add code you trust.")

            if !style.isWithinLimits {
                Text("Each part must be \(SiteStyle.maxLength) characters or fewer.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Clear") {
                    css = ""
                    js = ""
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save & Reload") { onSave(style) }
                    .disabled(!style.isWithinLimits)
            }
        }
        .padding(16)
        .frame(minWidth: 480, minHeight: 420)
    }

    private func editor(title: String, text: Binding<String>, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            CodeEditor(text: text)
                .frame(minHeight: 150)
                .border(Color.secondary.opacity(0.4), width: 1)
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Plain-text monospaced editor with smart quotes, smart dashes, and autocorrect turned off so CSS and JavaScript
/// stay valid when typed directly.
private struct CodeEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        if let tv = scroll.documentView as? NSTextView {
            tv.delegate = context.coordinator
            tv.isRichText = false
            tv.allowsUndo = true
            tv.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            tv.isAutomaticQuoteSubstitutionEnabled = false
            tv.isAutomaticDashSubstitutionEnabled = false
            tv.isAutomaticTextReplacementEnabled = false
            tv.isAutomaticSpellingCorrectionEnabled = false
            tv.isContinuousSpellCheckingEnabled = false
            tv.isGrammarCheckingEnabled = false
            tv.string = text
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView, tv.string != text else { return }
        tv.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding var text: String
        init(text: Binding<String>) { _text = text }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            text = tv.string
        }
    }
}
