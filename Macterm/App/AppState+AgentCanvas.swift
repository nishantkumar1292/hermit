import AppKit
import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "AgentCanvas")

/// Bridges a live `Pane` and its `GhosttyTerminalNSView` to `AgentSessionController`
/// for Companion Mode (tailing local JSONL logs alongside a live PTY, sending
/// composer prompts into the PTY, and detecting unrecognized interactive prompts).
@MainActor
final class PanePTYBridge: PTYBridgeTransport {
    private weak var pane: Pane?

    init(pane: Pane) {
        self.pane = pane
    }

    func sendInput(_ text: String) {
        guard let view = pane?.nsView, !text.isEmpty else { return }
        _ = view.sendText(text)
        if !text.hasSuffix("\n"), !text.hasSuffix("\r") {
            _ = view.sendKey(keyCode: 36, mods: [])
        }
    }

    func sendInterrupt() {
        // Key code 8 is 'c' on US-ANSI -> sends Ctrl+C to interrupt the foreground CLI.
        _ = pane?.nsView?.sendKey(keyCode: 8, mods: [.control])
    }

    func readViewportSnapshot() -> String? {
        pane?.nsView?.readText(scrollback: false)
    }

    func readScrollbackSnapshot() -> String? {
        pane?.nsView?.readText(scrollback: true)
    }

    func isRawMode() -> Bool {
        guard let pane else { return false }
        return ProcessInspector.terminalInputIsRaw(forPane: pane)
    }

    func isReadingPassword() -> Bool {
        guard let pane else { return false }
        if pane.nsView?.detectedPasswordInput == true || pane.nsView?.passwordInput == true {
            return true
        }
        return ProcessInspector.terminalIsReadingPassword(forPane: pane)
    }

    func workingDirectory() -> String? {
        guard let pane else { return nil }
        return pane.liveLocalWorkingDirectory() ?? pane.projectPath
    }

    func foregroundCommand() -> String? {
        guard let pane else { return nil }
        return ProcessInspector.runningCommand(forPane: pane) ?? pane.foregroundProcessName
    }

    func foregroundProcessStartDate() -> Date? {
        guard let pane else { return nil }
        return ProcessInspector.foregroundProcessStartDate(forPane: pane)
    }
}

/// Identifies a specific subagent (or the pane's Inspector when `subagentID` is nil)
/// inside a tab's pane for sidebar navigation.
struct SubagentInspectionTarget {
    let projectID: UUID
    let tabID: UUID
    let paneID: UUID
    let subagentID: String?
}

/// Rich Agent Canvas lifecycle, tab creation, dual-mode toggling, and sidebar
/// subagent navigation on `AppState`.
extension AppState {
    /// Opens the New Agent Tab launcher sheet in the given window (or key window).
    func presentNewAgentTabSheet(forProjectID projectID: UUID? = nil, in window: WindowState? = nil) {
        let targetWindow = window ?? keyWindow ?? windows.first
        targetWindow?.newAgentTabProjectID = projectID ?? targetWindow?.activeProjectID ?? activeProjectID
        targetWindow?.isNewAgentTabSheetPresented = true
    }

    /// Creates a dedicated Rich Agent Canvas tab directly in `.agentCanvas` mode,
    /// starting the selected native harness adapter without spawning an unused shell.
    @discardableResult
    func createAgentTab(
        harnessKind: AgentHarnessKind,
        approvalPolicy: AgentApprovalPolicy = .onRequest,
        initialPrompt: String? = nil,
        projectID: UUID?,
        projects: [Project],
        workingDirectory: String? = nil,
        in window: WindowState? = nil
    ) -> UUID? {
        let resolvedProjectID: UUID
        let resolvedDirectory: String
        let sessionSlug: String?
        let remoteZmxPath: String?

        if let projectID,
           let configuredDir = configuredProjectDirectory(projectID: projectID, projects: projects)
        {
            resolvedProjectID = projectID
            resolvedDirectory = workingDirectory
                ?? focusedPane(for: projectID)?.liveLocalWorkingDirectory()
                ?? configuredDir
            sessionSlug = (configuredDir as NSString).lastPathComponent
            remoteZmxPath = projects.first(where: { $0.id == projectID })?.zmxPath
            if let project = projects.first(where: { $0.id == projectID }) {
                selectProject(project, in: window)
            } else if projectID == ScratchTabs.projectID {
                selectScratchTabs(in: window)
            }
        } else {
            ensureScratchWorkspace()
            resolvedProjectID = ScratchTabs.projectID
            resolvedDirectory = workingDirectory ?? ScratchTabs.fallbackRoot
            sessionSlug = "scratch"
            remoteZmxPath = nil
            selectScratchTabs(in: window)
        }

        guard let ws = workspaces[resolvedProjectID] else { return nil }
        let wasEmpty = ws.tabs.isEmpty

        let config = AgentSessionConfiguration(
            harnessKind: harnessKind,
            preferredMode: harnessKind.supportsNativeProtocol ? .nativeProtocol : .companionPTYFallback,
            workingDirectory: resolvedDirectory,
            approvalPolicy: approvalPolicy
        )

        let tab = ws.createTab(
            projectPath: resolvedDirectory,
            sessionSlug: sessionSlug,
            remoteZmxPath: remoteZmxPath,
            focus: true,
            viewMode: .agentCanvas,
            agentConfig: config
        )

        if wasEmpty, !Project.isSynthetic(resolvedProjectID) {
            (window ?? keyWindow ?? windows.first)?.expandedProjects.insert(resolvedProjectID)
        }
        if let window {
            selectTab(tab.id, projectID: resolvedProjectID, in: window)
        }

        if let pane = tab.focusedPane {
            let controller = ensureAgentController(for: pane, initialPrompt: initialPrompt)
            logger.info("""
            createAgentTab: harness=\(harnessKind.shortName, privacy: .public) \
            mode=\(controller.state.mode.rawValue, privacy: .public) \
            dir=\(resolvedDirectory, privacy: .public)
            """)
        }

        saveWorkspaces()
        return tab.id
    }

