import AppKit
import Foundation
import os
import QuickLookUI
import WebKit

private let logger = Logger(subsystem: appBundleID, category: "AgentCanvasCoordinator")

/// Weak trampoline preventing a strong retain cycle between `WKUserContentController`
/// and `AgentCanvasCoordinator`.
@MainActor
private final class WeakCanvasMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: AgentCanvasCoordinator?

    init(target: AgentCanvasCoordinator) {
        self.target = target
        super.init()
    }

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handleScriptMessage(message)
    }
}

/// Manages a pane-owned `WKWebView` for the Hermit Rich Agent Canvas.
///
/// The `WKWebView` lives as long as this coordinator (which matches the pane's
/// lifetime), so SwiftUI split reshapes, tab switches, and Raw PTY toggles never
/// destroy the page or lose scroll position. Call `teardown()` when the pane
/// closes permanently.
@MainActor
@Observable
final class AgentCanvasCoordinator: NSObject {
    static let scriptMessageHandlerName = "hermitCanvas"

    /// Delivers typed user interactions and bridge notifications to the hosting SwiftUI layer.
    @ObservationIgnored
    var onEvent: ((CanvasEvent) -> Void)?

    private(set) var isReady = false
    private(set) var isAtBottom = true
    private(set) var findMatchCount = 0
    private(set) var findActiveIndex = -1

    @ObservationIgnored
    private let mediaHandler: HermitMediaSchemeHandler
    @ObservationIgnored
    private let widgetHandler = HermitWidgetSchemeHandler()
    @ObservationIgnored
    private var ownedWebView: WKWebView?
    @ObservationIgnored
    private weak var hostedWindow: NSWindow?
    @ObservationIgnored
    private var lastSnapshot: CanvasDocumentSnapshot?
    @ObservationIgnored
    private var lastTheme: CanvasThemeTokens?
    @ObservationIgnored
    private var lastFindQuery = ""
    @ObservationIgnored
    private var pendingSnapshot: CanvasDocumentSnapshot?
    @ObservationIgnored
    private var pendingTheme: CanvasThemeTokens?
    @ObservationIgnored
    private var pendingFindQuery: String?
    @ObservationIgnored
    private var pendingScrollToBottom = false
    @ObservationIgnored
    private var isDispatchInFlight = false
    @ObservationIgnored
    private var queuedSnapshot: CanvasDocumentSnapshot?
    @ObservationIgnored
    private var queuedPatch: CanvasBlockPatch?
    @ObservationIgnored
    private var cooldownTask: Task<Void, Never>?
    @ObservationIgnored
    private var lastFullDocumentDispatchAt: Date?
    @ObservationIgnored
    private var isTornDown = false
    @ObservationIgnored
    private var configObserver: (any NSObjectProtocol)?
    @ObservationIgnored
    private var systemThemeObserver: (any NSObjectProtocol)?
    @ObservationIgnored
    private var appearanceObserver: NSKeyValueObservation?
    @ObservationIgnored
    private var canvasResourceRootURL: URL?
    @ObservationIgnored
    private let quickLookPresenter = CanvasQuickLookPresenter()

    init(workingDirectory: String? = nil, extraAllowedMediaRoots: [String] = []) {
        mediaHandler = HermitMediaSchemeHandler(
            workingDirectory: workingDirectory,
            extraAllowedRoots: extraAllowedMediaRoots
        )
        super.init()
        installObservers()
    }

    /// Returns the pane-owned `WKWebView`, creating and loading the offline shell once.
    func ensureWebView() -> WKWebView {
        if let ownedWebView {
            return ownedWebView
        }
        let webView = buildWebView()
        ownedWebView = webView
        loadOfflineShell(in: webView)
        return webView
    }

    /// Updates the working directory used by `hermit-media://` path validation.
    func updateWorkingDirectory(_ directory: String?) {
        mediaHandler.workingDirectory = directory
    }

    /// Updates the window reference used for `MactermTheme.nsBg(for:)` and re-syncs CSS tokens.
    func attachToWindow(_ window: NSWindow?) {
        hostedWindow = window
        refreshTheme(force: false)
    }

