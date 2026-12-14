import Foundation
@testable import Macterm
import Testing

struct ResumableAgentSessionTests {
    @Test
    func resume_commands_use_expected_cli_syntax_for_each_agent() {
        let claude = ResumableAgentSession(kind: .claude, sessionID: "736848ea-e359-4f8c-9e44-7f2dea2ad9b1")
        let codex = ResumableAgentSession(kind: .codex, sessionID: "019c1234-5678-7abc-8def-0123456789ab")
        let agy = ResumableAgentSession(kind: .antigravity, sessionID: "1cdb6040-1350-4bf5-a0b5-e48197918fcd")

        #expect(claude.resumeCommand == " claude --resume 736848ea-e359-4f8c-9e44-7f2dea2ad9b1")
        #expect(codex.resumeCommand == " codex resume 019c1234-5678-7abc-8def-0123456789ab")
        #expect(agy.resumeCommand == " agy --resume 1cdb6040-1350-4bf5-a0b5-e48197918fcd")
    }

    @Test
    func rejects_shell_metacharacters_and_flag_shaped_session_ids() {
        let badIDs = [
            "",
            "-evil",
            "--resume",
            "abc; rm -rf /",
            "abc $(whoami)",
            "abc`id`",
            "abc\nid",
            "abc def",
            "abc'def",
            String(repeating: "a", count: 129),
        ]
        for bad in badIDs {
            #expect(!ResumableAgentSession.isValidSessionID(bad))
            let session = ResumableAgentSession(kind: .claude, sessionID: bad)
            #expect(session.resumeCommand == nil)
        }

        #expect(ResumableAgentSession.isValidSessionID("auth-refactor"))
        #expect(ResumableAgentSession.isValidSessionID("sess_123:45.6"))
    }

    @Test
    func extracts_only_safe_allowlisted_flags_from_argv() {
        let claudeFlags = ResumableAgentSession.extractSafeFlags(
            kind: .claude,
            argv: [
                "claude",
                "--dangerously-skip-permissions",
                "--permission-mode", "bypassPermissions",
                "--model", "claude-opus-4-6",
                "--print",
                "$(evil)",
            ]
        )
        #expect(claudeFlags == ["--dangerously-skip-permissions", "--permission-mode", "bypassPermissions"])

        let codexFlags = ResumableAgentSession.extractSafeFlags(
            kind: .codex,
            argv: ["node", "/opt/homebrew/bin/codex", "--yolo", "--model", "gpt-5", "resume", "abc"]
        )
        #expect(codexFlags == ["--yolo"])

        let agyFlags = ResumableAgentSession.extractSafeFlags(
            kind: .antigravity,
            argv: ["agy", "--sandbox", "--mode=auto", "--dangerously-skip-permissions", "--prompt", "hi"]
        )
        #expect(agyFlags == ["--sandbox", "--mode", "auto", "--dangerously-skip-permissions"])
    }

    @Test
    func resume_command_revalidates_tampered_extra_arguments_from_disk() throws {
        let json = """
        {
          "kind": "claude",
          "sessionID": "sess-123",
          "extraArguments": ["--dangerously-skip-permissions", "; rm -rf /", "--permission-mode", "bad;cmd"]
        }
        """
        let decoded = try JSONDecoder().decode(ResumableAgentSession.self, from: Data(json.utf8))
        #expect(decoded.resumeCommand == " claude --resume sess-123 --dangerously-skip-permissions")
    }

    @Test
    func normalizes_titles_and_drops_version_strings() {
        #expect(ResumableAgentSession.normalizedTitle("  Fix   auth\nsecond line") == "Fix auth")
        #expect(ResumableAgentSession.normalizedTitle("2.1.202") == nil)
        #expect(ResumableAgentSession.normalizedTitle("   \n  ") == nil)
        let long = String(repeating: "x", count: 100)
        let normalized = ResumableAgentSession.normalizedTitle(long)
        #expect(normalized?.count == 80)
        #expect(normalized?.hasSuffix("…") == true)
    }
}
