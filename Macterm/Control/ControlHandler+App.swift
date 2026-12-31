import Foundation

/// The verbs that let a coding agent manage the app itself: its settings, its
/// commands, the ghostty config, and the agents that run in its panes.
extension ControlHandler {
    // MARK: - setting

    func settingList() -> ControlData {
        ControlData(settings: ControlSetting.all.map(settingInfo))
    }

    func settingGet(_ args: ControlArgs) throws -> ControlData {
        try ControlData(settings: [settingInfo(resolveSetting(args.name))])
    }

    func settingSet(_ args: ControlArgs) throws -> ControlData {
        let setting = try resolveSetting(args.name)
        guard let value = args.value else {
            throw ControlError(code: .badRequest, message: "\(setting.name) needs a value: \(setting.accepts)")
        }
        guard setting.write(Preferences.shared, value) else {
            throw ControlError(
                code: .badRequest,
                message: "\"\(value)\" is not a value of \(setting.name)",
                action: "use \(setting.accepts)"
            )
        }
        return ControlData(settings: [settingInfo(setting)])
    }

    func settingReset(_ args: ControlArgs) throws -> ControlData {
        let setting = try resolveSetting(args.name)
        _ = setting.write(Preferences.shared, setting.defaultValue)
        return ControlData(settings: [settingInfo(setting)])
    }

    private func resolveSetting(_ name: String?) throws -> ControlSetting {
        guard let name, !name.isEmpty else {
            throw ControlError(code: .badRequest, message: "name a setting", action: "run `macterm setting list`")
        }
        if let setting = ControlSetting.named(name) { return setting }
        if let place = ControlSetting.userOnlyPlace(for: name) {
            throw ControlError(code: .denied, message: "only the user changes \(name)", action: "ask the user to open \(place)")
        }
        throw ControlError(
            code: .notFound,
            message: "no setting \"\(name)\"",
            action: "run `macterm setting list`. The theme, colors and font are in the config file: run `macterm config show`"
        )
    }

    private func settingInfo(_ setting: ControlSetting) -> ControlSettingInfo {
        ControlSettingInfo(
            name: setting.name,
            value: setting.read(Preferences.shared),
            defaultValue: setting.defaultValue,
            type: setting.type,
            choices: setting.choices,
            minimum: setting.range?.lowerBound,
            maximum: setting.range?.upperBound,
            about: setting.about
        )
    }

    // MARK: - command

    func commandList() -> ControlData {
        ControlData(commands: AppCommand.allCases.map(commandInfo))
    }

    /// Run an app command in the front window, as the palette does.
    func commandRun(_ args: ControlArgs) throws -> ControlData {
        guard let name = args.name,
              let command = AppCommand.allCases.first(where: {
                  $0.rawValue.caseInsensitiveCompare(name) == .orderedSame
                      || $0.englishTitle.caseInsensitiveCompare(name) == .orderedSame
              })
        else {
            throw ControlError(
                code: .notFound,
                message: "no command \"\(args.name ?? "")\"",
                action: "run `macterm command list`"
            )
        }
        switch command.controlAccess {
        case let .verb(verb):
            throw ControlError(
                code: .badRequest,
                message: "\(command.rawValue) has its own command",
                action: "use `macterm \(verb)`"
            )
        case let .userOnly(reason):
            throw ControlError(
                code: .denied,
                message: "only the user runs \(command.rawValue): \(reason)",
                action: "ask the user to run \(command.englishTitle)"
            )
        case .run:
            guard let action = command.action(in: AppCommandContext(appState: appState, projectStore: projectStore)) else {
                throw ControlError(
                    code: .notFound,
                    message: "\(command.rawValue) does not apply now",
                    action: "it acts on the front window: check `macterm window list` and `macterm tab list`"
                )
            }
            action()
            return ControlData(commands: [commandInfo(command)])
        }
    }

    private func commandInfo(_ command: AppCommand) -> ControlCommandInfo {
        let (access, note): (String, String?) = switch command.controlAccess {
        case .run: ("run", nil)
        case let .verb(verb): ("verb", "macterm \(verb)")
        case let .userOnly(reason): ("user", reason)
        }
        return ControlCommandInfo(
            id: command.rawValue,
            title: command.englishTitle,
            category: command.category.rawValue,
            access: access,
            note: note
        )
    }

    // MARK: - config

    func configShow() -> ControlData {
        ControlData(config: configInfo())
    }

    /// Reload with the problems in the reply. The app's own command shows them
    /// in a modal alert, which would hold the socket until the user closes it.
    func configReload() -> ControlData {
        let result = GhosttyApp.shared.reloadConfig()
        var info = configInfo()
        info.problems = result.missingUserConfigPaths.map { "file not found: \($0)" } + result.diagnostics
        return ControlData(config: info)
    }

