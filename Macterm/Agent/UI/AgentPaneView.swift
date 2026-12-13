import AppKit
import os
import SwiftUI

private let logger = Logger(subsystem: appBundleID, category: "AgentPaneView")

/// Full Rich Agent Canvas workspace for a pane in `.agentCanvas` mode.
///
/// Orchestrates `AgentHeaderBar`, `AgentCanvasWebView`, in-canvas find (`⌘F`),
/// floating Jump-to-Latest pill, native `AgentPromptCardView`, automatic/manual
/// `AgentInlinePTYDrawer`, floating `AgentComposerView`, and the trailing
/// `AgentInspectorDrawer` glass panel.
struct AgentPaneView: View {
    let pane: Pane
    let controller: AgentSessionController
    let focused: Bool
    let isZoomed: Bool
    let isSplit: Bool
    let isNonLeaderMirror: Bool
    let onFocus: () -> Void
    let onProcessExit: () -> Void
    let onCommandFinished: () -> Void
    let onAdaptiveBackgroundChange: (CGColor?) -> Void
    let onSplitRequest: (SplitDirection, SplitPosition) -> Void
    let onZoomRequest: () -> Void

    @Environment(AppState.self)
    private var appState: AppState?
    @Environment(ProjectStore.self)
    private var projectStore: ProjectStore?

    @State
    private var draftText = ""
    @State
    private var attachments: [AgentAttachment] = []
    @State
    private var composerFocusTick = 0
    @State
    private var isFindBarVisible = false
    @State
    private var findQuery = ""
    @State
    private var paneWidth: CGFloat = 0
    @State
    private var composerDockHeight: CGFloat = 104
    @State
    private var inspectorTab: AgentInspectorTab = .agents

    private var session: AgentSessionState { controller.state }
    private var coordinator: AgentCanvasCoordinator { pane.ensureAgentCanvasCoordinator() }
    private var hasLivePTY: Bool { pane.nsView != nil }
    private var isWindowTranslucent: Bool { Preferences.shared.windowOpacity < 0.999 }
    private var usesDockedInspector: Bool { paneWidth == 0 || paneWidth >= 760 }

    /// Calm, centered Claude/Codex/Antigravity-style empty state whenever no messages exist yet.
    private var isEmptyChat: Bool {
        session.activeSession.turns.isEmpty
            && session.activeSubagentID == nil
            && !showsInlinePTYDrawer
            && !showsFloatingPromptCard
    }

    private var canSwitchEmptyHarness: Bool {
        isEmptyChat && !hasLivePTY && session.mode == .nativeProtocol
    }