    /// Applies the latest document snapshot, automatically choosing incremental
    /// block patching during streaming whenever only the tail block changed, and
    /// coalescing updates while a JS bridge dispatch is already in flight.
    func update(snapshot: CanvasDocumentSnapshot) {
        guard !isTornDown else { return }
        mediaHandler.workingDirectory = snapshot.workingDirectory
        guard snapshot != (queuedSnapshot ?? lastSnapshot) else { return }

        guard isReady else {
            pendingSnapshot = snapshot
            return
        }

        if isDispatchInFlight {
            queuedSnapshot = snapshot
            queuedPatch = nil
            return
        }

        if let patch = CanvasSnapshotDiff.streamingPatch(from: lastSnapshot, to: snapshot) {
            lastSnapshot = snapshot
            dispatchPatch(patch)
        } else {
            // Respect a brief cooldown between full-document rebuilds so rapid companion
            // catch-up or live token ticks never starve WebKit's compositor thread.
            if let lastFull = lastFullDocumentDispatchAt {
                let elapsed = Date().timeIntervalSince(lastFull)
                if elapsed < 0.032 {
                    queuedSnapshot = snapshot
                    queuedPatch = nil
                    scheduleCooldownFlush(after: 0.032 - elapsed)
                    return
                }
            }
            lastSnapshot = snapshot
            dispatchDocument(snapshot)
        }
    }

    /// Explicit fast path for patching a single streaming block directly.
    func patchStreamingBlock(_ patch: CanvasBlockPatch) {
        guard !isTornDown else { return }
        guard isReady else { return }
        if isDispatchInFlight {
            if queuedSnapshot == nil {
                queuedPatch = patch
            }
            return
        }
        dispatchPatch(patch)
    }

    /// Re-reads `MactermTheme` and `TerminalFont` and pushes CSS custom properties to JS.
    func refreshTheme(force: Bool = false) {
        guard !isTornDown else { return }
        let tokens = CanvasThemeTokens.current(for: hostedWindow)
        guard force || tokens != lastTheme else { return }
        lastTheme = tokens
        guard isReady else {
            pendingTheme = tokens
            return
        }
        dispatchTheme(tokens)
    }

    /// Pushes an explicit set of theme tokens to the web canvas.
    func applyTheme(_ tokens: CanvasThemeTokens) {
        guard !isTornDown else { return }
        guard tokens != lastTheme else { return }
        lastTheme = tokens
        guard isReady else {
            pendingTheme = tokens
            return
        }
        dispatchTheme(tokens)
    }

    /// Updates the active in-canvas find query (⌘F).
    func setFindQuery(_ query: String) {
        guard !isTornDown else { return }
        guard query != lastFindQuery else { return }
        lastFindQuery = query
        guard isReady else {
            pendingFindQuery = query
            return
        }
        dispatchFindQuery(query)
    }

    /// Moves to the next match of the current find query.
    func findNext() {
        guard !isTornDown, isReady else { return }
        evaluateBridgeCall("window.HermitCanvas && window.HermitCanvas.findNext()")
    }

    /// Moves to the previous match of the current find query.
    func findPrevious() {
        guard !isTornDown, isReady else { return }
        evaluateBridgeCall("window.HermitCanvas && window.HermitCanvas.findPrevious()")
    }

    /// Scrolls the canvas viewport smoothly to the latest block and re-engages sticky auto-scroll.
    func scrollToBottom() {
        guard !isTornDown else { return }
        guard isReady else {
            pendingScrollToBottom = true
            return
        }
        evaluateBridgeCall("window.HermitCanvas && window.HermitCanvas.scrollToBottom()")
    }

