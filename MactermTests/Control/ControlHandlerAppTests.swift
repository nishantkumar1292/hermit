import Foundation
@testable import Macterm
import Testing

/// The verbs with which an agent manages the app (`ControlHandler+App`).
@MainActor
@Suite(.serialized)
struct ControlHandlerAppTests {
    private func makeHandler() throws -> (handler: ControlHandler, app: AppState, pane: Pane) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macterm-control-app-\(UUID().uuidString)")
        let app = AppState(
            workspaceStore: WorkspaceStore(fileURL: folder.appendingPathComponent("workspaces.json")),
            projectFiles: ProjectFileStore(directoryURL: folder.appendingPathComponent("projects", isDirectory: true))
        )
        app.incubatePane = { _ in }
        app.discoverAgentSession = { _ in nil }
        let store = ProjectStore(fileURL: folder.appendingPathComponent("projects.json"))
        let project = Project(name: "demo", path: "/tmp", sortOrder: 0)
        store.add(project)
        app.selectProject(project)
        let pane = try #require(app.workspaces[project.id]?.activeTab?.focusedPane)
        return (ControlHandler(appState: app, projectStore: store), app, pane)
    }

    private func send(_ handler: ControlHandler, _ command: String, name: String? = nil, value: String? = nil) async -> ControlResponse {
        var args = ControlArgs(name: name)
        args.value = value
        return await handler.handle(ControlRequest(command: command, args: args))
    }

    // MARK: - setting

    @Test
    func each_setting_has_one_name_and_takes_its_default() {
        let names = ControlSetting.all.map(\.name)
        #expect(Set(names).count == names.count)
        for setting in ControlSetting.all {
            let before = setting.read(.shared)
            #expect(setting.write(.shared, setting.defaultValue), "\(setting.name) refuses its own default")
            #expect(setting.read(.shared) == setting.defaultValue, "\(setting.name)")
            for choice in setting.choices ?? [] {
                #expect(setting.write(.shared, choice), "\(setting.name) refuses \(choice)")
                #expect(setting.read(.shared) == choice, "\(setting.name)")
            }
            #expect(setting.write(.shared, before))
            #expect(ControlSetting.userOnlyPlace(for: setting.name) == nil, "\(setting.name) is also a setting of the user only")
        }
    }

    @Test
    func a_setting_changes_and_goes_back() async throws {
        let (handler, _, _) = try makeHandler()
        let before = Preferences.shared.windowOpacity
        defer { Preferences.shared.windowOpacity = before }
        let changed = await send(handler, "setting.set", name: "window.opacity", value: "0.5")
        #expect(changed.data?.settings?.first?.value == "0.5")
        #expect(Preferences.shared.windowOpacity == 0.5)
        let reset = await send(handler, "setting.reset", name: "window.opacity")
        #expect(reset.data?.settings?.first?.value == reset.data?.settings?.first?.defaultValue)
    }

    @Test
    func a_wrong_value_changes_nothing() async throws {
        let (handler, _, _) = try makeHandler()
        let before = Preferences.shared.windowOpacity
        for value in ["2", "-1", "nan", "clear", ""] {
            let response = await send(handler, "setting.set", name: "window.opacity", value: value)
            #expect(response.error?.code == .badRequest, "\(value)")
        }
        #expect(Preferences.shared.windowOpacity == before)
    }

    @Test
    func only_the_user_changes_passwords_and_updates() async throws {
        let (handler, _, _) = try makeHandler()
        for name in ["passwords.enabled", "updates.channel", "memory.enabled", "extensions.autoUpdate"] {
            let response = await send(handler, "setting.set", name: name, value: "on")
            #expect(response.error?.code == .denied, "\(name)")
        }
        let theme = await send(handler, "setting.set", name: "theme", value: "Dracula")
        #expect(theme.error?.code == .notFound)
        #expect(theme.error?.action?.contains("macterm config show") == true)
    }

    // MARK: - command

    @Test
    func a_command_runs_by_id_and_by_title() async throws {
        let (handler, app, _) = try makeHandler()
        let window = WindowState(activeProjectID: app.activeProjectID)
        app.registerWindow(window)
        app.noteKeyWindow(window)
        let before = window.sidebarVisible
        #expect(await send(handler, "command.run", name: "toggleSidebar").ok)
        #expect(window.sidebarVisible == !before)
        #expect(await handler.handle(ControlRequest(command: "window.list")).data?.windows?.first?.sidebarVisible == !before)
        #expect(await send(handler, "command.run", name: "Toggle Sidebar").ok)
        #expect(window.sidebarVisible == before)
    }

    @Test
    func a_command_with_its_own_verb_or_for_the_user_does_not_run() async throws {
        let (handler, app, _) = try makeHandler()
        let tabs = app.workspaces.values.flatMap(\.tabs).count
        let close = await send(handler, "command.run", name: "closeTab")
        #expect(close.error?.action == "use `macterm tab close`")
        #expect(app.workspaces.values.flatMap(\.tabs).count == tabs)
        #expect(await send(handler, "command.run", name: "autofillPassword").error?.code == .denied)
        #expect(await send(handler, "command.run", name: "readOnlyMode").error?.code == .denied)
        #expect(await send(handler, "command.run", name: "noSuchCommand").error?.code == .notFound)
    }

    /// The hint is what an agent runs next, so it must exist.
    @Test
    func each_hint_names_a_verb_of_the_cli() throws {
        for command in AppCommand.allCases {
            guard case let .verb(hint) = command.controlAccess else { continue }
            let words = hint.split(separator: " ").map(String.init)
            let help = try BundledCLI.run(Array(words.prefix(2)) + ["--help"])
            #expect(help.stdout.contains("USAGE: macterm \(words.prefix(2).joined(separator: " "))"), "\(command.rawValue): \(hint)")
            if words.count > 2 { #expect(ControlSetting.named(words[2]) != nil, "\(hint)") }
        }
    }

    // MARK: - agent and color

    @Test
    func agents_list_with_their_conversation() async throws {
        let (handler, _, pane) = try makeHandler()
        #expect(await handler.handle(ControlRequest(command: "agent.list")).data?.agents?.isEmpty == true)
        startAgent(in: pane)
        let agent = try #require(await handler.handle(ControlRequest(command: "agent.list")).data?.agents?.first)
        #expect(agent.agent == "claude")
        #expect(agent.project == "demo")
        #expect(agent.session == pane.sessionName)
        #expect(agent.conversation == "conversation-1")
        #expect(agent.restartProblem == nil)
        #expect(!agent.restartQueued)
    }

    @Test
    func color_needs_an_agent_that_can_resume() async throws {
        unsetenv("NO_COLOR")
        let (handler, app, pane) = try makeHandler()
        let request = ControlRequest(command: "color.restore", args: ControlArgs(session: pane.sessionName))
        let shell = await handler.handle(request)
        #expect(shell.error?.code == .notFound)
        #expect(shell.error?.action?.contains("unset NO_COLOR") == true)

        pane.applyForegroundRefresh(name: "claude", foregroundPID: 999_999)
        #expect(await handler.handle(request).error?.code == .badRequest)
        #expect(app.agentRestarts.entries.isEmpty)

        startAgent(in: pane)
        #expect(await handler.handle(request).data?.agents?.first?.restartQueued == true)
    }

    // MARK: - The restart queue

    @Test
    func a_restart_waits_for_the_end_of_the_turn() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let agent = ResumableAgentSession(kind: .claude, sessionID: "conversation-1")
        var entry = AgentRestartQueue.Entry(pid: 7, agent: agent, requestedAt: start, lastBusyAt: start)
        func step(after seconds: TimeInterval, pid: pid_t? = 7, typed: TimeInterval? = nil) -> AgentRestartQueue.Step {
            AgentRestartQueue.step(
                entry, pid: pid, lastTypedAt: typed.map(start.addingTimeInterval), now: start.addingTimeInterval(seconds)
            )
        }
        #expect(step(after: 1) == .wait)
        #expect(step(after: 4) == .restart)
        // The user types the next prompt.
        #expect(step(after: 10, typed: 8) == .wait)
        #expect(step(after: 30, typed: 8) == .restart)
        // Typed before the request: that was the request itself.
        #expect(step(after: 4, typed: -1) == .restart)
        // The user quit the agent, or started another one.
        #expect(step(after: 4, pid: nil) == .drop)
        #expect(step(after: 4, pid: 8) == .drop)
        entry.lastBusyAt = start.addingTimeInterval(3599)
        #expect(step(after: 3600) == .drop)
    }

    @Test
    func a_restart_keeps_the_pane_and_resumes_the_conversation() async throws {
        let (_, app, pane) = try makeHandler()
        let ended = Ended()
        app.zmx = ZmxClient(
            executableURL: { nil },
            isBundled: { true },
            killSession: { await ended.append($0) },
            killRemoteSession: { _, _, _ in },
            listSessions: { [] },
            endV1Sessions: { _ in true }
        )
        startAgent(in: pane)
        let name = pane.sessionName
        let start = Date()
        app.queueAgentRestart(pane, now: start)

        pane.executionState = .running
        app.runQueuedAgentRestarts(now: start.addingTimeInterval(60))
        #expect(app.agentRestarts.entries.count == 1, "the agent still works")

        pane.executionState = .done
        app.runQueuedAgentRestarts(now: start.addingTimeInterval(64))
        #expect(app.agentRestarts.entries.isEmpty)
        // The end of the old session must not close the pane.
        app.handleProcessExit(pane.id, projectID: pane.projectID)
        for _ in 0 ..< 400 where !pane.isPendingAgentResume {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await ended.names == [name])
        #expect(app.workspaces[pane.projectID]?.activeTab?.focusedPane === pane)
        #expect(pane.sessionName == name)
        #expect(pane.isPendingAgentResume)
        #expect(pane.resumableAgent?.resumeCommand == " claude --resume conversation-1")
        #expect(app.agentRestarts.restarting.isEmpty)
    }

    /// A new client would type the resume command into the old agent.
    @Test
    func a_session_that_does_not_end_keeps_its_pane() async throws {
        let (_, app, pane) = try makeHandler()
        let name = pane.sessionName
        app.zmx = ZmxClient(
            executableURL: { nil },
            isBundled: { true },
            killSession: { _ in },
            killRemoteSession: { _, _, _ in },
            listSessions: { [LocalSession(name: name)] },
            endV1Sessions: { _ in true }
        )
        startAgent(in: pane)
        let start = Date()
        app.queueAgentRestart(pane, now: start)
        app.runQueuedAgentRestarts(now: start.addingTimeInterval(4))
        #expect(app.agentRestarts.restarting[pane.id] != nil)
        for _ in 0 ..< 150 where !app.agentRestarts.restarting.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(app.agentRestarts.restarting.isEmpty)
        #expect(!pane.isPendingAgentResume)
        #expect(app.workspaces[pane.projectID]?.activeTab?.focusedPane === pane)
    }

    private func startAgent(in pane: Pane) {
        pane.applyForegroundRefresh(name: "claude", foregroundPID: 999_999)
        pane.updateResumableAgent(ResumableAgentSession(kind: .claude, sessionID: "conversation-1"))
    }
}

private actor Ended {
    private(set) var names: [String] = []
    func append(_ name: String) {
        names.append(name)
    }
}
