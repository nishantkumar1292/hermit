import Foundation

/// Rendering category for an HTML snippet or document encountered in agent output.
enum HTMLClassification: Equatable {
    /// Safe semantic inline HTML (`<details>`, `<table>`, `<kbd>`, `<mark>`, etc.) rendered inline.
    case inlineSafe
    /// Full HTML document or interactive widget auto-rendered inside a strictly sandboxed iframe.
    case widgetDocument
    /// Small HTML code fragment discussed in prose; stays syntax-highlighted with an optional Preview pill.
    case codeFragment
}

/// Classifies HTML blocks and builds strictly sandboxed iframe documents.
///
/// The heuristics here match the JavaScript renderer in `Macterm/Resources/AgentCanvas/canvas.js`
/// so unit tests exercise the same rules used at runtime.
enum HTMLContentClassifier {
    private static let safeInlineTags: Set<String> = [
        "a", "abbr", "audio", "b", "blockquote", "br", "caption", "code", "col", "colgroup",
        "dd", "del", "details", "dfn", "dl", "dt", "em", "figcaption", "figure",
        "h1", "h2", "h3", "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd",
        "li", "mark", "ol", "p", "picture", "pre", "q", "s", "samp", "small", "source",
        "span", "strong", "sub", "summary", "sup", "table", "tbody", "td", "tfoot",
        "th", "thead", "time", "tr", "u", "ul", "var", "video", "wbr",
    ]

    private static let layoutStructureTags: Set<String> = [
        "article", "aside", "button", "div", "footer", "form", "header",
        "input", "label", "main", "nav", "section", "select", "textarea",
    ]

    private static let forbiddenInlineTags: Set<String> = [
        "applet", "base", "embed", "frame", "frameset", "iframe", "link",
        "meta", "object", "script", "style",
    ]

    /// Classifies HTML source into inline-safe, sandboxed widget document, or syntax-highlighted fragment.
    ///
    /// - Parameters:
    ///   - html: Raw HTML source.
    ///   - isFencedCodeBlock: True when the source came from a fenced ```html block rather than raw markdown HTML.
    static func classify(_ html: String, isFencedCodeBlock: Bool = true) -> HTMLClassification {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .codeFragment }

        let lower = trimmed.lowercased()

        let tags = extractTagNames(in: lower)
        guard !tags.isEmpty else { return .codeFragment }

        // Explicit full document or interactive widget signals render in a sandboxed iframe.
        // For raw inline markdown HTML (`isFencedCodeBlock == false`), require a document root
        // or visual element alongside `<script>`/`<style>` so bare injected `<script>` tags are
        // stripped by the DOM sanitizer instead of spawning an empty widget card.
        let hasDocumentRoot = lower.contains("<!doctype")
            || containsTag("html", in: lower)
            || containsTag("head", in: lower)
            || containsTag("body", in: lower)
            || containsTag("canvas", in: lower)
        let hasStyleOrScript = containsTag("style", in: lower) || containsTag("script", in: lower)
        let hasVisualElement = tags.contains { !forbiddenInlineTags.contains($0) }

        if hasDocumentRoot || (hasStyleOrScript && (isFencedCodeBlock || hasVisualElement)) {
            return .widgetDocument
        }

        // Interactive or rich multi-element layouts above threshold render as a sandboxed widget.
        let hasInlineStyleAttr = lower.range(of: #"\bstyle\s*="#, options: .regularExpression) != nil
        let hasEventAttr = lower.range(of: #"\bon[a-z]+\s*="#, options: .regularExpression) != nil
        let layoutCount = tags.count(where: { layoutStructureTags.contains($0) })

        if containsTag("svg", in: lower), hasInlineStyleAttr || hasEventAttr || layoutCount >= 1 {
            return .widgetDocument
        }
        if hasEventAttr, tags.count >= 2 {
            return .widgetDocument
        }
        if layoutCount >= 3, trimmed.count >= 220 || hasInlineStyleAttr {
            return .widgetDocument
        }
        if hasInlineStyleAttr, trimmed.count >= 260, tags.count >= 3 {
            return .widgetDocument
        }

        // Safe inline HTML elements render natively inline when not inside an explicit code fence,
        // or when the block has zero forbidden tags/events and uses only safe semantic inline elements.
        let hasForbiddenTag = tags.contains { forbiddenInlineTags.contains($0) }
        let allSafeInline = tags.allSatisfy { safeInlineTags.contains($0) }
        if !isFencedCodeBlock, !hasForbiddenTag, !hasEventAttr, allSafeInline {
            return .inlineSafe
        }

        return .codeFragment
    }

    private static func containsTag(_ tag: String, in lowercasedHTML: String) -> Bool {
        lowercasedHTML.range(of: #"<\#(tag)(?=[\s>/])"#, options: .regularExpression) != nil
    }

    private static func extractTagNames(in lowercasedHTML: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"<([a-z][a-z0-9-]*)(?=[\s>/])"#) else {
            return []
        }
        let range = NSRange(lowercasedHTML.startIndex ..< lowercasedHTML.endIndex, in: lowercasedHTML)
        return regex.matches(in: lowercasedHTML, range: range).compactMap { match in
            guard let tagRange = Range(match.range(at: 1), in: lowercasedHTML) else { return nil }
            return String(lowercasedHTML[tagRange])
        }
    }
}

/// Builds a locked-down `srcdoc` HTML document for sandboxed interactive widgets.
enum HTMLSandboxBuilder {
    /// Strict Content Security Policy applied to every widget iframe response.
    /// Blocks external network requests, nested frames, and form navigation while
    /// permitting inline scripts/styles and validated local media images.
    static let lockedCSP = [
        "default-src 'none'",
        "script-src 'unsafe-inline'",
        "style-src 'unsafe-inline'",
        "img-src data: blob: hermit-media:",
        "font-src data:",
        "media-src data: blob:",
        "connect-src 'none'",
        "frame-src 'none'",
        "form-action 'none'",
    ].joined(separator: "; ")