    /// Opens a local file in macOS QuickLook (`QLPreviewPanel`), falling back to `NSWorkspace`.
    func presentQuickLook(path: String) {
        guard let normalized = HermitMediaPolicy.normalizeLocalPath(
            path,
            workingDirectory: mediaHandler.workingDirectory
        )
        else { return }
        let fileURL = URL(fileURLWithPath: normalized)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            logger.warning("QuickLook target does not exist: \(fileURL.path, privacy: .public)")
            return
        }
        quickLookPresenter.preview(url: fileURL)
    }

    /// Releases the `WKWebView`, observers, and script handlers when the pane closes permanently.
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        isReady = false

        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let systemThemeObserver {
            DistributedNotificationCenter.default().removeObserver(systemThemeObserver)
            self.systemThemeObserver = nil
        }
        appearanceObserver?.invalidate()
        appearanceObserver = nil

        if let webView = ownedWebView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: Self.scriptMessageHandlerName
            )
            webView.removeFromSuperview()
            ownedWebView = nil
        }
        lastSnapshot = nil
        pendingSnapshot = nil
        pendingTheme = nil
        pendingFindQuery = nil
        queuedSnapshot = nil
        queuedPatch = nil
        isDispatchInFlight = false
        cooldownTask?.cancel()
        cooldownTask = nil
        widgetHandler.clear()
    }

    // MARK: - Bridge Handling

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard !isTornDown, message.name == Self.scriptMessageHandlerName else { return }

        if let dict = message.body as? [String: Any],
           (dict["type"] as? String) == "registerWidget",
           let id = dict["id"] as? String,
           let html = dict["html"] as? String
        {
            let revision = (dict["revision"] as? Int) ?? (dict["revision"] as? NSNumber)?.intValue ?? 1
            if let url = widgetHandler.register(id: id, revision: revision, html: html) {
                dispatchMountWidget(id: id, url: url.absoluteString)
            }
            return
        }

        guard let event = CanvasBridgeCodec.decodeEvent(from: message.body) else {
            logger.warning("ignored unrecognized canvas bridge message")
            return
        }

        switch event {
        case .ready:
            isReady = true
            flushPendingCommands()
        case let .copyText(text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case let .scrollStateChanged(atBottom):
            isAtBottom = atBottom
        case let .findResults(count, activeIndex):
            findMatchCount = count
            findActiveIndex = activeIndex
        case .openLink,
             .inspectSubagent,
             .openQuickLook,
             .promptAction,
             .toggleRawPTY,
             .invokeSkill:
            break
        }

        onEvent?(event)
    }

    // MARK: - WebView Construction

    private func buildWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let userContent = WKUserContentController()
        userContent.add(WeakCanvasMessageHandler(target: self), name: Self.scriptMessageHandlerName)
        configuration.userContentController = userContent
        configuration.setURLSchemeHandler(mediaHandler, forURLScheme: HermitMediaPolicy.scheme)
        configuration.setURLSchemeHandler(widgetHandler, forURLScheme: HermitWidgetSchemeHandler.scheme)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = [.audio, .video]

        let webView = AgentCanvasWKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Transparent canvas background so Hermit's theme/translucency paints without white flash.
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        #if DEBUG
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        #endif
        return webView
    }

    private func loadOfflineShell(in webView: WKWebView) {
        guard let shellURL = Self.resolveShellHTMLURL() else {
            logger.error("AgentCanvas/index.html not found in application bundle")
            return
        }
        loadOfflineShell(from: shellURL, in: webView)
    }

    /// Loads the offline HTML shell from an explicit bundle or test fixture URL.
    func loadOfflineShell(from shellURL: URL, in webView: WKWebView? = nil) {
        let target = webView ?? ensureWebView()
        let resourceRoot = shellURL.deletingLastPathComponent()
        canvasResourceRootURL = resourceRoot
        logger.info("loading offline agent canvas shell from \(shellURL.path, privacy: .public)")
        target.loadFileURL(shellURL, allowingReadAccessTo: resourceRoot)
    }

    private static func resolveShellHTMLURL() -> URL? {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "AgentCanvas") {
            return url
        }
        if let url = Bundle(for: AgentCanvasCoordinator.self).url(
            forResource: "index",
            withExtension: "html",
            subdirectory: "AgentCanvas"
        ) {
            return url
        }
        return nil
    }

    private func flushPendingCommands() {
        let theme = pendingTheme ?? lastTheme ?? CanvasThemeTokens.current(for: hostedWindow)
        pendingTheme = nil
        lastTheme = theme
        dispatchTheme(theme)

        if let snapshot = pendingSnapshot {
            pendingSnapshot = nil
            lastSnapshot = snapshot
            dispatchDocument(snapshot)
        } else if let existing = lastSnapshot {
            dispatchDocument(existing)
        }

        if let query = pendingFindQuery {
            pendingFindQuery = nil
            dispatchFindQuery(query)
        }

        if pendingScrollToBottom {
            pendingScrollToBottom = false
            evaluateBridgeCall("window.HermitCanvas && window.HermitCanvas.scrollToBottom()")
        }
    }

    // MARK: - Swift → JS Dispatch

    private func dispatchTheme(_ tokens: CanvasThemeTokens) {
        do {
            let json = try CanvasBridgeCodec.encodeJSONString(tokens)
            callBridgeFunction(
                "window.HermitCanvas && window.HermitCanvas.setTheme(JSON.parse(payload))",
                payload: json
            )
        } catch {
            logger.error("failed to encode theme tokens: \(EnglishErrorText.describe(error), privacy: .public)")
        }
    }

    private func dispatchDocument(_ snapshot: CanvasDocumentSnapshot) {
        do {
            let json = try CanvasBridgeCodec.encodeJSONString(snapshot)
            lastFullDocumentDispatchAt = Date()
            isDispatchInFlight = true
            callBridgeFunction(
                "window.HermitCanvas && window.HermitCanvas.setDocument(JSON.parse(payload))",
                payload: json,
                onComplete: { [weak self] in
                    self?.finishInFlightDispatch()
                }
            )
        } catch {
            logger.error("failed to encode document snapshot: \(EnglishErrorText.describe(error), privacy: .public)")
        }
    }

    private func dispatchPatch(_ patch: CanvasBlockPatch) {
        do {
            let json = try CanvasBridgeCodec.encodeJSONString(patch)
            isDispatchInFlight = true
            callBridgeFunction(
                "window.HermitCanvas && window.HermitCanvas.patchStreamingBlock(JSON.parse(payload))",
                payload: json,
                onComplete: { [weak self] in
                    self?.finishInFlightDispatch()
                }
            )
        } catch {
            logger.error("failed to encode block patch: \(EnglishErrorText.describe(error), privacy: .public)")
        }
    }

    private func finishInFlightDispatch() {
        isDispatchInFlight = false
        guard !isTornDown, isReady else { return }
        if let nextSnapshot = queuedSnapshot {
            queuedSnapshot = nil
            queuedPatch = nil
            update(snapshot: nextSnapshot)
        } else if let nextPatch = queuedPatch {
            queuedPatch = nil
            dispatchPatch(nextPatch)
        }
    }

    private func scheduleCooldownFlush(after delay: TimeInterval) {
        guard cooldownTask == nil else { return }
        let milliseconds = max(16, Int((delay * 1000).rounded(.up)))
        cooldownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            guard let self, !self.isTornDown else { return }
            self.cooldownTask = nil
            if !self.isDispatchInFlight, let nextSnapshot = self.queuedSnapshot {
                self.queuedSnapshot = nil
                self.update(snapshot: nextSnapshot)
            }
        }
    }

    private func dispatchFindQuery(_ query: String) {
        callBridgeFunction(
            "window.HermitCanvas && window.HermitCanvas.setFindQuery(payload)",
            payload: query
        )
    }

    private func dispatchMountWidget(id: String, url: String) {
        guard let webView = ownedWebView else { return }
        webView.callAsyncJavaScript(
            "window.HermitCanvas && window.HermitCanvas.mountWidget(id, url)",
            arguments: ["id": id, "url": url],
            in: nil,
            in: .page
        ) { result in
            if case let .failure(error) = result {
                logger.error("canvas widget mount failed: \(EnglishErrorText.describe(error), privacy: .public)")
            }
        }
    }

    private func callBridgeFunction(
        _ body: String,
        payload: String,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        guard let webView = ownedWebView else {
            onComplete?()
            return
        }
        webView.callAsyncJavaScript(
            body,
            arguments: ["payload": payload],
            in: nil,
            in: .page
        ) { result in
            if case let .failure(error) = result {
                logger.error("canvas bridge call failed: \(EnglishErrorText.describe(error), privacy: .public)")
            }
            if let onComplete {
                Task { @MainActor in
                    onComplete()
                }
            }
        }
    }

    private func evaluateBridgeCall(_ script: String) {
        guard let webView = ownedWebView else { return }
        webView.evaluateJavaScript(script) { _, error in
            if let error {
                logger.error("canvas script call failed: \(EnglishErrorText.describe(error), privacy: .public)")
            }
        }
    }

    // MARK: - Theme & Appearance Observers

    private func installObservers() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .mactermConfigDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshTheme(force: true)
            }
        }

        systemThemeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshTheme(force: true)
            }
        }

        // Observe NSApp.effectiveAppearance so automatic macOS light/dark switches update live.
        if NSApp != nil {
            appearanceObserver = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refreshTheme(force: true)
                }
            }
        }
    }
}

