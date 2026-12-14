import Foundation
@testable import Macterm
import SQLite3
import Testing

struct AgentSessionDiscoveryTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeHomes(under root: URL) -> AgentSessionDiscovery.Homes {
        AgentSessionDiscovery.Homes(
            claude: root.appendingPathComponent("claude").path,
            codex: root.appendingPathComponent("codex").path,
            antigravity: root.appendingPathComponent("agy").path
        )
    }

    private func executeSQL(at path: String, statements: [String]) throws {
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
            throw NSError(domain: "SQLiteTest", code: 1)
        }
        defer { sqlite3_close(db) }
        for sql in statements {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                let message = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "SQLiteTest", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
    }

    // MARK: - Claude Code

    @Test
    func claude_prefers_exact_pid_session_file_over_argv_and_preserves_safe_flags() throws {
        let root = try makeTempDir("macterm-claude-pid")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)

        let sessionsDir = URL(fileURLWithPath: homes.claude).appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let pidJSON = #"{"pid": 4242, "sessionId": "pid-live-session-99", "name": "Fix login race"}"#
        try pidJSON.write(to: sessionsDir.appendingPathComponent("4242.json"), atomically: true, encoding: .utf8)

        let context = AgentSessionDiscovery.ProcessContext(
            kind: .claude,
            pids: [4242],
            argvByPID: [4242: ["claude", "--resume", "older-argv-session", "--dangerously-skip-permissions"]],
            workingDirectory: "/tmp/repo"
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(match.isExact)
        #expect(match.session.sessionID == "pid-live-session-99")
        #expect(match.session.title == "Fix login race")
        #expect(match.session.resumeCommand == " claude --resume pid-live-session-99 --dangerously-skip-permissions")
    }

    @Test
    func claude_resolves_open_project_jsonl_and_ignores_subagent_files() throws {
        let root = try makeTempDir("macterm-claude-fd")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)

        let subagentPath = "\(homes.claude)/projects/-tmp-repo/sess-1/subagents/agent-child.jsonl"
        let mainPath = "\(homes.claude)/projects/-tmp-repo/736848ea-e359-4f8c-9e44-7f2dea2ad9b1.jsonl"
        let context = AgentSessionDiscovery.ProcessContext(
            kind: .claude,
            pids: [100],
            openFilePaths: [subagentPath, mainPath],
            workingDirectory: "/tmp/repo"
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(match.isExact)
        #expect(match.session.sessionID == "736848ea-e359-4f8c-9e44-7f2dea2ad9b1")
    }

    @Test
    func claude_argv_parses_resume_and_skips_bare_picker_flag() {
        #expect(AgentSessionDiscovery.parseClaudeArgvSessionID(["claude", "--resume", "abc-123"]) == "abc-123")
        #expect(AgentSessionDiscovery.parseClaudeArgvSessionID(["claude", "-r", "abc-123"]) == "abc-123")
        #expect(AgentSessionDiscovery.parseClaudeArgvSessionID(["claude", "--resume=abc-123"]) == "abc-123")
        #expect(AgentSessionDiscovery.parseClaudeArgvSessionID(["claude", "--session-id", "sid-9"]) == "sid-9")
        #expect(AgentSessionDiscovery.parseClaudeArgvSessionID(["claude", "--resume"]) == nil)
        #expect(AgentSessionDiscovery.parseClaudeArgvSessionID(["claude", "-r", "--model", "opus"]) == nil)
    }

    @Test
    func claude_jsonl_fallback_skips_claimed_sessions_and_matches_by_start_time() throws {
        let root = try makeTempDir("macterm-claude-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)

        let repo = root.appendingPathComponent("repo").path
        let encoded = AgentSessionDiscovery.encodeClaudeProjectPath(repo)
        let projectDir = URL(fileURLWithPath: homes.claude)
            .appendingPathComponent("projects")
            .appendingPathComponent(encoded)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let claimedFile = projectDir.appendingPathComponent("sess-claimed.jsonl")
        let unclaimedFile = projectDir.appendingPathComponent("sess-second.jsonl")
        try "{}\n".write(to: claimedFile, atomically: true, encoding: .utf8)
        try "{}\n".write(to: unclaimedFile, atomically: true, encoding: .utf8)

        let start = Date()
        let context = AgentSessionDiscovery.ProcessContext(
            kind: .claude,
            pids: [500],
            workingDirectory: repo,
            processStartDate: start,
            claimedSessionIDs: ["sess-claimed"]
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(!match.isExact)
        #expect(match.session.sessionID == "sess-second")

        // Exact-only mode refuses heuristic fallback.
        var exactContext = context
        exactContext.exactOnly = true
        #expect(AgentSessionDiscovery.discover(context: exactContext, homes: homes) == nil)
    }

    // MARK: - Codex

    @Test
    func codex_resolves_open_rollout_fd_and_skips_subagent_rollout() throws {
        let root = try makeTempDir("macterm-codex-fd")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)

        let bucket = URL(fileURLWithPath: homes.codex).appendingPathComponent("sessions/2026/12/14")
        try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: true)

        let childRollout = bucket.appendingPathComponent("rollout-2026-12-14T20-00-00-child-1.jsonl")
        try #"{"type":"session_meta","payload":{"id":"child-1","cwd":"/tmp/repo","source":{"subagent":"worker"}}}"#
            .write(to: childRollout, atomically: true, encoding: .utf8)

        let rootRollout = bucket.appendingPathComponent("rollout-2026-12-14T20-00-00-thread-root-7.jsonl")
        try #"{"type":"session_meta","payload":{"id":"thread-root-7","cwd":"/tmp/repo","source":"cli"}}"#
            .write(to: rootRollout, atomically: true, encoding: .utf8)

        let context = AgentSessionDiscovery.ProcessContext(
            kind: .codex,
            pids: [700, 701],
            argvByPID: [700: ["node", "/opt/homebrew/bin/codex", "--yolo"]],
            openFilePaths: [childRollout.path, rootRollout.path],
            workingDirectory: "/tmp/repo"
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(match.isExact)
        #expect(match.session.sessionID == "thread-root-7")
        #expect(match.session.resumeCommand == " codex resume thread-root-7 --yolo")
    }

    @Test
    func codex_argv_parses_resume_subcommand_id_and_ignores_last_flag() {
        #expect(AgentSessionDiscovery.parseCodexArgvSessionID(["codex", "resume", "019c-abc"]) == "019c-abc")
        #expect(
            AgentSessionDiscovery.parseCodexArgvSessionID([
                "node", "/opt/homebrew/bin/codex.js", "--yolo", "resume", "-m", "gpt-5", "019c-def",
            ]) == "019c-def"
        )
        #expect(AgentSessionDiscovery.parseCodexArgvSessionID(["codex", "resume", "--last"]) == nil)
        #expect(AgentSessionDiscovery.parseCodexArgvSessionID(["codex", "resume"]) == nil)
    }

    @Test
    func codex_sqlite_fallback_excludes_subagents_and_claimed_threads() throws {
        let root = try makeTempDir("macterm-codex-sqlite")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)
        let repo = root.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)

        let dbPath = URL(fileURLWithPath: homes.codex).appendingPathComponent("state_5.sqlite").path
        let nowSec = Int(Date().timeIntervalSince1970)
        let nowMs = nowSec * 1000
        try executeSQL(at: dbPath, statements: [
            """
            CREATE TABLE threads (
                id TEXT PRIMARY KEY,
                rollout_path TEXT,
                title TEXT,
                preview TEXT,
                cwd TEXT,
                archived INTEGER,
                attached_thread_parent_id TEXT,
                created_at INTEGER,
                updated_at INTEGER,
                recency_at_ms INTEGER
            );
            """,
            """
            INSERT INTO threads VALUES
            ('codex-claimed', '/tmp/r1.jsonl', 'First tab', '', '\(repo)', 0, NULL, \(nowSec), \(nowSec), \(nowMs)),
            ('codex-child', '/tmp/r2.jsonl', 'Subagent', '', '\(repo)', 0, 'codex-claimed', \(nowSec), \(nowSec), \(nowMs + 500)),
            ('codex-second', '/tmp/r3.jsonl', 'Refactor cache', '', '\(repo)', 0, NULL, \(nowSec + 1), \(nowSec + 1), \(nowMs + 1000));
            """,
        ])

        let context = AgentSessionDiscovery.ProcessContext(
            kind: .codex,
            pids: [800],
            workingDirectory: repo,
            processStartDate: Date(),
            claimedSessionIDs: ["codex-claimed"]
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(!match.isExact)
        #expect(match.session.sessionID == "codex-second")
        #expect(match.session.title == "Refactor cache")
    }

    // MARK: - Antigravity (`agy`)

    @Test
    func antigravity_resolves_open_brain_file_and_excludes_swarm_worker() throws {
        let root = try makeTempDir("macterm-agy-fd")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)

        let swarmDir = URL(fileURLWithPath: homes.antigravity)
            .appendingPathComponent("brain/coord-1/.system_generated/swarm")
        try FileManager.default.createDirectory(at: swarmDir, withIntermediateDirectories: true)
        let members = #"{"members":{"worker-1":{"role":"worker","conversation_id":"worker-conv-2"}}}"#
        try members.write(to: swarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)

        let context = AgentSessionDiscovery.ProcessContext(
            kind: .antigravity,
            pids: [900],
            argvByPID: [900: ["agy", "--dangerously-skip-permissions"]],
            openFilePaths: [
                "\(homes.antigravity)/brain/worker-conv-2/.system_generated/logs/transcript.jsonl",
                "\(homes.antigravity)/brain/coord-1/.system_generated/logs/transcript.jsonl",
            ],
            workingDirectory: "/tmp/repo"
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(match.isExact)
        #expect(match.session.sessionID == "coord-1")
        #expect(match.session.resumeCommand == " agy --resume coord-1 --dangerously-skip-permissions")
    }

    @Test
    func antigravity_argv_parses_resume_and_conversation_flags() {
        #expect(AgentSessionDiscovery.parseAntigravityArgvSessionID(["agy", "--resume", "conv-1"]) == "conv-1")
        #expect(AgentSessionDiscovery.parseAntigravityArgvSessionID(["agy", "--conversation", "conv-2"]) == "conv-2")
        #expect(AgentSessionDiscovery.parseAntigravityArgvSessionID(["agy", "-r", "conv-3"]) == "conv-3")
        #expect(AgentSessionDiscovery.parseAntigravityArgvSessionID(["agy", "--conversation=conv-4"]) == "conv-4")
        #expect(AgentSessionDiscovery.parseAntigravityArgvSessionID(["agy", "-c"]) == nil)
    }

    @Test
    func antigravity_sqlite_fallback_respects_workspace_boundaries_and_claimed_ids() throws {
        let root = try makeTempDir("macterm-agy-sqlite")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)

        let repoA = root.appendingPathComponent("app").path
        let repoAB = root.appendingPathComponent("app-v2").path
        try FileManager.default.createDirectory(atPath: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: repoAB, withIntermediateDirectories: true)

        for conv in ["agy-wrong-prefix", "agy-claimed", "agy-match"] {
            let logDir = URL(fileURLWithPath: homes.antigravity)
                .appendingPathComponent("brain/\(conv)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try "{}\n".write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        }

        let dbPath = URL(fileURLWithPath: homes.antigravity).appendingPathComponent("conversation_summaries.db").path
        let nowSec = Int(Date().timeIntervalSince1970)
        try executeSQL(at: dbPath, statements: [
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT,
                preview TEXT,
                workspace_uris TEXT,
                parent_conversation_id TEXT,
                killed INTEGER,
                last_modified_time INTEGER
            );
            """,
            """
            INSERT INTO conversation_summaries VALUES
            ('agy-wrong-prefix', 'Other repo', '', '["file://\(repoAB)"]', NULL, 0, \(nowSec + 10)),
            ('agy-claimed', 'Tab 1', '', '["file://\(repoA)"]', NULL, 0, \(nowSec + 5)),
            ('agy-match', 'Persist sessions', '', '["file://\(repoA)"]', NULL, 0, \(nowSec + 2));
            """,
        ])

        let context = AgentSessionDiscovery.ProcessContext(
            kind: .antigravity,
            pids: [950],
            workingDirectory: repoA,
            processStartDate: Date(),
            claimedSessionIDs: ["agy-claimed"]
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(!match.isExact)
        #expect(match.session.sessionID == "agy-match")
        #expect(match.session.title == "Persist sessions")
    }

    @Test
    func workspace_uris_match_handles_spaces_and_rejects_prefix_collisions() {
        let expected: Set = ["/Users/dev/My Project"]
        #expect(AgentSessionDiscovery.workspaceURIsMatch(#"["file:///Users/dev/My%20Project"]"#, expectedCWDs: expected))
        #expect(AgentSessionDiscovery.workspaceURIsMatch(#"["/Users/dev/My Project"]"#, expectedCWDs: expected))
        #expect(!AgentSessionDiscovery.workspaceURIsMatch(#"["file:///Users/dev/My%20Project%202"]"#, expectedCWDs: expected))
    }

    @Test
    func codex_multi_open_rollout_fds_prefer_matching_cwd_and_unclaimed_newest() throws {
        let root = try makeTempDir("macterm-codex-multi-fd")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)
        let repoA = root.appendingPathComponent("repo-a").path
        let repoB = root.appendingPathComponent("repo-b").path
        try FileManager.default.createDirectory(atPath: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: repoB, withIntermediateDirectories: true)

        let bucket = URL(fileURLWithPath: homes.codex).appendingPathComponent("sessions/2026/12/14")
        try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: true)

        let otherRepo = bucket.appendingPathComponent("rollout-2026-12-14T20-00-00-other-1.jsonl")
        let claimed = bucket.appendingPathComponent("rollout-2026-12-14T20-00-00-claimed-2.jsonl")
        let target = bucket.appendingPathComponent("rollout-2026-12-14T20-00-00-target-3.jsonl")
        try #"{"type":"session_meta","payload":{"id":"other-1","cwd":"\#(repoB)","source":"cli"}}"#
            .write(to: otherRepo, atomically: true, encoding: .utf8)
        try #"{"type":"session_meta","payload":{"id":"claimed-2","cwd":"\#(repoA)","source":"cli"}}"#
            .write(to: claimed, atomically: true, encoding: .utf8)
        try #"{"type":"session_meta","payload":{"id":"target-3","cwd":"\#(repoA)","source":"cli"}}"#
            .write(to: target, atomically: true, encoding: .utf8)

        let context = AgentSessionDiscovery.ProcessContext(
            kind: .codex,
            pids: [777],
            openFilePaths: [otherRepo.path, claimed.path, target.path],
            workingDirectory: repoA,
            claimedSessionIDs: ["claimed-2"]
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(match.isExact)
        #expect(match.session.sessionID == "target-3")
    }

    @Test
    func antigravity_open_brain_fd_picks_newest_root_conversation_and_skips_db_subagents() throws {
        let root = try makeTempDir("macterm-agy-multi-fd")
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = makeHomes(under: root)
        let repo = root.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)

        let oldDir = URL(fileURLWithPath: homes.antigravity).appendingPathComponent("brain/conv-old/.system_generated/logs")
        let newDir = URL(fileURLWithPath: homes.antigravity).appendingPathComponent("brain/conv-new/.system_generated/logs")
        let subDir = URL(fileURLWithPath: homes.antigravity).appendingPathComponent("brain/conv-sub/.system_generated/logs")
        for dir in [oldDir, newDir, subDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let oldFile = oldDir.appendingPathComponent("transcript.jsonl")
        let newFile = newDir.appendingPathComponent("transcript.jsonl")
        let subFile = subDir.appendingPathComponent("transcript.jsonl")
        try "{}\n".write(to: oldFile, atomically: true, encoding: .utf8)
        try "{}\n".write(to: newFile, atomically: true, encoding: .utf8)
        try "{}\n".write(to: subFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -300)], ofItemAtPath: oldFile.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10)], ofItemAtPath: newFile.path)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: subFile.path)

        let dbPath = URL(fileURLWithPath: homes.antigravity).appendingPathComponent("conversation_summaries.db").path
        let nowSec = Int(Date().timeIntervalSince1970)
        try executeSQL(at: dbPath, statements: [
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT,
                preview TEXT,
                workspace_uris TEXT,
                parent_conversation_id TEXT,
                killed INTEGER,
                last_modified_time INTEGER
            );
            """,
            """
            INSERT INTO conversation_summaries VALUES
            ('conv-old', 'Older chat', '', '["file://\(repo)"]', NULL, 0, \(nowSec - 300)),
            ('conv-new', 'Current chat', '', '["file://\(repo)"]', NULL, 0, \(nowSec - 10)),
            ('conv-sub', 'Subagent chat', '', '["file://\(repo)"]', 'conv-new', 0, \(nowSec));
            """,
        ])

        let context = AgentSessionDiscovery.ProcessContext(
            kind: .antigravity,
            pids: [999],
            openFilePaths: [
                "\(homes.antigravity)/brain/conv-old",
                "\(homes.antigravity)/brain/conv-sub",
                "\(homes.antigravity)/brain/conv-new/.user_uploaded",
            ],
            workingDirectory: repo
        )
        let match = try #require(AgentSessionDiscovery.discover(context: context, homes: homes))
        #expect(match.isExact)
        #expect(match.session.sessionID == "conv-new")
        #expect(match.session.title == "Current chat")
    }
}