    /// Returns the pane's live `AgentSessionController`, lazily creating and starting
    /// it for either a dedicated/restored agent tab or a Ghostty pane entering
    /// Rich Companion Mode.
    ///
    /// In Companion Mode, re-checks the live foreground process so toggling
    /// `⌘⇧M` after starting or switching CLIs (`zsh` → `codex`, `claude` → `codex`)
    /// never stays locked onto a stale adapter.
    @discardableResult
    func ensureAgentController(for pane: Pane, initialPrompt: String? = nil) -> AgentSessionController {
        let prefersNative = pane.agentConfig?.preferredMode == .nativeProtocol
        let isCompanionCandidate = !prefersNative && pane.nsView != nil

        if let existing = pane.agentController {
            if isCompanionCandidate, existing.state.mode != .nativeProtocol {
                let liveKind = AgentHarnessKind(agentIcon: pane.agentIcon)
                if liveKind != existing.state.harnessKind {
                    logger.info("""
                    ensureAgentController: foreground harness changed \
                    \(existing.state.harnessKind.shortName, privacy: .public) -> \
                    \(liveKind.shortName, privacy: .public); reattaching companion
                    """)
                    Task { await existing.stop() }
                    pane.agentController = nil
                    pane.agentPTYBridge = nil
                    pane.agentConfig = nil
                } else {
                    return existing
                }
            } else {
                return existing
            }
        }

        let directory = pane.liveLocalWorkingDirectory() ?? pane.projectPath

        if isCompanionCandidate {
            // Companion Mode: attach to the running Ghostty pane without touching its surface.
            let detectedKind = pane.agentConfig?.harnessKind ?? AgentHarnessKind(agentIcon: pane.agentIcon)
            let config = pane.agentConfig ?? AgentSessionConfiguration(
                harnessKind: detectedKind,
                preferredMode: detectedKind.supportsCompanionJSONL ? .companionJSONL : .companionPTYFallback,
                workingDirectory: directory
            )
            pane.agentConfig = config
            let bridge = PanePTYBridge(pane: pane)
            pane.agentPTYBridge = bridge
            let controller = AgentSessionController(configuration: config, ptyBridge: bridge)
            pane.agentController = controller
            let liveIcon = pane.agentIcon
            Task { @MainActor [weak self] in
                await controller.attachCompanion(
                    ptyBridge: bridge,
                    detectedIcon: liveIcon,
                    workingDirectory: directory
                )
                if let initialPrompt, !initialPrompt.isEmpty {
                    await controller.sendPrompt(initialPrompt)
                }
                self?.saveWorkspaces()
            }
            return controller
        } else {
            // Dedicated Native Agent Tab (or restored agent tab resuming by externalSessionID).
            let config = pane.agentConfig ?? AgentSessionConfiguration(
                harnessKind: .codex,
                preferredMode: .nativeProtocol,
                workingDirectory: directory
            )
            pane.agentConfig = config
            let controller = AgentSessionController(configuration: config, ptyBridge: nil)
            pane.agentController = controller
            Task { @MainActor [weak self] in
                await controller.start()
                if let initialPrompt, !initialPrompt.isEmpty {
                    await controller.sendPrompt(initialPrompt)
                }
                self?.saveWorkspaces()
            }
            return controller
        }
    }

