import Foundation
@testable import Macterm
import Testing

struct LauncherEnvironmentTests {
    @Test
    func aLaunchFromTheDockKeepsEveryVariable() {
        let environment = ["HOME": "/Users/me", "PATH": "/usr/bin", "NO_COLOR": "1", "PAGER": "cat"]
        #expect(LauncherEnvironment.inheritedNames(in: environment).isEmpty)
    }

    @Test
    func aLaunchFromATerminalKeepsTheUsersNoColor() {
        let environment = ["TERM": "xterm-ghostty", "COLORTERM": "truecolor", "NO_COLOR": "1"]
        #expect(LauncherEnvironment.inheritedNames(in: environment).isEmpty)
    }

    @Test
    func aLaunchFromCodexLosesWhatCodexSet() {
        let environment = [
            "NO_COLOR": "1", "TERM": "dumb", "COLORTERM": "", "PAGER": "cat", "GIT_PAGER": "cat", "GH_PAGER": "cat",
            "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "LC_CTYPE": "C.UTF-8",
            "CODEX_CI": "1", "CODEX_THREAD_ID": "t", "CODEX_SANDBOX_NETWORK_DISABLED": "1",
            "CODEX_HOME": "/Users/me/.codex", "CODEX_API_KEY": "k", "HOME": "/Users/me", "PATH": "/usr/bin",
        ]
        let kept = Set(environment.keys).subtracting(LauncherEnvironment.inheritedNames(in: environment))
        #expect(kept == ["CODEX_HOME", "CODEX_API_KEY", "HOME", "PATH"])
    }

    @Test
    func aLaunchFromClaudeCodeKeepsTheUsersSettings() {
        let environment = [
            "CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "s", "CLAUDE_CODE_ENTRYPOINT": "cli",
            "CLAUDE_CODE_USE_BEDROCK": "1", "TERM": "xterm-ghostty", "LANG": "en_US.UTF-8", "PAGER": "less",
        ]
        #expect(LauncherEnvironment.inheritedNames(in: environment) == [
            "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID",
        ])
    }
}