    func configThemes() -> ControlData {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders: [String?] = [GhosttyApp.shared.bundledThemesDirectory, home.appendingPathComponent(".config/ghostty/themes").path]
        let names = folders.compactMap(\.self).flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
        var info = configInfo()
        info.themes = Set(names.filter { !$0.hasPrefix(".") }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return ControlData(config: info)
    }

    private func configInfo() -> ControlConfigInfo {
        let selection: GhosttyConfigSelection = MactermConfig.isHermetic ? .disabled : Preferences.shared.ghosttyConfigSelection
        let files = GhosttyConfigSource(selection: selection).pathsForRawInspection
            .filter { FileManager.default.fileExists(atPath: $0) }
        let own = MactermConfigFile.defaultURL()
        return ControlConfigInfo(
            files: files,
            edit: MactermConfigFile.isListed(own, in: selection) ? own.path : files.last
        )
    }

    // MARK: - agent and color

    func agentList() async -> ControlData {
        await appState.refreshAgentsNow()
        return ControlData(agents: agentPanes().map { agentInfo($0.pane, in: $0.tab, of: $0.workspace) })
    }

    func agentRestart(_ args: ControlArgs) async throws -> ControlData {
        await appState.refreshAgentsNow()
        let (_, workspace) = try resolveWorkspace(args)
        let (tab, pane) = try resolvePane(args, in: workspace)
        try queueRestart(of: pane)
        return ControlData(agents: [agentInfo(pane, in: tab, of: workspace)])
    }

    /// Give the color back to an agent that started without it, or with
    /// `all`, to each of them. An agent that has color stays as it is.
    func colorRestore(_ args: ControlArgs) async throws -> ControlData {
        await appState.refreshAgentsNow()
        if let value = getenv("NO_COLOR"), value.pointee != 0 {
            throw ControlError(
                code: .badRequest,
                message: "Macterm itself started with NO_COLOR, so a new shell has no color too",
                action: "ask the user to remove NO_COLOR (`launchctl unsetenv NO_COLOR`, or the shell startup file) and start Macterm again"
            )
        }
        if args.all == true {
            let colorless = agentPanes().filter { Self.color(of: $0.pane) == "off" }
            // One agent that cannot restart must not stop the others: its row
            // says why.
            for entry in colorless where Self.colorProblem(entry.pane) == nil {
                appState.queueAgentRestart(entry.pane)
            }
            return ControlData(agents: colorless.map { agentInfo($0.pane, in: $0.tab, of: $0.workspace) })
        }
        let (_, workspace) = try resolveWorkspace(args)
        let (tab, pane) = try resolvePane(args, in: workspace)
        if pane.agentIcon == nil {
            throw ControlError(
                code: .notFound,
                message: "no coding agent runs in the pane",
                action: "in a shell, run `unset NO_COLOR`, or open a new tab"
            )
        }
        if let problem = Self.colorProblem(pane) {
            throw ControlError(
                code: .badRequest,
                message: problem,
                action: "remove it there (for example in ~/.zshrc), then run `macterm agent restart`"
            )
        }
        if Self.color(of: pane) != "on" { try queueRestart(of: pane) }
        return ControlData(agents: [agentInfo(pane, in: tab, of: workspace)])
    }

    private func queueRestart(of pane: Pane) throws {
        if let problem = appState.agentRestartProblem(pane) {
            throw ControlError(
                code: .badRequest,
                message: "cannot restart: \(problem)",
                action: "ask the user to quit the agent and start it in a new tab"
            )
        }
        appState.queueAgentRestart(pane)
    }

    private struct AgentPane {
        let workspace: Workspace
        let tab: TerminalTab
        let pane: Pane
    }

    private func agentPanes() -> [AgentPane] {
        let projects = [PinnedTabs.projectID, ScratchTabs.projectID] + projectStore.projects.map(\.id)
        return projects.compactMap { appState.workspaces[$0] }.flatMap { workspace in
            workspace.tabs.flatMap { tab in
                tab.splitRoot.allPanes()
                    .filter { $0.displayAgentIcon != nil && !$0.isMirror }
                    .map { AgentPane(workspace: workspace, tab: tab, pane: $0) }
            }
        }
    }

    private func agentInfo(_ pane: Pane, in tab: TerminalTab, of workspace: Workspace) -> ControlAgentInfo {
        let project = Project.synthetic(for: pane.projectID) ?? projectStore.projects.first { $0.id == pane.projectID }
        let state = if pane.isPendingAgentResume {
            "paused"
        } else if pane.awaitingInput {
            "needs-you"
        } else {
            controlState(for: pane.executionState)
        }
        return ControlAgentInfo(
            agent: AgentIcon.processNames.first { $0.value == pane.displayAgentIcon }?.key ?? "unknown",
            title: tab.sidebarTitle,
            project: project?.name,
            tabIndex: (workspace.tabs.firstIndex { $0.id == tab.id } ?? 0) + 1,
            tabID: tab.id.uuidString,
            session: pane.sessionName,
            conversation: pane.resumableAgent?.sessionID,
            state: state,
            color: Self.color(of: pane),
            restartQueued: appState.agentRestarts.entries[pane.id] != nil,
            restartProblem: pane.isPendingAgentResume ? nil : appState.agentRestartProblem(pane) ?? Self.colorProblem(pane)
        )
    }

    /// Why one more restart does not help an agent that has no color. Each
    /// restart ends the scrollback, so Macterm does not repeat it for nothing.
    private static func colorProblem(_ pane: Pane) -> String? {
        guard pane.didRestartAgent, color(of: pane) == "off" else { return nil }
        return "a restart did not bring the color back, so a shell startup file probably sets NO_COLOR or TERM"
    }

    /// `on`, `off`, or `unknown` when the environment of the agent cannot be read.
    private static func color(of pane: Pane) -> String {
        guard let pid = pane.liveForegroundPID,
              let noColor = ProcessInspector.startEnvironment(pid: pid, value: "NO_COLOR"),
              let term = ProcessInspector.startEnvironment(pid: pid, value: "TERM")
        else { return "unknown" }
        return noColor.isEmpty && term != "dumb" ? "on" : "off"
    }
}
