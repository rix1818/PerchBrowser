import AppKit
import WebKit

/// Reader mode: pulls the main article out of the current page with Mozilla's Readability.js (bundled, Apache-2.0)
/// and shows it in an overlay above the page.
///
/// The extraction runs in an isolated content world, so the page's scripts cannot see or change it. The article HTML is
/// sanitized before it is shown (no scripts, frames, forms, event handlers, inline styles, or `javascript:` URLs). The
/// overlay's web view runs no JavaScript, has no persistent storage, and sends link clicks to a new tab.
enum ReaderMode {
    enum Font: String {
        case serif, sans
    }

    static let sizeRange = 14...28
    static let sizeStep = 2
    static let defaultSize = 18

    static func clampedSize(_ size: Int) -> Int {
        min(max(size, sizeRange.lowerBound), sizeRange.upperBound)
    }

    struct Article: Equatable {
        let title: String
        let byline: String?
        let siteName: String?
        /// The sanitized article body, as HTML.
        let html: String
    }

    /// The bundled Readability.js source, or nil if the resource is missing from the app.
    static let bundledSource: String? = {
        guard let url = Bundle.main.url(forResource: "Readability", withExtension: "js") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }()

    /// Extracts the article from the page in `webView`. The completion runs on the main queue. It gets nil when no
    /// article was found, or when `source` is nil.
    static func extract(from webView: WKWebView, source: String?, completion: @escaping (Article?) -> Void) {
        guard let source else {
            completion(nil)
            return
        }
        webView.callAsyncJavaScript(extractionBody(source: source), arguments: [:], in: nil, in: .defaultClient) { result in
            guard let dict = try? result.get() as? [String: Any], let html = dict["html"] as? String,
                  !html.isEmpty else {
                completion(nil)
                return
            }
            completion(Article(title: dict["title"] as? String ?? "",
                               byline: nonEmpty(dict["byline"] as? String),
                               siteName: nonEmpty(dict["siteName"] as? String),
                               html: html))
        }
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// The async function body that runs Readability on a copy of the page and sanitizes the result.
    private static func extractionBody(source: String) -> String {
        """
        var Readability = (function () {
          var module = { exports: {} };
        \(source)
          return module.exports;
        })();
        var article = new Readability(document.cloneNode(true)).parse();
        if (!article || !article.content || !article.textContent) { return null; }

        // Parse into an inert template, so nothing in the article runs or loads while it is cleaned.
        var template = document.createElement('template');
        template.innerHTML = article.content;
        var root = template.content;
        var DROP = 'script,style,iframe,frame,frameset,object,embed,applet,form,input,button,select,textarea,' +
                   'link,meta,base,noscript,video,audio,canvas,svg';
        var dropped = root.querySelectorAll(DROP);
        for (var i = 0; i < dropped.length; i++) { dropped[i].remove(); }
        var elements = root.querySelectorAll('*');
        for (var j = 0; j < elements.length; j++) {
          var el = elements[j];
          var attributes = Array.prototype.slice.call(el.attributes);
          for (var k = 0; k < attributes.length; k++) {
            var name = attributes[k].name.toLowerCase();
            var value = attributes[k].value;
            if (name.indexOf('on') === 0 || name === 'style' || /^\\s*(javascript|vbscript):/i.test(value)) {
              el.removeAttribute(attributes[k].name);
            }
          }
        }

        return {
          title: article.title || '',
          byline: article.byline || '',
          siteName: article.siteName || '',
          html: template.innerHTML
        };
        """
    }

    /// The reader page for `article`. It has a Content-Security-Policy that allows only images and inline styles, so
    /// it cannot run script even if the sanitizer missed something.
    static func page(for article: Article, font: Font, size: Int) -> String {
        let family = font == .serif
            ? "Charter, Georgia, 'Times New Roman', serif"
            : "-apple-system, system-ui, 'Helvetica Neue', sans-serif"
        let px = clampedSize(size)
        let byline = [article.byline, article.siteName].compactMap { $0 }.joined(separator: " · ")
        let bylineHTML = byline.isEmpty ? "" : "<p class=\"byline\">\(escape(byline))</p>"
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src * data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(article.title))</title>
        <style>
          :root { color-scheme: light dark; }
          body { margin: 0; background: Canvas; color: CanvasText; font-family: \(family);
                 font-size: \(px)px; line-height: 1.6; }
          article { max-width: 38em; margin: 0 auto; padding: 28px 24px 64px; }
          h1 { font-size: 1.7em; line-height: 1.25; margin: 0 0 0.4em; }
          .byline { color: GrayText; font-size: 0.85em; margin: 0 0 1.5em; }
          img, picture, figure { max-width: 100%; height: auto; }
          figure { margin: 1em 0; }
          a { color: LinkText; }
          pre, table { display: block; max-width: 100%; overflow-x: auto; }
          blockquote { margin-left: 0; padding-left: 1em; border-left: 3px solid GrayText; }
        </style>
        </head>
        <body>
        <article>
        <h1>\(escape(article.title))</h1>
        \(bylineHTML)
        \(article.html)
        </article>
        </body>
        </html>
        """
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// The reader overlay: a bar with font, size and close controls above a script-free web view that shows the article.
final class ReaderOverlayView: NSView, WKNavigationDelegate {
    /// Called when the user clicks "Done" or presses Esc.
    var onClose: (() -> Void)?
    /// Called with an http or https link the user clicked. The overlay has already closed its own navigation.
    var onOpenLink: ((URL) -> Void)?

    private let article: ReaderMode.Article
    private var font: ReaderMode.Font
    private var size: Int
    private let webView: WKWebView
    private let fontControl = NSSegmentedControl(labels: ["Serif", "Sans"], trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let smallerButton = NSButton(title: "A−", target: nil, action: nil)
    private let largerButton = NSButton(title: "A+", target: nil, action: nil)

    init(article: ReaderMode.Article, font: ReaderMode.Font, size: Int) {
        self.article = article
        self.font = font
        self.size = ReaderMode.clampedSize(size)

        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: config)
        super.init(frame: .zero)
        wantsLayer = true

        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false

        fontControl.segmentStyle = .rounded
        fontControl.selectedSegment = font == .sans ? 1 : 0
        fontControl.target = self
        fontControl.action = #selector(fontChanged)
        fontControl.setToolTip("Text font", forSegment: 0)

        smallerButton.bezelStyle = .rounded
        smallerButton.target = self
        smallerButton.action = #selector(makeSmaller)
        smallerButton.setAccessibilityLabel("Smaller text")
        largerButton.bezelStyle = .rounded
        largerButton.target = self
        largerButton.action = #selector(makeLarger)
        largerButton.setAccessibilityLabel("Larger text")

        let done = NSButton(title: "Done", target: self, action: #selector(closeOverlay))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\u{1b}"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bar = NSStackView(views: [fontControl, smallerButton, largerButton, spacer, done])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        bar.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        addSubview(bar)
        addSubview(separator)
        addSubview(webView)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: bar.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateSizeButtons()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    /// Stops any in-flight image fetches before the overlay is removed.
    func stopLoading() {
        webView.stopLoading()
    }

    required init?(coder: NSCoder) {
        fatalError("ReaderOverlayView is built in code")
    }

    /// Shows the article with the current font and size.
    func load() {
        webView.loadHTMLString(ReaderMode.page(for: article, font: font, size: size), baseURL: nil)
    }

    /// Moves keyboard focus into the article, so Esc and the arrow keys act on it.
    func focusArticle() {
        window?.makeFirstResponder(webView)
    }

    @objc private func closeOverlay() {
        onClose?()
    }

    @objc private func fontChanged() {
        font = fontControl.selectedSegment == 1 ? .sans : .serif
        Settings.shared.readerFont = font
        load()
    }

    @objc private func makeSmaller() {
        setSize(size - ReaderMode.sizeStep)
    }

    @objc private func makeLarger() {
        setSize(size + ReaderMode.sizeStep)
    }

    private func setSize(_ newSize: Int) {
        size = ReaderMode.clampedSize(newSize)
        Settings.shared.readerFontSize = size
        updateSizeButtons()
        load()
    }

    private func updateSizeButtons() {
        smallerButton.isEnabled = size > ReaderMode.sizeRange.lowerBound
        largerButton.isEnabled = size < ReaderMode.sizeRange.upperBound
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Our own page is loaded with `.other`. Anything else (a clicked link, a redirect) stays out of this view.
        if navigationAction.navigationType == .other {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        onOpenLink?(url)
    }
}