    /// Wraps raw widget HTML with the locked CSP, Hermit theme tokens, and auto-resize reporter.
    static func buildSandboxedSrcdoc(
        html: String,
        widgetID: String,
        theme: CanvasThemeTokens
    ) -> String {
        let safeWidgetID = widgetID
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "</", with: "<\\/")

        let injectedHead = """
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(lockedCSP)">
        <style id="hermit-widget-base">
        :root {
            color-scheme: \(theme.isDark ? "dark" : "light");
            --bg: \(theme.bg);
            --surface: \(theme.surface);
            --border: \(theme.border);
            --fg: \(theme.fg);
            --fg-muted: \(theme.fgMuted);
            --accent: \(theme.accent);
        }
        html, body {
            margin: 0;
            padding: 12px;
            background: transparent;
            color: var(--fg);
            font-family: \(theme.sansFontFamily);
            font-size: 14px;
            line-height: 1.5;
            box-sizing: border-box;
        }
        *, *::before, *::after { box-sizing: inherit; }
        </style>
        """

        let resizeScript = """
        <script>
        (function(){
            var id = "\(safeWidgetID)";
            function postHeight() {
                var bodyRect = document.body ? document.body.getBoundingClientRect().height : 0;
                var bodyScroll = document.body ? document.body.scrollHeight : 0;
                var h = Math.ceil(Math.max(bodyRect, bodyScroll));
                window.parent.postMessage({ type: "hermit-iframe-resize", id: id, height: Math.min(Math.max(h, 60), 2400) }, "*");
            }
            window.addEventListener("load", postHeight);
            if (typeof ResizeObserver !== "undefined") {
                var ro = new ResizeObserver(postHeight);
                if (document.body) ro.observe(document.body);
                ro.observe(document.documentElement);
            }
            setTimeout(postHeight, 20);
            setTimeout(postHeight, 150);
        })();
        </script>
        """

        let lower = html.lowercased()
        if let headRange = lower.range(of: #"<head[^>]*>"#, options: .regularExpression) {
            var output = html
            let insertIndex = output.index(
                output.startIndex,
                offsetBy: lower.distance(from: lower.startIndex, to: headRange.upperBound)
            )
            output.insert(contentsOf: "\n" + injectedHead + "\n", at: insertIndex)
            return appendBeforeBodyClose(output, snippet: resizeScript)
        }
        if lower.contains("<!doctype") || lower.contains("<html") {
            let wrappedHead = "<head>\n\(injectedHead)\n</head>\n"
            if let htmlRange = lower.range(of: #"<html[^>]*>"#, options: .regularExpression) {
                var output = html
                let insertIndex = output.index(
                    output.startIndex,
                    offsetBy: lower.distance(from: lower.startIndex, to: htmlRange.upperBound)
                )
                output.insert(contentsOf: "\n" + wrappedHead, at: insertIndex)
                return appendBeforeBodyClose(output, snippet: resizeScript)
            }
        }

        return """
        <!doctype html>
        <html>
        <head>
        \(injectedHead)
        </head>
        <body>
        \(html)
        \(resizeScript)
        </body>
        </html>
        """
    }

    private static func appendBeforeBodyClose(_ html: String, snippet: String) -> String {
        let lower = html.lowercased()
        if let bodyClose = lower.range(of: "</body>", options: .backwards) {
            var output = html
            let insertIndex = output.index(
                output.startIndex,
                offsetBy: lower.distance(from: lower.startIndex, to: bodyClose.lowerBound)
            )
            output.insert(contentsOf: "\n" + snippet + "\n", at: insertIndex)
            return output
        }
        return html + "\n" + snippet
    }
}

/// Sanitizes SVG markup by stripping scripts, event handlers, foreignObject, and unsafe URIs.
enum SVGSanitizer {
    private static let dangerousBlocks: [String] = [
        #"<script\b[^>]*>[\s\S]*?</script\s*>"#,
        #"<script\b[^>]*/\s*>"#,
        #"<foreignObject\b[^>]*>[\s\S]*?</foreignObject\s*>"#,
        #"<foreignObject\b[^>]*/\s*>"#,
        #"<iframe\b[^>]*>[\s\S]*?</iframe\s*>"#,
        #"<object\b[^>]*>[\s\S]*?</object\s*>"#,
        #"<embed\b[^>]*/?\s*>"#,
    ]

    private static let dangerousAttributes: [String] = [
        #"\s+on[a-z]+\s*=\s*"[^"]*""#,
        #"\s+on[a-z]+\s*=\s*'[^']*'"#,
        #"\s+on[a-z]+\s*=\s*[^\s>]+"#,
        #"\s+(?:xlink:)?href\s*=\s*"\s*(?:javascript:|vbscript:|data:\s*text/html|https?:)[^"]*""#,
        #"\s+(?:xlink:)?href\s*=\s*'\s*(?:javascript:|vbscript:|data:\s*text/html|https?:)[^']*'"#,
    ]

    static func sanitize(_ svg: String) -> String {
        var result = svg
        for pattern in dangerousBlocks {
            result = replacing(pattern, in: result, with: "")
        }
        for pattern in dangerousAttributes {
            result = replacing(pattern, in: result, with: "")
        }
        return result
    }

    private static func replacing(_ pattern: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
    }
}
