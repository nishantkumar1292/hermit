import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentUIIntegrationTests {
    // MARK: - Snapshot Mapping

    @Test
    func snapshot_mapper_maps_root_and_drilled_in_subagent_cleanly() throws {
        let root = AgentSessionState(
            harnessKind: .codex,
            mode: .nativeProtocol,
            workingDirectory: "/tmp/repo",
            externalSessionID: "thread-1",
            title: "Build Canvas",
            modelName: "gpt-5",
            reasoningEffort: .high,
            runState: .running
        )
        root.beginTurn(id: "t1", userText: "Fix parser", isStreaming: true)
        root.appendThinkingDelta("Inspecting AST", blockID: "th1", summary: "Checking AST", turnID: "t1")
        root.appendMarkdownDelta("Updated **parser** cleanly.", blockID: "m1", turnID: "t1")
        root.upsertToolCall(
            AgentToolCall(
                id: "call-1",
                name: "read_file",
                summary: "Read Parser.swift",
                status: .succeeded,
                filePaths: ["Sources/Parser.swift"]
            ),
            turnID: "t1"
        )
        root.upsertDiff(
            AgentFileDiff(
                id: "diff-1",
                path: "Sources/Parser.swift",
                unifiedDiff: "@@ -1,1 +1,2 @@\n-old\n+new\n+line"
            ),
            turnID: "t1"
        )
        root.updatePlan(
            AgentPlanChecklist(title: "Steps", items: [AgentPlanItem(id: "s1", title: "Parse", status: .done)]),
            turnID: "t1"
        )
        root.skills = [
            AgentSessionSkill(
                name: "review",
                description: "Review PR",
                sourcePath: "/tmp/SKILL.md",
                source: .project,
                isRecommended: true,
                recommendationReason: "Matched review"
            ),
        ]
        root.applyEvent(.swarmUpdated(AgentSwarmState(
            title: "Swarm Demo",
            goal: "Ship feature",
            members: [AgentSwarmMember(name: "worker-1", model: "gpt-5", status: .running, role: "builder")]
        )))

        let rootSnapshot = AgentCanvasSnapshotMapper.snapshot(from: root)
        #expect(rootSnapshot.title == "Build Canvas")
        #expect(rootSnapshot.harnessKind == "codex")
        #expect(rootSnapshot.runState == .running)
        #expect(rootSnapshot.activeSubagentName == nil)
        #expect(rootSnapshot.turns.count == 1)
        #expect(rootSnapshot.turns[0].blocks.count == 5)
        #expect(rootSnapshot.activePlan.count == 1)
        #expect(rootSnapshot.recommendedSkills.map(\.name) == ["review"])
        #expect(rootSnapshot.swarmSummary?.title == "Swarm Demo")
        #expect(rootSnapshot.swarmSummary?.activeWorkerCount == 1)

        // Drill into the mirrored swarm worker subagent.
        let subagent = try #require(root.findSubagent(id: "swarm:worker-1"))
        let nested = AgentSessionState(
            harnessKind: .codex,
            mode: .companionJSONL,
            workingDirectory: "/tmp/repo",
            title: "worker-1",
            runState: .idle
        )
        nested.beginTurn(id: "nt1", userText: "Implement task", isStreaming: false)
        nested.appendMarkdownDelta("Worker finished.", blockID: "nm1", turnID: "nt1")
        subagent.nestedSession = nested
        root.activeSubagentID = subagent.id

        let subSnapshot = AgentCanvasSnapshotMapper.snapshot(from: root)
        #expect(subSnapshot.activeSubagentName == "worker-1")
        #expect(subSnapshot.swarmSummary == nil)
        #expect(subSnapshot.turns.count == 1)
        #expect(subSnapshot.turns[0].userPrompt == "Implement task")
    }

    // MARK: - Composer Autocomplete

    @Test
    func composer_autocomplete_detects_slash_at_line_start_and_ignores_mid_line_paths() {
        let slash = "/rev"
        let slashTrigger = AgentComposerAutocomplete.detectTrigger(in: slash, cursorIndex: slash.endIndex)
        #expect(slashTrigger == .slash(query: "rev", replacementRange: slash.startIndex ..< slash.endIndex))

        let path = "Check Sources/Foo.swift"
        #expect(AgentComposerAutocomplete.detectTrigger(in: path, cursorIndex: path.endIndex) == nil)

        let mention = "Look at @Term"
        let mentionTrigger = AgentComposerAutocomplete.detectTrigger(in: mention, cursorIndex: mention.endIndex)
        if case let .fileMention(query, _) = mentionTrigger {
            #expect(query == "Term")
        } else {
            Issue.record("Expected fileMention trigger")
        }
    }

    @Test
    func composer_autocomplete_ranks_recommended_skills_and_matches_files() {
        let commands = [
            AgentSlashCommand(name: "/clear", description: "Clear conversation"),
            AgentSlashCommand(name: "/compact", description: "Compact context"),
        ]
        let skills = [
            AgentSessionSkill(
                name: "commit",
                description: "Create commit",
                sourcePath: "/tmp/a",
                source: .project,
                isRecommended: true
            ),
            AgentSessionSkill(
                name: "review",
                description: "Review code",
                sourcePath: "/tmp/b",
                source: .project,
                isRecommended: false
            ),
        ]

        let all = AgentComposerAutocomplete.slashCandidates(query: "", commands: commands, skills: skills)
        #expect(all.first?.title == "/commit")
        #expect(all.first?.isRecommended == true)

        let filtered = AgentComposerAutocomplete.slashCandidates(query: "com", commands: commands, skills: skills)
        #expect(filtered.map(\.title).contains("/commit"))
        #expect(filtered.map(\.title).contains("/compact"))

        let files = AgentComposerAutocomplete.fileCandidates(
            query: "tp",
            relativePaths: ["Macterm/Views/TerminalPane.swift", "README.md"],
            workingDirectory: "/tmp/repo"
        )
        #expect(files.first?.filename == "TerminalPane.swift")
        #expect(files.first?.fullPath == "/tmp/repo/Macterm/Views/TerminalPane.swift")
    }

    // MARK: - Pane, TabStatus, and Persistence

    @Test
    func tab_status_reflects_live_agent_session_state() {
        let pane = Pane(
            projectPath: "/tmp/repo",
            projectID: UUID(),
            viewMode: .agentCanvas,
            agentConfig: AgentSessionConfiguration(harnessKind: .claude, workingDirectory: "/tmp/repo")
        )
        let controller = AgentSessionController(
            configuration: AgentSessionConfiguration(harnessKind: .claude, workingDirectory: "/tmp/repo")
        )
        pane.agentController = controller

        #expect(pane.effectiveAgentIcon == .claude)
        #expect(TabStatus(pane: pane) == .idle)

        controller.state.applyEvent(.runStateChanged(.running))
        #expect(TabStatus(pane: pane) == .running)
        #expect(pane.needsConfirmClose)

        controller.state.applyEvent(.pendingPromptChanged(.permissionApproval(
            AgentPermissionRequest(title: "Approve bash", commandOrPatch: "rm -rf /tmp/foo")
        )))
        #expect(TabStatus(pane: pane) == .needsYou)

        controller.state.applyEvent(.pendingPromptChanged(nil))
        controller.state.applyEvent(.runStateChanged(.error("Timed out")))
        #expect(TabStatus(pane: pane) == .failed)
    }

    @Test
    func persistence_preserves_agent_canvas_pane_across_restart_and_pruning() throws {
        let projectID = UUID()
        let config = AgentSessionConfiguration(
            harnessKind: .codex,
            preferredMode: .nativeProtocol,
            workingDirectory: "/tmp/repo",
            externalSessionID: "thr_abc123",
            modelName: "gpt-5",
            reasoningEffort: .high,
            approvalPolicy: .onRequest
        )
        let tab = TerminalTab(
            projectPath: "/tmp/repo",
            projectID: projectID,
            viewMode: .agentCanvas,
            agentConfig: config
        )
        let workspace = Workspace(projectID: projectID, tabs: [tab], activeTabID: tab.id)

        let snapshots = WorkspaceSerializer.snapshot([projectID: workspace])
        let data = try JSONEncoder().encode(snapshots)
        let decoded = try JSONDecoder().decode([WorkspaceSnapshot].self, from: data)

        // Dedicated agent tabs have no local zmx session and must survive dead-session pruning.
        let restored = WorkspaceSerializer.restore(
            from: decoded,
            validIDs: [projectID],
            aliveLocalSessions: []
        )
        #expect(restored.count == 1)
        let restoredPane = try #require(restored[0].tabs.first?.splitRoot.allPanes().first)
        #expect(restoredPane.viewMode == .agentCanvas)
        #expect(restoredPane.agentConfig?.harnessKind == .codex)
        #expect(restoredPane.agentConfig?.externalSessionID == "thr_abc123")
        #expect(restoredPane.agentConfig?.modelName == "gpt-5")
        #expect(restoredPane.agentConfig?.reasoningEffort == .high)
    }

    @Test
    func new_agent_commands_have_unique_defaults_and_intent_parity() {
        let actions: [HotkeyAction] = [.newAgentTab, .toggleAgentView, .toggleAgentInspector, .toggleAgentPTYDrawer]
        for action in actions {
            #expect(HotkeyRegistry.parseShortcut(action.defaultShortcut) != nil)
            #expect(MactermKeybind(rawValue: action.rawValue) != nil)
        }
        let allDefaults = Dictionary(uniqueKeysWithValues: HotkeyAction.allCases.map { ($0.rawValue, $0.defaultShortcut) })
        let conflicts = HotkeyRegistry.conflictingActionIDs(in: allDefaults)
        for action in actions {
            #expect(!conflicts.contains(action.rawValue))
        }
    }

    @Test
    func app_state_creates_toggles_and_cleans_up_agent_canvas_pane_without_losing_state() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermit-agent-ui-test-\(UUID().uuidString).json")
        let projectsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermit-agent-ui-projects-\(UUID().uuidString)", isDirectory: true)
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermit-agent-ui-store-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: projectsDir)
            try? FileManager.default.removeItem(at: storeURL)
        }

        let appState = AppState(
            workspaceStore: WorkspaceStore(fileURL: tmp),
            projectFiles: ProjectFileStore(directoryURL: projectsDir)
        )
        appState.newTabInheritsWorkingDirectory = { false }
        appState.bellFeatures = { [] }
        let projectStore = ProjectStore(fileURL: storeURL)
        let project = Project(name: "demo", path: "/tmp", sortOrder: 0)
        projectStore.add(project)
        appState.selectProject(project)

        let tabID = try #require(appState.createAgentTab(
            harnessKind: .codex,
            approvalPolicy: .onRequest,
            projectID: project.id,
            projects: projectStore.projects
        ))
        let workspace = try #require(appState.workspaces[project.id])
        let tab = try #require(workspace.tabs.first { $0.id == tabID })
        let pane = try #require(tab.focusedPane)

        #expect(pane.viewMode == .agentCanvas)
        #expect(pane.agentController != nil)
        #expect(pane.effectiveAgentIcon == .codex)
        #expect(pane.nsView == nil)

        appState.toggleAgentInspector(for: pane)
        #expect(pane.isAgentInspectorVisible)
        appState.toggleInlinePTYDrawer(for: pane)
        #expect(pane.isInlinePTYDrawerVisible)

        // Switching to Raw Terminal and back must preserve the live controller.
        let originalController = pane.agentController
        appState.toggleAgentViewMode(for: pane)
        #expect(pane.viewMode == .terminal)
        #expect(!pane.isInlinePTYDrawerVisible)
        #expect(pane.agentController === originalController)

        appState.toggleAgentViewMode(for: pane)
        #expect(pane.viewMode == .agentCanvas)
        #expect(pane.agentController === originalController)

        pane.destroySurface()
        #expect(pane.agentController == nil)
        #expect(pane.agentPTYBridge == nil)
    }

    @Test
    func panes_to_warm_skips_background_agent_canvas_panes_and_keeps_terminal_panes() throws {
        let projectID = UUID()
        let activeTab = TerminalTab(projectPath: "/tmp/repo", projectID: projectID)
        let bgTerminalTab = TerminalTab(projectPath: "/tmp/repo", projectID: projectID)
        let bgAgentTab = TerminalTab(
            projectPath: "/tmp/repo",
            projectID: projectID,
            viewMode: .agentCanvas,
            agentConfig: AgentSessionConfiguration(harnessKind: .codex, workingDirectory: "/tmp/repo")
        )
        let workspace = Workspace(
            projectID: projectID,
            tabs: [activeTab, bgTerminalTab, bgAgentTab],
            activeTabID: activeTab.id
        )

        let toWarm = AppState.panesToWarm(in: workspace)
        let expectedTerminalPane = try #require(bgTerminalTab.focusedPane)
        let agentPane = try #require(bgAgentTab.focusedPane)
        #expect(toWarm.contains { $0.id == expectedTerminalPane.id })
        #expect(!toWarm.contains { $0.id == agentPane.id })
    }

    @Test
    func snapshot_mapper_maps_markdown_artifacts_to_document_and_keeps_streaming_turn_role_stable() throws {
        let root = AgentSessionState(
            harnessKind: .antigravity,
            mode: .nativeProtocol,
            workingDirectory: "/tmp/repo",
            runState: .running
        )
        // Turn with streaming=true and no blocks yet must already be `.assistant`
        // so token 1 does not flip turn role and force a full re-render.
        root.beginTurn(id: "t-stream", userText: "Summarize spec", isStreaming: true)
        let beforeToken = AgentCanvasSnapshotMapper.snapshot(from: root)
        #expect(beforeToken.turns.first?.role == .assistant)

        root.addMediaArtifact(
            AgentMediaArtifact(
                title: "harness-protocol-spec.md",
                kind: .markdownDoc,
                path: "/tmp/repo/harness-protocol-spec.md",
                mimeType: "text/markdown"
            ),
            turnID: "t-stream"
        )
        let afterArtifact = AgentCanvasSnapshotMapper.snapshot(from: root)
        #expect(afterArtifact.turns.first?.role == .assistant)
        let block = try #require(afterArtifact.turns.first?.blocks.first)
        if case let .mediaArtifact(artifact) = block.kind {
            #expect(artifact.kind == .document)
        } else {
            Issue.record("Expected mediaArtifact block")
        }
    }

    @Test
    func mirror_panes_ignore_inspector_and_pty_drawer_toggles() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermit-mirror-test-\(UUID().uuidString).json")
        let projectsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermit-mirror-projects-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: projectsDir)
        }
        let appState = AppState(
            workspaceStore: WorkspaceStore(fileURL: tmp),
            projectFiles: ProjectFileStore(directoryURL: projectsDir)
        )
        let sourcePane = Pane(
            projectPath: "/tmp/repo",
            projectID: UUID(),
            viewMode: .agentCanvas,
            agentConfig: AgentSessionConfiguration(harnessKind: .claude, workingDirectory: "/tmp/repo")
        )
        let mirrorPane = Pane(mirroring: sourcePane)

        appState.toggleAgentInspector(for: mirrorPane)
        appState.toggleInlinePTYDrawer(for: mirrorPane)
        #expect(!mirrorPane.isAgentInspectorVisible)
        #expect(!mirrorPane.isInlinePTYDrawerVisible)
    }
}
