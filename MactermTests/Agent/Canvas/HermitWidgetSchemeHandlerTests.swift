import Foundation
@testable import Macterm
import Testing

@MainActor
struct HermitWidgetSchemeHandlerTests {
    @Test
    func registers_widget_html_and_round_trips_id_with_colons() throws {
        let handler = HermitWidgetSchemeHandler()
        let url = try #require(
            handler.register(id: "b-md:html:0", revision: 3, html: "<div>Widget</div>")
        )

        #expect(url.scheme == HermitWidgetSchemeHandler.scheme)
        #expect(url.host == HermitWidgetSchemeHandler.localHost)
        #expect(HermitWidgetSchemeHandler.widgetID(from: url) == "b-md:html:0")
        #expect(handler.html(for: "b-md:html:0") == "<div>Widget</div>")
        #expect(handler.cachedCount == 1)
    }

    @Test
    func returns_locked_http_csp_headers_for_widgets() {
        let headers = HermitWidgetSchemeHandler.responseHeaders(contentLength: 256)
        let csp = headers["Content-Security-Policy"] ?? ""

        #expect(headers["Content-Type"] == "text/html; charset=utf-8")
        #expect(headers["Content-Length"] == "256")
        #expect(headers["X-Content-Type-Options"] == "nosniff")
        #expect(headers["Referrer-Policy"] == "no-referrer")
        #expect(csp.contains("default-src 'none'"))
        #expect(csp.contains("script-src 'unsafe-inline'"))
        #expect(csp.contains("style-src 'unsafe-inline'"))
        #expect(csp.contains("connect-src 'none'"))
        #expect(csp.contains("frame-src 'none'"))
        #expect(csp.contains("form-action 'none'"))
    }

    @Test
    func evicts_oldest_widgets_when_cache_exceeds_limit() {
        let handler = HermitWidgetSchemeHandler()
        let total = HermitWidgetSchemeHandler.maxCachedWidgets + 6
        for index in 0 ..< total {
            handler.register(id: "w-\(index)", revision: 1, html: "<p>\(index)</p>")
        }

        #expect(handler.cachedCount == HermitWidgetSchemeHandler.maxCachedWidgets)
        #expect(handler.html(for: "w-0") == nil)
        #expect(handler.html(for: "w-5") == nil)
        #expect(handler.html(for: "w-6") == "<p>6</p>")
        #expect(handler.html(for: "w-\(total - 1)") != nil)

        handler.clear()
        #expect(handler.cachedCount == 0)
    }

    @Test
    func rejects_invalid_widget_urls() throws {
        let badScheme = try #require(URL(string: "https://local/w-1"))
        let badHost = try #require(URL(string: "hermit-widget://remote/w-1"))
        let emptyPath = try #require(URL(string: "hermit-widget://local/"))

        #expect(HermitWidgetSchemeHandler.widgetID(from: badScheme) == nil)
        #expect(HermitWidgetSchemeHandler.widgetID(from: badHost) == nil)
        #expect(HermitWidgetSchemeHandler.widgetID(from: emptyPath) == nil)
    }
}
