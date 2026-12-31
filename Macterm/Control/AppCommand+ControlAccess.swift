import Foundation

extension AppCommand {
    /// What `macterm command run` does with a command.
    enum ControlAccess: Equatable {
        /// Runs it, as the palette does. A command that opens a sheet or a
        /// screen is one of these: the user still decides in it.
        case run
        /// Another verb does this with a target, a typed error and no dialog.
        case verb(String)
        /// Only the user runs it, for the given reason.
        case userOnly(String)
    }

    /// Exhaustive on purpose: a new command does not compile until someone
    /// decides whether an agent can run it.
    var controlAccess: ControlAccess {
        switch self {
        case .nextTab,
             .previousTab,
             .nextTabInProject,
             .previousTabInProject,
             .recentTab,
             .moveTabUp,
             .moveTabDown,
             .separateAllPanes,
             .separateCurrentPane,
             .pinTab,
             .unpinTab,
             .newScratchTab,
             .focusLeft,
             .focusRight,
             .focusUp,
             .focusDown,
             .nextPane,
             .previousPane,
             .resizeLeft,
             .resizeRight,
             .resizeUp,
             .resizeDown,
             .movePaneLeft,
             .movePaneRight,
             .movePaneUp,
             .movePaneDown,
             .capturePane,
             .copyMode,
             .explainOutput,
             .nextProject,
             .previousProject,
             .collapseAllProjects,
             .replaceProjectPathWithCurrentDir,
             .toggleSidebar,
             .toggleAgentWorkspace,
             .agentHistory,
             .agentInbox,
             .toggleProjectMemory,
             .toggleCommandPalette,
             .files,
             .settings,
             .openMactermConfig,
             .toggleQuickTerminal,
             .newAgentTask,
             .continueWithAgent,
             .shareAgentTools,
             .newRemoteProject: .run
        case .newTab: .verb("tab new")
        case .closeTab: .verb("tab close")
        case .renameTab: .verb("tab rename")
        case .closePane: .verb("pane close")
        case .splitRight,
             .splitDown,
             .splitAuto: .verb("pane split")
        case .zoomPane: .verb("pane zoom")
        case .copySessionID: .verb("pane list")
        case .openProject: .verb("project create")
        case .renameProject: .verb("project rename")
        case .removeProject: .verb("project remove")
        case .applyLayout: .verb("layout apply")
        case .saveLayout: .verb("layout save")
        case .newWindow: .verb("window new")
        case .closeWindow: .verb("window close")
        case .newDesktopWidget: .verb("widget new")
        case .reloadGhosttyConfig: .verb("config reload")
        case .toggleToolbar: .verb("setting set window.hideTitleBar")
        case .autofillPassword,
             .passwordManager: .userOnly("it uses saved passwords")
        case .readOnlyMode: .userOnly("read-only mode protects a pane from input")
        case .checkForUpdate: .userOnly("an update replaces the app")
        case .capturePaletteScreenshot: .userOnly("it needs the Screen Recording permission")
        }
    }
}
