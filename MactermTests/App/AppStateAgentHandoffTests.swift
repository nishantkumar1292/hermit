import Foundation
@testable import Macterm
import Testing

@MainActor
struct AppStateAgentHandoffTests {
    @Test
    func inactiveTabSuppliesTheFolderAndKeepsItsSession() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let worktree = folder.appendingPathComponent("feature branch")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = AppState(
            workspaceStore: WorkspaceStore(fileURL: folder.appendingPathComponent("workspaces.json")),
            projectFiles: ProjectFileStore(directoryURL: folder.appendingPathComponent("projects"))
        )
        let project = Project(name: "test", path: folder.path)
        app.selectProject(project)
        let workspace = try #require(app.workspaces[project.id])
        let source = try #require(workspace.activeTab)
        let pane = try #require(source.focusedPane)
        pane.ensureNSView().currentPwd = worktree.path
        #expect(!AgentHandoff.canStart(in: source))
        pane.applyForegroundRefresh(name: "agy", foregroundPID: 999_999)
        let sibling = workspace.createTab(projectPath: folder.path)
        sibling.focusedPane?.applyForegroundRefresh(name: "agy", foregroundPID: 999_998)
        let window = WindowState(activeProjectID: project.id)
        app.registerWindow(window)
        app.noteKeyWindow(window)
        let handoff = try #require(AgentHandoff(tab: source))
        #expect(handoff.source == .antigravity)
        #expect(AgentHandoff(tab: source, excerpt: "Turn 9")?.selection == "Turn 9")
        #expect(handoff.targets == [.codex, .claude])
        let file = folder.appendingPathComponent("name with 'quotes' and $(exit)")
        func send() -> Bool {
            app.continueAgent(handoff, with: .codex, delivery: (file, "Reviewed context"), in: window, projects: [project])
        }
        #expect(send())
        let destination = try #require(app.selectedTab(for: project.id, in: window))
        #expect(workspace.tabs.map(\.id) == [source.id, destination.id, sibling.id])
        #expect(source.agentTaskID == destination.agentTaskID)
        #expect(sibling.agentTaskID != destination.agentTaskID)
        let receiving = try #require(destination.focusedPane)
        #expect(receiving.projectPath == worktree.path)
        #expect(receiving.taskSteps.map(\.text) == ["Reviewed context"])
        #expect(pane.taskSteps.isEmpty)
        #expect(receiving.command == ResumableAgentKind.codex.handoffCommand)
        #expect(receiving.env == ["HERMIT_HANDOFF": file.path])
        #expect(source.focusedPane === pane)
        #expect(pane.liveForegroundPID == 999_999)
        pane.applyForegroundRefresh(name: "agy", foregroundPID: 999_997)
        #expect(!send())
        #expect(workspace.tabs.count == 3)

        receiving.applyForegroundRefresh(name: "codex", foregroundPID: 999_996)
        let next = try #require(AgentHandoff(tab: destination))
        #expect(!next.brief(context: "New context", nextStep: "").contains("Reviewed context"))
        #expect(app.continueAgent(next, with: .claude, delivery: (file, "New context"), in: window, projects: [project]))
        let last = try #require(app.selectedTab(for: project.id, in: window))
        #expect(last.agentTaskID == source.agentTaskID)
        #expect(last.focusedPane?.taskSteps.map(\.text) == ["Reviewed context", "New context"])
        #expect(receiving.taskSteps.count == 1)
    }

    @Test
    func allSixDirectionsKeepTextOutOfTheShell() throws {
        for kind in ResumableAgentKind.allCases {
            let tab = TerminalTab(projectPath: "/tmp", projectID: UUID())
            tab.focusedPane?.applyForegroundRefresh(name: kind.defaultDisplayName, foregroundPID: 999_999)
            let request = try #require(AgentHandoff(tab: tab))
            #expect(request.targets.count == 2)
            #expect(!request.targets.contains(kind))
            let marker = "'$(touch nowhere)'\n--yolo"
            #expect(request.brief(context: marker, nextStep: "").contains(marker))
            for target in request.targets {
                let command = target.handoffCommand
                #expect(!command.contains(marker))
                #expect(command.contains("$HERMIT_HANDOFF"))
                #expect(command.contains("exec " + target.defaultDisplayName + " "))
                #expect(command.contains("--prompt-interactive") == (target == .antigravity))
            }
        }
    }

    @Test
    func remoteAndPinnedPanesDoNotOfferHandoff() {
        let pinned = TerminalTab(projectPath: "/tmp", projectID: PinnedTabs.projectID)
        let remote = TerminalTab(projectPath: "host:/tmp", projectID: UUID())
        for tab in [pinned, remote] {
            tab.focusedPane?.applyForegroundRefresh(name: "agy", foregroundPID: 999_999)
            #expect(AgentHandoff(tab: tab) == nil)
        }
    }
}