    /// Switches the harness on a brand-new empty native agent pane before its first turn.
    func switchAgentHarness(for pane: Pane, to harnessKind: AgentHarnessKind) {
        guard !pane.isMirror,
              pane.viewMode == .agentCanvas,
              pane.nsView == nil,
              let existing = pane.agentController,
              existing.state.turns.isEmpty,
              existing.state.harnessKind != harnessKind
        else { return }

        Preferences.shared.defaultAgentHarness = switch harnessKind {
        case .codex: "codex"
        case .claude: "claude"
        case .antigravity: "antigravity"
        case .acp,
             .genericPTY: "customACP"
        }

        let directory = existing.state.workingDirectory
        let approvalPolicy = existing.state.approvalPolicy
        Task { await existing.stop() }

        let nextConfig = AgentSessionConfiguration(
            harnessKind: harnessKind,
            preferredMode: harnessKind.supportsNativeProtocol ? .nativeProtocol : .companionPTYFallback,
            workingDirectory: directory,
            approvalPolicy: approvalPolicy
        )
        pane.agentConfig = nextConfig
        let nextController = AgentSessionController(configuration: nextConfig, ptyBridge: nil)
        pane.agentController = nextController
        Task { @MainActor [weak self] in
            await nextController.start()
            self?.saveWorkspaces()
        }
        saveWorkspaces()
    }

    /// Toggles `pane` between Raw Ghostty Terminal (`.terminal`) and Rich Agent
    /// Canvas (`.agentCanvas`) instantaneously with zero Ghostty surface teardown.
    func toggleAgentViewMode(for pane: Pane) {
        guard !pane.isMirror else { return }
        if pane.viewMode == .terminal {
            _ = ensureAgentController(for: pane)
            pane.isInlinePTYDrawerVisible = false
            pane.viewMode = .agentCanvas
            pane.nsView?.hiddenInLayout = true
            saveWorkspaces()
            DispatchQueue.main.async { [weak pane] in
                pane?.focusAgentComposerAction?()
            }
        } else {
            pane.isInlinePTYDrawerVisible = false
            pane.viewMode = .terminal
            pane.nsView?.hiddenInLayout = false
            saveWorkspaces()
            if let view = pane.nsView {
                FocusRestoration.restoreFocus(to: pane.id, finder: { [weak pane] in pane }, in: view.window)
            }
        }
    }

    /// Toggles the trailing Agent Inspector glass panel (`⌘⇧I`) for `pane`.
    func toggleAgentInspector(for pane: Pane) {
        guard !pane.isMirror else { return }
        if pane.viewMode == .terminal {
            _ = ensureAgentController(for: pane)
            pane.viewMode = .agentCanvas
            pane.nsView?.hiddenInLayout = true
        }
        pane.isAgentInspectorVisible.toggle()
    }

    /// Toggles the slide-up live inline PTY drawer (`⌘⇧P`) for `pane` while in Rich Agent View.
    func toggleInlinePTYDrawer(for pane: Pane) {
        guard !pane.isMirror, pane.viewMode == .agentCanvas else { return }
        // `AgentInlinePTYDrawer` mounts `TerminalSurface`, which lazily creates a
        // Ghostty `SurfaceScrollView` on first open if this dedicated agent pane
        // has not spawned a shell yet.
        pane.isInlinePTYDrawerVisible.toggle()
        if pane.isInlinePTYDrawerVisible {
            pane.nsView?.hiddenInLayout = false
        } else {
            pane.nsView?.hiddenInLayout = true
            DispatchQueue.main.async { [weak pane] in
                pane?.focusAgentComposerAction?()
            }
        }
    }

    /// Selects a tab from the sidebar and drills straight into the requested
    /// subagent or Swarm worker's rendered transcript.
    func selectAndInspectSubagent(
        _ target: SubagentInspectionTarget,
        projects: [Project],
        in window: WindowState?
    ) {
        if target.projectID == PinnedTabs.projectID {
            selectPinnedTab(target.tabID)
        } else if target.projectID == ScratchTabs.projectID {
            selectScratchTabs(in: window)
            if let window {
                selectTab(target.tabID, projectID: ScratchTabs.projectID, in: window)
            } else {
                selectTab(target.tabID, projectID: ScratchTabs.projectID)
            }
        } else if let project = projects.first(where: { $0.id == target.projectID }) {
            selectProject(project, in: window)
            if let window {
                selectTab(target.tabID, projectID: target.projectID, in: window)
            } else {
                selectTab(target.tabID, projectID: target.projectID)
            }
        }

        guard let tab = workspaces[target.projectID]?.tabs.first(where: { $0.id == target.tabID }),
              let pane = tab.splitRoot.findPane(id: target.paneID)
        else { return }

        tab.focusPane(target.paneID)
        let controller = ensureAgentController(for: pane)
        if pane.viewMode != .agentCanvas {
            pane.viewMode = .agentCanvas
            pane.nsView?.hiddenInLayout = true
        }
        if let subagentID = target.subagentID {
            Task {
                await controller.inspectSubagent(id: subagentID)
            }
        } else {
            pane.isAgentInspectorVisible = true
        }
    }
}