    private var workspaceBasename: String {
        let trimmed = session.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).lastPathComponent
    }

    private var unrecognizedPTYReason: String? {
        if case let .unrecognizedPTYPrompt(prompt) = session.pendingPrompt {
            return prompt.reason
        }
        return nil
    }

    private var showsInlinePTYDrawer: Bool {
        pane.isInlinePTYDrawerVisible || (hasLivePTY && unrecognizedPTYReason != nil)
    }

    private var pendingPermissionRequest: AgentPermissionRequest? {
        if case let .permissionApproval(request) = session.pendingPrompt {
            return request
        }
        return nil
    }

    private var showsFloatingPromptCard: Bool {
        guard let prompt = session.pendingPrompt else { return false }
        if case .unrecognizedPTYPrompt = prompt, hasLivePTY {
            // The live inline PTY drawer opens automatically instead of showing a duplicate banner.
            return false
        }
        return true
    }

    private var canvasSnapshot: CanvasDocumentSnapshot {
        // Read `revision` so Observation triggers updates on every delta.
        _ = session.revision
        _ = session.activeSession.revision
        return AgentCanvasSnapshotMapper.snapshot(from: session)
    }

    var body: some View {
        VStack(spacing: 0) {
            AgentHeaderBar(
                session: session,
                hasLivePTY: hasLivePTY,
                isInlinePTYVisible: showsInlinePTYDrawer,
                isInspectorVisible: pane.isAgentInspectorVisible,
                isZoomed: isZoomed,
                onNavigateBreadcrumb: { subagentID in
                    controller.navigateToBreadcrumb(id: subagentID)
                },
                onToggleRawPTY: {
                    appState?.toggleAgentViewMode(for: pane)
                },
                onTogglePeekPTY: {
                    appState?.toggleInlinePTYDrawer(for: pane)
                },
                onToggleInspector: {
                    appState?.toggleAgentInspector(for: pane)
                },
                onOpenChangesInspector: {
                    inspectorTab = .changes
                    if !pane.isAgentInspectorVisible {
                        appState?.toggleAgentInspector(for: pane)
                    }
                },
                onOpenAgentsInspector: {
                    inspectorTab = .agents
                    if !pane.isAgentInspectorVisible {
                        appState?.toggleAgentInspector(for: pane)
                    }
                },
                onToggleSearch: {
                    toggleFindBar()
                },
                onExitZoom: onZoomRequest
            )

            if usesDockedInspector {
                HStack(spacing: 0) {
                    mainColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if pane.isAgentInspectorVisible {
                        inspectorDrawer
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            } else {
                ZStack(alignment: .trailing) {
                    mainColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if pane.isAgentInspectorVisible {
                        Color.black.opacity(0.18)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                pane.isAgentInspectorVisible = false
                            }
                            .transition(.opacity)
                        inspectorDrawer
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            paneWidth = width
        }
        .onChange(of: paneWidth) { oldWidth, newWidth in
            if newWidth > 0, newWidth < 640, oldWidth >= 640 || oldWidth == 0, pane.isAgentInspectorVisible {
                pane.isAgentInspectorVisible = false
            }
        }
        .animation(AgentDesignTokens.panelSpring, value: pane.isAgentInspectorVisible)
        .animation(AgentDesignTokens.microSpring, value: isFindBarVisible)
        .background(isWindowTranslucent ? Color.clear : MactermTheme.bg)
        .environment(\.colorScheme, MactermTheme.colorScheme)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if !focused {
                onFocus()
            }
        })
        .onAppear {
            if focused, !showsInlinePTYDrawer {
                composerFocusTick &+= 1
            }
        }
        .onChange(of: focused) { _, isFocused in
            if isFocused, !showsInlinePTYDrawer {
                composerFocusTick &+= 1
            }
        }
        .background {
            // In-canvas ⌘F find toggle while this agent pane is focused.
            if focused {
                Button(action: toggleFindBar) { EmptyView() }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .allowsHitTesting(false)
            }
        }
        .onKeyPress(.escape) {
            handleEscape() ? .handled : .ignored
        }
    }

    private var mainColumn: some View {
        VStack(spacing: 0) {
            if isFindBarVisible {
                AgentCanvasFindBar(
                    query: $findQuery,
                    matchCount: coordinator.findMatchCount,
                    activeIndex: coordinator.findActiveIndex,
                    onNext: { coordinator.findNext() },
                    onPrevious: { coordinator.findPrevious() },
                    onClose: { closeFindBar() }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            ZStack {
                // Layer 0: Always-warm WKWebView with exact bottom clearance for the docked composer.
                VStack(spacing: 0) {
                    ZStack(alignment: .bottom) {
                        AgentCanvasWebView(
                            coordinator: coordinator,
                            snapshot: canvasSnapshot,
                            findQuery: isFindBarVisible ? findQuery : "",
                            onEvent: handleCanvasEvent
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if !isWindowTranslucent {
                            LinearGradient(
                                colors: [.clear, MactermTheme.bg],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 28)
                            .allowsHitTesting(false)
                        }

                        if !isEmptyChat, !coordinator.isAtBottom {
                            jumpToLatestButton
                                .padding(.bottom, 14)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .animation(AgentDesignTokens.microSpring, value: coordinator.isAtBottom)

                    Color.clear
                        .frame(height: isEmptyChat ? 0 : composerDockHeight)
                        .allowsHitTesting(false)
                }
                .opacity(isEmptyChat ? 0 : 1)
                .allowsHitTesting(!isEmptyChat)

                // Layer 1: Single persistent composer that sits centered when empty and glides smoothly
                // to the bottom dock the moment the conversation begins.
                VStack(spacing: 0) {
                    Spacer(minLength: 0)

                    if isEmptyChat {
                        emptyChatHeader
                            .padding(.bottom, 16)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    }

                    composerDock
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height > 0 {
                                composerDockHeight = height
                            }
                        }

                    if isEmptyChat {
                        Spacer(minLength: 0)
                        Color.clear
                            .frame(height: 36)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(AgentDesignTokens.panelSpring, value: isEmptyChat)
            }
        }
    }

    private var emptyChatHeader: some View {
        VStack(spacing: 12) {
            HStack(spacing: 9) {
                AgentDesignTokens.harnessIconView(session.harnessKind, size: 22, tint: MactermTheme.fg)
                Text(verbatim: session.harnessKind.displayName)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(MactermTheme.fg)
            }

            if canSwitchEmptyHarness {
                emptyHarnessSwitcher
            } else if !workspaceBasename.isEmpty {
                Text(verbatim: workspaceBasename)
                    .font(.terminal(size: 11.5))
                    .foregroundStyle(MactermTheme.fgDim)
            }
        }
    }

    private var emptyHarnessSwitcher: some View {
        let choices: [AgentHarnessKind] = [.codex, .claude, .antigravity]
        return HStack(spacing: 4) {
            ForEach(choices, id: \.shortName) { kind in
                let isSelected = session.harnessKind == kind
                Button {
                    appState?.switchAgentHarness(for: pane, to: kind)
                    composerFocusTick &+= 1
                } label: {
                    HStack(spacing: 5) {
                        AgentDesignTokens.harnessIconView(
                            kind,
                            size: 11.5,
                            tint: isSelected ? MactermTheme.fg : MactermTheme.fgMuted
                        )
                        Text(verbatim: kind.displayName)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? MactermTheme.fg : MactermTheme.fgMuted)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isSelected ? MactermTheme.surface : Color.clear,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(isSelected ? MactermTheme.border : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(AgentCardButtonStyle())
            }
        }
        .padding(3)
        .background(MactermTheme.surface.opacity(0.45), in: Capsule())
        .overlay(Capsule().strokeBorder(MactermTheme.border.opacity(0.7), lineWidth: 1))
    }

    private var composerDock: some View {
        VStack(spacing: 8) {
            if showsInlinePTYDrawer {
                AgentInlinePTYDrawer(
                    pane: pane,
                    reason: unrecognizedPTYReason,
                    isZoomed: isZoomed,
                    isSplit: isSplit,
                    isNonLeaderMirror: isNonLeaderMirror,
                    onFocus: onFocus,
                    onProcessExit: onProcessExit,
                    onCommandFinished: onCommandFinished,
                    onAdaptiveBackgroundChange: onAdaptiveBackgroundChange,
                    onSplitRequest: onSplitRequest,
                    onZoomRequest: onZoomRequest,
                    onOpenFullPTY: {
                        pane.isInlinePTYDrawerVisible = false
                        appState?.toggleAgentViewMode(for: pane)
                    },
                    onClose: {
                        dismissInlinePTYDrawer()
                    }
                )
            }

            if showsFloatingPromptCard, let prompt = session.pendingPrompt {
                AgentPromptCardView(
                    prompt: prompt,
                    onRespond: { response in
                        Task { await controller.respondToPrompt(response) }
                    },
                    onOpenInlinePTY: {
                        pane.isInlinePTYDrawerVisible = true
                    }
                )
                .padding(.horizontal, AgentDesignTokens.horizontalInset)
            }

            AgentComposerView(
                session: session,
                draftText: $draftText,
                attachments: $attachments,
                focusRequestTick: composerFocusTick,
                onSend: { text, attached in
                    onFocus()
                    Task {
                        await controller.sendPrompt(text, attachments: attached)
                        coordinator.scrollToBottom()
                    }
                },
                onInterrupt: {
                    Task { await controller.interrupt() }
                },
                onSelectModel: { modelID in
                    Task { await controller.selectModel(modelID) }
                },
                onSelectEffort: { effort in
                    Task { await controller.selectReasoningEffort(effort) }
                },
                onSelectApprovalPolicy: { policy in
                    Task { await controller.selectApprovalPolicy(policy) }
                },
                onRegisterFocusAction: { action in
                    pane.focusAgentComposerAction = action
                },
                hasPendingPermissionApproval: pendingPermissionRequest != nil,
                onApprovePendingPermission: {
                    approvePrimaryPermission()
                },
                onUnhandledEscape: {
                    handleEscape()
                }
            )
        }
        .animation(AgentDesignTokens.panelSpring, value: showsInlinePTYDrawer)
        .animation(AgentDesignTokens.panelSpring, value: showsFloatingPromptCard)
    }

    private var inspectorDrawer: some View {
        AgentInspectorDrawer(
            session: session,
            hasLivePTY: hasLivePTY,
            selectedTab: $inspectorTab,
            onInspectSubagent: { subagentID in
                Task { await controller.inspectSubagent(id: subagentID) }
            },
            onReturnToRoot: {
                controller.navigateBackToParent()
            },
            onUseSkill: { skillName in
                insertTokenIntoComposer("/\(skillName) ")
            },
            onUseSlashCommand: { commandName in
                let normalized = commandName.hasPrefix("/") ? commandName : "/\(commandName)"
                insertTokenIntoComposer("\(normalized) ")
            },
            onOpenFile: { path, line in
                openFileLink(path: path, line: line)
            },
            onRefreshSkills: {
                Task { await controller.refreshSkillsAndCommands() }
            },
            onCopyMarkdown: {
                copyMarkdownTranscript()
            },
            onOpenRawPTY: {
                appState?.toggleAgentViewMode(for: pane)
            },
            onTogglePeekPTY: {
                appState?.toggleInlinePTYDrawer(for: pane)
            },
            onClose: {
                pane.isAgentInspectorVisible = false
            }
        )
    }

    private func approvePrimaryPermission() {
        guard let request = pendingPermissionRequest,
              let primary = request.options.first(where: { $0.kind == .approveOnce }) ?? request.options.first
        else { return }
        Task {
            await controller.respondToPrompt(.permissionDecision(promptID: request.id, optionID: primary.id))
        }
    }

    private func handleEscape() -> Bool {
        // Deterministic multi-level Escape stack (level 1 popover handled in AgentComposerView):
        // 2. In-canvas find bar
        if isFindBarVisible {
            closeFindBar()
            return true
        }
        // 3. Pending prompt card (deny permission or dismiss question/PTY notice)
        if let prompt = session.pendingPrompt {
            let response: AgentPromptResponse = switch prompt {
            case let .permissionApproval(request):
                if let deny = request.options.first(where: { $0.kind == .deny }) {
                    .permissionDecision(promptID: request.id, optionID: deny.id)
                } else {
                    .dismissed(promptID: request.id)
                }
            case .userQuestion,
                 .unrecognizedPTYPrompt:
                .dismissed(promptID: prompt.id)
            }
            Task { await controller.respondToPrompt(response) }
            pane.isInlinePTYDrawerVisible = false
            return true
        }
        // 4. Inline PTY drawer
        if pane.isInlinePTYDrawerVisible {
            dismissInlinePTYDrawer()
            return true
        }
        // 5. Interrupt active streaming turn
        if session.activeSession.runState.isRunning {
            Task { await controller.interrupt() }
            return true
        }
        // 6. Return from drilled-in subagent transcript to parent
        if session.activeSubagentID != nil {
            controller.navigateBackToParent()
            return true
        }
        return false
    }

    // MARK: - Jump to Latest Pill

    private var jumpToLatestButton: some View {
        Button {
            coordinator.scrollToBottom()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("Jump to latest")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(MactermTheme.fg)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(MactermTheme.bg.opacity(0.88))
            )
            .overlay(
                Capsule()
                    .strokeBorder(MactermTheme.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
        }
        .buttonStyle(AgentCardButtonStyle())
    }

    // MARK: - Canvas Event Routing

    private func handleCanvasEvent(_ event: CanvasEvent) {
        switch event {
        case .ready:
            coordinator.update(snapshot: canvasSnapshot)

        case let .openLink(urlString, filePath, line, column):
            guard let target = CanvasLinkRouter.classify(
                url: urlString,
                filePath: filePath,
                line: line,
                column: column,
                workingDirectory: session.workingDirectory
            )
            else { return }
            switch target {
            case let .externalWeb(url):
                NSWorkspace.shared.open(url)
            case let .localFile(link):
                openFileLink(path: link.path, line: link.line)
            case let .mediaFile(path, _):
                coordinator.presentQuickLook(path: path)
            }

        case let .inspectSubagent(id):
            Task { await controller.inspectSubagent(id: id) }

        case .copyText:
            // `AgentCanvasCoordinator` owns the single `NSPasteboard` write; show toast only.
            appState?.presentToast(String(localized: "Copied to clipboard"))

        case let .openQuickLook(path):
            coordinator.presentQuickLook(path: path)

        case let .promptAction(promptID, decision):
            Task {
                await controller.respondToPrompt(.permissionDecision(promptID: promptID, optionID: decision))
            }

        case .toggleRawPTY:
            appState?.toggleAgentViewMode(for: pane)

        case let .invokeSkill(name):
            insertTokenIntoComposer("/\(name) ")

        case .scrollStateChanged,
             .findResults:
            break
        }
    }

    private func openFileLink(path: String, line: Int?) {
        let target: String = if let line {
            "\(path):\(line)"
        } else {
            path
        }
        let projects = projectStore?.projects ?? []
        if appState?.openClickedLink(target, in: pane, projects: projects) == true {
            return
        }
        let resolved = if path.hasPrefix("/") {
            URL(fileURLWithPath: path)
        } else {
            URL(fileURLWithPath: session.workingDirectory, isDirectory: true)
                .appendingPathComponent(path)
        }
        if FileManager.default.fileExists(atPath: resolved.path) {
            NSWorkspace.shared.open(resolved)
        } else {
            logger.debug("AgentPaneView: link target does not exist: \(resolved.path, privacy: .public)")
        }
    }

    private func insertTokenIntoComposer(_ token: String) {
        if draftText.isEmpty {
            draftText = token
        } else if draftText.hasSuffix(" ") || draftText.hasSuffix("\n") {
            draftText += token
        } else {
            draftText += " \(token)"
        }
        composerFocusTick &+= 1
    }

    private func copyMarkdownTranscript() {
        let markdown = controller.exportMarkdownTranscript()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        appState?.presentToast(String(localized: "Copied transcript as Markdown"))
    }

    private func dismissInlinePTYDrawer() {
        pane.isInlinePTYDrawerVisible = false
        if case let .unrecognizedPTYPrompt(prompt) = session.pendingPrompt {
            Task { await controller.respondToPrompt(.dismissed(promptID: prompt.id)) }
        }
        composerFocusTick &+= 1
    }

    private func toggleFindBar() {
        if isFindBarVisible {
            closeFindBar()
        } else {
            isFindBarVisible = true
        }
    }

    private func closeFindBar() {
        isFindBarVisible = false
        findQuery = ""
        coordinator.setFindQuery("")
        composerFocusTick &+= 1
    }
}

// MARK: - In-Canvas Find Bar

private struct AgentCanvasFindBar: View {
    @Binding
    var query: String
    let matchCount: Int
    let activeIndex: Int
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void

    @FocusState
    private var fieldFocused: Bool

    private var counterLabel: String {
        guard !query.isEmpty else { return "" }
        guard matchCount > 0 else { return String(localized: "0 matches") }
        let displayed = max(1, activeIndex + 1)
        return "\(displayed)/\(matchCount)"
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(MactermTheme.fgMuted)

            TextField(String(localized: "Find in conversation…"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(MactermTheme.fg)
                .focused($fieldFocused)
                .onSubmit { onNext() }
                .onExitCommand { onClose() }

            if !counterLabel.isEmpty {
                Text(verbatim: counterLabel)
                    .font(.terminal(size: 11))
                    .foregroundStyle(MactermTheme.fgMuted)
            }

            Button(action: onPrevious) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MactermTheme.fgMuted)
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)

            Button(action: onNext) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MactermTheme.fgMuted)
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MactermTheme.fgMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(MactermTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(MactermTheme.border)
                .frame(height: 1)
        }
        .onAppear { fieldFocused = true }
    }
}
