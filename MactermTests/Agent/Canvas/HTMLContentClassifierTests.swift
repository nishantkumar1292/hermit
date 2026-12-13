import AppKit
@testable import Macterm
import Testing

struct HTMLContentClassifierTests {
    @Test
    func classifies_full_html_documents_and_interactive_widgets() {
        let fullDoc = """
        <!DOCTYPE html>
        <html>
        <head><style>body { color: red; }</style></head>
        <body><div id="app">Hello</div></body>
        </html>
        """
        #expect(HTMLContentClassifier.classify(fullDoc, isFencedCodeBlock: true) == .widgetDocument)

        let canvasWidget = """
        <canvas id="plot" width="320" height="180"></canvas>
        <script>const ctx = document.getElementById('plot').getContext('2d');</script>
        """
        #expect(HTMLContentClassifier.classify(canvasWidget, isFencedCodeBlock: true) == .widgetDocument)

        let styledDashboard = """
        <section style="display:grid;grid-template-columns:1fr 1fr;gap:12px">
          <div class="metric"><h3>Latency</h3><p>8.3ms</p></div>
          <div class="metric"><h3>FPS</h3><p>120</p></div>
        </section>
        """
        #expect(HTMLContentClassifier.classify(styledDashboard, isFencedCodeBlock: true) == .widgetDocument)
    }

    @Test
    func keeps_small_fenced_html_snippets_as_code_fragments() {
        #expect(HTMLContentClassifier.classify(#"<div class="card">Hello</div>"#, isFencedCodeBlock: true) == .codeFragment)
        #expect(HTMLContentClassifier.classify(#"<span class="badge">Active</span>"#, isFencedCodeBlock: true) == .codeFragment)
        #expect(HTMLContentClassifier.classify(#"<a href="/docs">Docs</a>"#, isFencedCodeBlock: true) == .codeFragment)
    }

    @Test
    func classifies_safe_inline_raw_html_natively() {
        let details = "<details><summary>Details</summary><p>Expanded text</p></details>"
        #expect(HTMLContentClassifier.classify(details, isFencedCodeBlock: false) == .inlineSafe)

        let kbd = "<kbd>⌘</kbd>+<kbd>⇧</kbd>+<kbd>M</kbd>"
        #expect(HTMLContentClassifier.classify(kbd, isFencedCodeBlock: false) == .inlineSafe)

        let media = #"<figure><video controls src="demo.mp4"></video><figcaption>Run</figcaption></figure>"#
        #expect(HTMLContentClassifier.classify(media, isFencedCodeBlock: false) == .inlineSafe)

        // Never treat scripts or event handlers as inline-safe, and never promote bare
        // injected `<script>` tags in raw markdown prose into an empty widget card.
        let unsafe = #"<details onclick="alert(1)"><summary>Hi</summary></details>"#
        #expect(HTMLContentClassifier.classify(unsafe, isFencedCodeBlock: false) != .inlineSafe)

        let bareScript = "<script>alert(1)</script>"
        #expect(HTMLContentClassifier.classify(bareScript, isFencedCodeBlock: false) == .codeFragment)
    }

    @Test
    func builds_locked_csp_sandboxed_srcdoc() {
        let theme = CanvasThemeTokens.make(
            from: .init(
                isDark: true,
                bg: NSColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1),
                fg: .white,
                accent: .systemBlue,
                success: .systemGreen,
                warning: .systemYellow,
                failure: .systemRed,
                search: .systemYellow,
                searchSelected: .systemOrange,
                monoFontFamily: "JetBrains Mono"
            )
        )

        let srcdoc = HTMLSandboxBuilder.buildSandboxedSrcdoc(
            html: "<div id=\"widget\">Chart</div>",
            widgetID: "w-1",
            theme: theme
        )

        #expect(srcdoc.contains("Content-Security-Policy"))
        #expect(srcdoc.contains("default-src 'none'"))
        #expect(srcdoc.contains("connect-src 'none'"))
        #expect(srcdoc.contains("frame-src 'none'"))
        #expect(srcdoc.contains("form-action 'none'"))
        #expect(srcdoc.contains("hermit-iframe-resize"))
        #expect(srcdoc.contains("<div id=\"widget\">Chart</div>"))
    }

    @Test
    func sanitizes_dangerous_svg_markup_while_preserving_vector_shapes() {
        let dirtySVG = """
        <svg viewBox="0 0 100 100" onload="alert(1)">
          <script>fetch("https://evil.example")</script>
          <foreignObject width="50" height="50"><div>xss</div></foreignObject>
          <circle cx="50" cy="50" r="40" onclick="steal()" fill="currentColor" />
          <use href="https://evil.example/sprite.svg#x" />
          <a xlink:href="javascript:alert(2)"><rect width="10" height="10" /></a>
        </svg>
        """

        let clean = SVGSanitizer.sanitize(dirtySVG)

        #expect(clean.contains("<circle"))
        #expect(clean.contains("<rect"))
        #expect(!clean.lowercased().contains("<script"))
        #expect(!clean.lowercased().contains("foreignobject"))
        #expect(!clean.lowercased().contains("onload="))
        #expect(!clean.lowercased().contains("onclick="))
        #expect(!clean.lowercased().contains("javascript:"))
        #expect(!clean.lowercased().contains("https://evil.example"))
    }
}
