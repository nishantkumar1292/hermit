import Foundation
import os
import WebKit

private let logger = Logger(subsystem: appBundleID, category: "HermitWidgetSchemeHandler")

/// Serves sandboxed HTML widget documents over `hermit-widget://local/<id>`
/// with an explicit locked HTTP Content-Security-Policy header.
///
/// WebKit inherits the parent page's `script-src 'self'` CSP into `<iframe srcdoc>`,
/// blocking inline widget scripts even when a `<meta>` CSP tag is present. Serving
/// each widget as an independent `hermit-widget://` response inside
/// `<iframe sandbox="allow-scripts">` (without `allow-same-origin`) gives the widget
/// its own opaque origin and locked HTTP CSP so inline scripts and `ResizeObserver`
/// `postMessage` work while external network, filesystem, and parent DOM stay blocked.
@MainActor
final class HermitWidgetSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "hermit-widget"
    static let localHost = "local"
    static let maxCachedWidgets = 64

    /// Locked HTTP CSP returned on every `hermit-widget://` response.
    static let lockedCSPHeader = HTMLSandboxBuilder.lockedCSP

    private struct Entry {
        var html: String
        var revision: Int
        var sequence: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var nextSequence: UInt64 = 0

    /// Registers or updates HTML content for a widget ID and returns its canonical URL.
    @discardableResult
    func register(id: String, revision: Int, html: String) -> URL? {
        guard !id.isEmpty else { return nil }
        nextSequence += 1
        entries[id] = Entry(html: html, revision: revision, sequence: nextSequence)
        evictIfNeeded()
        return Self.widgetURL(id: id, revision: revision)
    }

    /// Returns the stored HTML for a widget ID, if registered.
    func html(for id: String) -> String? {
        entries[id]?.html
    }

    /// Number of currently cached widget documents.
    var cachedCount: Int {
        entries.count
    }

    /// Removes all cached widget documents.
    func clear() {
        entries.removeAll()
    }

    /// Builds `hermit-widget://local/<percent-encoded-id>?v=<revision>`.
    static func widgetURL(id: String, revision: Int) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = localHost
        components.path = "/" + id
        components.queryItems = [URLQueryItem(name: "v", value: String(revision))]
        return components.url
    }

    /// Extracts the widget identifier from a `hermit-widget://local/<id>` URL.
    static func widgetID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == localHost
        else { return nil }
        let rawPath = url.path
        guard rawPath.hasPrefix("/"), rawPath.count > 1 else { return nil }
        let id = String(rawPath.dropFirst())
        return id.isEmpty ? nil : id
    }

    /// Builds the HTTP response headers for a widget document.
    static func responseHeaders(contentLength: Int) -> [String: String] {
        [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Length": String(contentLength),
            "Content-Security-Policy": lockedCSPHeader,
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer",
        ]
    }

    func webView(_: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let requestURL = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }

        guard let id = Self.widgetID(from: requestURL),
              let entry = entries[id]
        else {
            logger.warning("widget request not found: \(requestURL.absoluteString, privacy: .public)")
            respond(statusCode: 404, body: Data(), url: requestURL, task: urlSchemeTask)
            return
        }

        let data = Data(entry.html.utf8)
        respond(statusCode: 200, body: data, url: requestURL, task: urlSchemeTask)
    }

    func webView(_: WKWebView, stop _: any WKURLSchemeTask) {
        // Responses complete synchronously on the main actor; nothing pending to cancel.
    }

    private func respond(statusCode: Int, body: Data, url: URL, task: any WKURLSchemeTask) {
        let headers = Self.responseHeaders(contentLength: body.count)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )
        else {
            task.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        task.didReceive(response)
        if !body.isEmpty {
            task.didReceive(body)
        }
        task.didFinish()
    }

    private func evictIfNeeded() {
        while entries.count > Self.maxCachedWidgets {
            guard let oldestKey = entries.min(by: { $0.value.sequence < $1.value.sequence })?.key else {
                break
            }
            entries.removeValue(forKey: oldestKey)
        }
    }
}