// MARK: - WKNavigationDelegate & WKUIDelegate

extension AgentCanvasCoordinator: WKNavigationDelegate, WKUIDelegate {
    func webView(
        _: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        // Allow sandboxed HTML widget iframes (`hermit-widget://`, `about:srcdoc`, `about:blank`).
        if let targetFrame = navigationAction.targetFrame, !targetFrame.isMainFrame {
            if url.scheme?.lowercased() == HermitWidgetSchemeHandler.scheme
                || url.absoluteString == "about:blank"
                || url.absoluteString == "about:srcdoc"
            {
                decisionHandler(.allow)
            } else {
                onEvent?(.openLink(url: url.absoluteString, filePath: nil, line: nil, column: nil))
                decisionHandler(.cancel)
            }
            return
        }

        // Allow initial load of our bundled offline HTML shell only.
        if url.isFileURL,
           let root = canvasResourceRootURL,
           url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/")
        {
            decisionHandler(.allow)
            return
        }

        // Route every clicked link out to Hermit instead of navigating away from the canvas.
        if navigationAction.navigationType == .linkActivated {
            onEvent?(.openLink(url: url.absoluteString, filePath: nil, line: nil, column: nil))
        }
        decisionHandler(.cancel)
    }

    func webView(
        _: WKWebView,
        createWebViewWith _: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures _: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            onEvent?(.openLink(url: url.absoluteString, filePath: nil, line: nil, column: nil))
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        logger.warning("agent canvas WebContent process terminated; reloading offline shell")
        isReady = false
        isDispatchInFlight = false
        cooldownTask?.cancel()
        cooldownTask = nil
        pendingSnapshot = queuedSnapshot ?? lastSnapshot
        queuedSnapshot = nil
        queuedPatch = nil
        pendingTheme = lastTheme
        loadOfflineShell(in: webView)
    }
}

