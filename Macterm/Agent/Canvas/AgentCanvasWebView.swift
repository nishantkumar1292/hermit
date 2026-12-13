import AppKit
import SwiftUI
import WebKit

/// SwiftUI representable hosting a pane-owned `AgentCanvasCoordinator` `WKWebView`.
///
/// Mirrors `TerminalSurface`'s disposable `SurfaceHost` pattern: SwiftUI owns only
/// the empty `CanvasHostView`, which adopts and re-parents the coordinator's `WKWebView`
/// when attached to a window. `dismantleNSView` never destroys the web view, so split
/// animations, drag-and-drop reorders, and Raw PTY toggles preserve scroll position,
/// text selection, and rendered Mermaid/KaTeX DOM state.
struct AgentCanvasWebView: NSViewRepresentable {
    let coordinator: AgentCanvasCoordinator
    let snapshot: CanvasDocumentSnapshot
    var findQuery = ""
    let onEvent: (CanvasEvent) -> Void

    init(
        coordinator: AgentCanvasCoordinator,
        snapshot: CanvasDocumentSnapshot,
        findQuery: String = "",
        onEvent: @escaping (CanvasEvent) -> Void
    ) {
        self.coordinator = coordinator
        self.snapshot = snapshot
        self.findQuery = findQuery
        self.onEvent = onEvent
    }

    /// Disposable AppKit container that claims the coordinator's `WKWebView` on window attach
    /// and reacts to per-window effective appearance changes.
    final class CanvasHostView: NSView {
        weak var coordinator: AgentCanvasCoordinator?
        weak var hostedWebView: WKWebView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let webView = hostedWebView else { return }
            adopt(webView)
            coordinator?.attachToWindow(window)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            coordinator?.refreshTheme(force: true)
        }

        func adopt(_ webView: WKWebView) {
            guard webView.superview !== self else { return }
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(webView)
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                webView.topAnchor.constraint(equalTo: topAnchor),
                webView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
    }

    func makeNSView(context _: Context) -> CanvasHostView {
        let host = CanvasHostView()
        let webView = coordinator.ensureWebView()
        host.coordinator = coordinator
        host.hostedWebView = webView
        coordinator.onEvent = onEvent

        if host.window != nil || webView.superview == nil {
            host.adopt(webView)
        }

        coordinator.update(snapshot: snapshot)
        coordinator.setFindQuery(findQuery)

        DispatchQueue.main.async { [weak host, weak coordinator, weak webView] in
            guard let host, let coordinator, let webView else { return }
            if host.window != nil {
                host.adopt(webView)
                coordinator.attachToWindow(host.window)
            }
        }
        return host
    }

    func updateNSView(_ host: CanvasHostView, context _: Context) {
        let webView = coordinator.ensureWebView()
        host.coordinator = coordinator
        host.hostedWebView = webView
        coordinator.onEvent = onEvent

        if host.window != nil || webView.superview == nil {
            host.adopt(webView)
        }
        if let window = host.window {
            coordinator.attachToWindow(window)
        }

        coordinator.update(snapshot: snapshot)
        coordinator.setFindQuery(findQuery)
    }

    static func dismantleNSView(_ host: CanvasHostView, coordinator _: ()) {
        // Intentionally empty. Only the disposable host view dies; the pane owns
        // `AgentCanvasCoordinator` and tears it down explicitly on permanent close.
        _ = host
    }
}
