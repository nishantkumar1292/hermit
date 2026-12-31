import Foundation

/// Removes what a coding agent's shell put in the environment of the app.
///
/// `open` gives the app the environment of the process that ran it. An agent
/// such as Codex runs its commands with `NO_COLOR=1`, `TERM=dumb`,
/// `PAGER=cat` and the identity of its own session. When it opens the app
/// (after an install, for example), every pane inherits those variables.
/// Programs then print no color, `git log` does not page, and an agent that
/// starts in a pane takes itself for a child of the first one. Finder and the
/// Dock never set these variables, so the panes of a normal launch are the
/// reference.
///
/// The scrub applies only when a mark of such a shell is present. A user who
/// sets `NO_COLOR` for all apps (`launchctl setenv`), or in a shell startup
/// file, keeps it.
enum LauncherEnvironment {
    /// Variables that name an agent's session. They are never settings of the
    /// user, so one of them is the mark of an agent's shell.
    private static let sessionMarkers: Set<String> = [
        "AI_AGENT",
        "CLAUDECODE",
        "CLAUDE_CODE_CHILD_NOTES_DIR",
        "CLAUDE_CODE_CHILD_SESSION",
        "CLAUDE_CODE_ENTRYPOINT",
        "CLAUDE_CODE_EXECPATH",
        "CLAUDE_CODE_MESSAGING_SOCKET",
        "CLAUDE_CODE_MESSAGING_TOKEN",
        "CLAUDE_CODE_SESSION_ATTENDED",
        "CLAUDE_CODE_SESSION_ID",
        "CLAUDE_CODE_SSE_PORT",
        "CLAUDE_CODE_STARTER_READS_FOLDER_SETTINGS",
        "CLAUDE_PID",
        "CODEX_CI",
        "CODEX_SESSION_ID",
        "CODEX_SHELL",
        "CODEX_THREAD_ID",
    ]

    /// `CODEX_*` names that a user sets. Every other one describes a session.
    private static let codexSettings: Set<String> = ["CODEX_API_KEY", "CODEX_HOME", "CODEX_SQLITE_HOME"]

    /// Settings of a shell with no terminal, each with the value that an agent
    /// gives it. Another value is the user's own.
    private static let toolValues: [String: String] = [
        "COLORTERM": "",
        "GH_PAGER": "cat",
        "GIT_PAGER": "cat",
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "LC_CTYPE": "C.UTF-8",
        "PAGER": "cat",
        "TERM": "dumb",
    ]

    /// The names to remove from `environment`, sorted. Empty when no agent's
    /// shell opened the app. Pure.
    static func inheritedNames(in environment: [String: String]) -> [String] {
        guard environment["TERM"] == "dumb" || environment.keys.contains(where: sessionMarkers.contains) else { return [] }
        return environment.filter { name, value in
            name == "NO_COLOR" || sessionMarkers.contains(name) || toolValues[name] == value
                || (name.hasPrefix("CODEX_") && !codexSettings.contains(name))
        }.keys.sorted()
    }

    /// Call it before `ghostty_init` (`EnvironmentSetup`). Returns the names
    /// that it removed.
    @discardableResult
    static func scrub() -> [String] {
        let names = inheritedNames(in: ProcessInfo.processInfo.environment)
        for name in names {
            unsetenv(name)
        }
        return names
    }
}