/// Custom `WKWebView` subclass preserving Hermit's smooth native scroll feel and
/// avoiding unintended navigation shortcuts.
@MainActor
private final class AgentCanvasWKWebView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with _: NSEvent) {
        // Strip browser-only actions ("Reload", "Open Frame in New Window") so the
        // context menu feels like a native macOS document surface.
        let excluded = Set([
            "WKMenuItemIdentifierReload",
            "WKMenuItemIdentifierOpenFrameInNewWindow",
            "WKMenuItemIdentifierGoBack",
            "WKMenuItemIdentifierGoForward",
        ])
        for item in menu.items where excluded.contains(item.identifier?.rawValue ?? "") {
            menu.removeItem(item)
        }
    }
}

/// Lightweight `QLPreviewPanel` data source for native macOS QuickLook previews of PDFs and media.
@MainActor
private final class CanvasQuickLookPresenter: NSObject, QLPreviewPanelDataSource {
    private var previewURL: URL?

    func preview(url: URL) {
        previewURL = url
        guard let panel = QLPreviewPanel.shared() else {
            NSWorkspace.shared.open(url)
            return
        }
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    nonisolated func numberOfPreviewItems(in _: QLPreviewPanel?) -> Int {
        MainActor.assumeIsolated {
            previewURL == nil ? 0 : 1
        }
    }

    nonisolated func previewPanel(_: QLPreviewPanel?, previewItemAt _: Int) -> (any QLPreviewItem)? {
        MainActor.assumeIsolated {
            previewURL as NSURL?
        }
    }
}
