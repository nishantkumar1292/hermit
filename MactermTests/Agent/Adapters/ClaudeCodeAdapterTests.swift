import Foundation
@testable import Macterm
import Testing

@MainActor
struct ClaudeCodeAdapterTests {
    @Test
    func claude_parser_ignores_api_request_blob_and_coalesces_split_assistant_blocks() {
        var parser = ClaudeEventParser()
        let state = AgentSessionState(harnessKind: .claude, mode: .companionJSONL, workingDirectory: "/repo")

        let lines = [
            """
            {"type":"system","subtype":"init","session_id":"sess-claude-1",\
            "model":"claude-opus-4-6","slash_commands":["/compact","/review"]}
            """,
            """
            {"type":"user","uuid":"u1","sessionId":"sess-claude-1","cwd":"/repo",\
            "message":{"role":"user","content":"Edit App.swift"}}
            """,
            // CRITICAL v2.1.346 noise record carrying duplicate `message` payload: MUST be ignored!
            """
            {"type":"api-request-blob","message":{"id":"msg_dup","role":"assistant",\
            "content":[{"type":"text","text":"DUPLICATE BLOB SHOULD NOT RENDER"}]}}
            """,
            // Split assistant blocks sharing `message.id` across two JSONL lines:
            """
            {"type":"assistant","uuid":"a1","sessionId":"sess-claude-1","apiBlockIndex":0,\
            "thinkingDurationMs":1400,"message":{"id":"msg_1","model":"claude-opus-4-6",\
            "role":"assistant","content":[{"type":"thinking","thinking":"Checking App.swift"}],\
            "usage":{"input_tokens":800,"output_tokens":120,"cache_read_input_tokens":300}}}
            """,
            """
            {"type":"assistant","uuid":"a2","sessionId":"sess-claude-1","apiBlockIndex":1,\
            "message":{"id":"msg_1","model":"claude-opus-4-6","role":"assistant",\
            "content":[{"type":"tool_use","id":"toolu_edit_1","name":"Edit",\
            "input":{"file_path":"/repo/App.swift","old_string":"let a = 1","new_string":"let a = 2"}}],\
            "usage":{"input_tokens":800,"output_tokens":120}}}
            """,
            """
            {"type":"user","uuid":"u2","sessionId":"sess-claude-1","message":{"role":"user",\
            "content":[{"type":"tool_result","tool_use_id":"toolu_edit_1","content":"Edited successfully"}]}}
            """,
            """
            {"type":"assistant","uuid":"a3","sessionId":"sess-claude-1","apiBlockIndex":2,\
            "message":{"id":"msg_2","model":"claude-opus-4-6","role":"assistant",\
            "content":[{"type":"text","text":"Updated `App.swift` cleanly."}]}}
            """,
            #"{"type":"ai-title","aiTitle":"Update App constant","sessionId":"sess-claude-1"}"#,
            """
            {"type":"result","subtype":"success","is_error":false,"session_id":"sess-claude-1",\
            "total_cost_usd":0.042,"usage":{"input_tokens":100,"output_tokens":50}}
            """,
        ]

        for line in lines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }

        #expect(state.externalSessionID == "sess-claude-1")
        #expect(state.title == "Update App constant")
        #expect(state.turns.count == 1)
        #expect(!state.exportMarkdown().contains("DUPLICATE BLOB"))
        #expect(state.exportMarkdown().contains("Updated `App.swift` cleanly."))
        #expect(state.changedFiles.count == 1)
        #expect(state.changedFiles[0].path == "/repo/App.swift")
        #expect(state.changedFiles[0].additions == 1)
        #expect(state.changedFiles[0].deletions == 1)
        // Usage from msg_1 counted once (not double-counted on a2), plus result usage.
        #expect(state.totalTokenUsage.inputTokens == 900)
        #expect(state.totalTokenUsage.costUSD == 0.042)
        #expect(state.slashCommands.contains { $0.name == "/review" })
    }

    @Test
    func claude_parser_handles_partial_stream_events_and_control_request_permissions() throws {
        var parser = ClaudeEventParser()
        let state = AgentSessionState(harnessKind: .claude, mode: .nativeProtocol, workingDirectory: "/repo")
        state.beginTurn(userText: "Run tests")

        let streamLines = [
            #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}}"#,
            """
            {"type":"stream_event","event":{"type":"content_block_delta","index":0,\
            "delta":{"type":"thinking_delta","thinking":"Thinking..."}}}
            """,
            #"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"text"}}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello "}}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"world!"}}}"#,
        ]
        for line in streamLines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }
        #expect(state.exportMarkdown().contains("Hello world!"))

        let controlJSON = try #require(JSONValue.parse("""
        {"type":"control_request","request_id":"req-99","request":\
        {"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_1",\
        "input":{"command":"git push origin main"}}}
        """))
        let parsedControl = try #require(ClaudeEventParser.parseControlRequest(controlJSON))
        if case let .permissionApproval(perm) = parsedControl.prompt {
            #expect(perm.title == "Allow Bash?")
            #expect(perm.commandOrPatch.contains("git push"))
            let allowReply = ClaudeEventParser.encodeControlResponse(
                requestID: parsedControl.requestID,
                originalInput: parsedControl.rawInput,
                response: .permissionDecision(promptID: perm.id, optionID: "allow")
            )
            #expect(allowReply["response"]?["response"]?["behavior"]?.stringValue == "allow")

            let denyReply = ClaudeEventParser.encodeControlResponse(
                requestID: parsedControl.requestID,
                originalInput: parsedControl.rawInput,
                response: .permissionDecision(promptID: perm.id, optionID: "deny")
            )
            #expect(denyReply["response"]?["response"]?["behavior"]?.stringValue == "deny")
        } else {
            Issue.record("Expected permissionApproval prompt")
        }
    }

    @Test
    func claude_session_discovery_encodes_paths_and_finds_direct_and_workflow_subagents() throws {
        #expect(
            ClaudeSessionDiscovery.encodeProjectPath("/Users/nishantkumar/dev/personal/hermit")
                == "-Users-nishantkumar-dev-personal-hermit"
        )

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-claude-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectDir = root.appendingPathComponent("projects/-tmp-sample-repo")
        let sessionFile = projectDir.appendingPathComponent("sess-abc.jsonl")
        let directSubDir = projectDir.appendingPathComponent("sess-abc/subagents")
        let workflowSubDir = directSubDir.appendingPathComponent("workflows/wf_123")
        try FileManager.default.createDirectory(at: workflowSubDir, withIntermediateDirectories: true)

        try "{\"type\":\"user\",\"cwd\":\"/tmp/sample/repo\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}\n".write(
            to: sessionFile,
            atomically: true,
            encoding: .utf8
        )
        try "{\"type\":\"assistant\"}\n".write(
            to: directSubDir.appendingPathComponent("agent-a1.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        let directMeta = """
        {"toolUseId":"toolu_sub_1","agentType":"Explore","description":"Explore UI",\
        "model":"claude-haiku-4-5","finished":true}
        """ + "\n"
        try directMeta.write(
            to: directSubDir.appendingPathComponent("agent-a1.meta.json"),
            atomically: true,
            encoding: .utf8
        )
        try "{\"type\":\"assistant\"}\n".write(
            to: workflowSubDir.appendingPathComponent("agent-w1.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        try "{\"toolUseId\":\"toolu_wf_1\",\"agentType\":\"Reviewer\",\"description\":\"Review PR\",\"finished\":false}\n".write(
            to: workflowSubDir.appendingPathComponent("agent-w1.meta.json"),
            atomically: true,
            encoding: .utf8
        )

        let found = ClaudeSessionDiscovery.discoverSubagents(sessionJSONLPath: sessionFile.path)
        #expect(found.count == 2)
        let direct = try #require(found.first { $0.id == "toolu_sub_1" })
        #expect(direct.status == .done)
        #expect(direct.name == "Explore UI")
        #expect(direct.modelName == "claude-haiku-4-5")

        let workflow = try #require(found.first { $0.id == "toolu_wf_1" })
        #expect(workflow.status == .running)
        #expect(workflow.workflowID == "wf_123")
    }

    @Test
    func claude_native_start_omits_replay_user_messages_and_avoids_duplicate_turns() async throws {
        let transport = MockProcessTransport()
        let adapter = ClaudeCodeAdapter(mode: .nativeProtocol, processTransport: transport)
        let state = AgentSessionState(harnessKind: .claude, workingDirectory: "/tmp")
        let collector = Task {
            for await event in adapter.events {
                state.applyEvent(event)
            }
        }

        try await adapter.start(configuration: AgentAdapterStartConfig(
            workingDirectory: "/tmp",
            customBinaryPath: "/bin/sh"
        ))
        #expect(!transport.startedArguments.contains("--replay-user-messages"))

        try await adapter.sendPrompt("Summarize changes", attachments: [])
        transport.emitStdout("""
        {"type":"assistant","uuid":"a1","message":{"id":"m1","role":"assistant",\
        "content":[{"type":"text","text":"All changes look clean."}]}}
        """)
        transport.emitStdout("""
        {"type":"result","subtype":"success","is_error":false,"session_id":"sess-native-1"}
        """)
        for _ in 0 ..< 25 where !state.exportMarkdown().contains("All changes look clean.") {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(state.turns.count == 1)
        #expect(state.turns[0].userText == "Summarize changes")
        #expect(state.exportMarkdown().contains("All changes look clean."))

        await adapter.stop()
        collector.cancel()
    }

    @Test
    func claude_parser_sets_thinking_duration_dedups_pr_links_and_suppresses_rich_tools() {
        var parser = ClaudeEventParser()
        let state = AgentSessionState(harnessKind: .claude, mode: .companionJSONL, workingDirectory: "/repo")

        let lines = [
            """
            {"type":"user","uuid":"u1","message":{"role":"user","content":"Plan work"}}
            """,
            """
            {"type":"assistant","uuid":"a1","thinkingDurationMs":2800,\
            "message":{"id":"msg_1","role":"assistant",\
            "content":[{"type":"thinking","thinking":"Mapping steps"}]}}
            """,
            """
            {"type":"assistant","uuid":"a2","message":{"id":"msg_2","role":"assistant",\
            "content":[\
            {"type":"tool_use","id":"tu_todo","name":"TodoWrite",\
            "input":{"todos":[{"id":"1","content":"Ship fixes","status":"in_progress"}]}},\
            {"type":"tool_use","id":"tu_skill","name":"Skill","input":{"skill":"plan"}},\
            {"type":"tool_use","id":"tu_agent","name":"Agent",\
            "input":{"description":"Audit diff","subagent_type":"Explore","prompt":"Check PR"}}]}}
            """,
            """
            {"type":"user","uuid":"u2","message":{"role":"user","content":[\
            {"type":"tool_result","tool_use_id":"tu_todo","content":"ok"},\
            {"type":"tool_result","tool_use_id":"tu_skill","content":"loaded"},\
            {"type":"tool_result","tool_use_id":"tu_agent","is_error":true,"content":"timed out"}]}}
            """,
            #"{"type":"pr-link","prNumber":42,"prUrl":"https://github.com/org/repo/pull/42"}"#,
            #"{"type":"pr-link","prNumber":42,"prUrl":"https://github.com/org/repo/pull/42"}"#,
            #"{"type":"pr-link","prNumber":42,"prUrl":"https://github.com/org/repo/pull/42"}"#,
        ]

        for line in lines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }

        let blocks = state.turns[0].blocks
        let thinking = blocks.compactMap { block -> AgentThinkingBlock? in
            if case let .thinking(item) = block.content { return item }
            return nil
        }
        #expect(thinking.count == 1)
        #expect(thinking[0].durationSeconds == 2.8)
        #expect(thinking[0].summary == nil)

        // TodoWrite and Skill must NOT produce redundant standalone tool rows; failed Agent error MUST surface.
        let toolCalls = blocks.compactMap { block -> AgentToolCall? in
            if case let .toolCall(call) = block.content { return call }
            return nil
        }
        #expect(!toolCalls.contains { $0.name == "TodoWrite" })
        #expect(!toolCalls.contains { $0.name == "Skill" })
        #expect(toolCalls.contains { $0.id == "tu_agent" && $0.status == .failed })

        // Skill notice has clean text without literal backticks, and duplicate pr-link notices collapse to 1.
        let notices = blocks.compactMap { block -> AgentSystemNotice? in
            if case let .systemNotice(notice) = block.content { return notice }
            return nil
        }
        let skillNotice = notices.first { $0.level == .skillRecommendation }
        #expect(skillNotice?.message == "Active skill: /plan")
        let prNotices = notices.filter { $0.title == "Pull Request #42" }
        #expect(prNotices.count == 1)
    }

    @Test
    func claude_workflow_subagents_without_finished_flag_infer_done_from_jsonl_or_mtime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-claude-wf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectDir = root.appendingPathComponent("projects/-tmp-wf")
        let sessionFile = projectDir.appendingPathComponent("sess-wf.jsonl")
        let wfDir = projectDir.appendingPathComponent("sess-wf/subagents/workflows/wf_99")
        try FileManager.default.createDirectory(at: wfDir, withIntermediateDirectories: true)

        try "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"go\"}}\n".write(
            to: sessionFile,
            atomically: true,
            encoding: .utf8
        )

        // 1. No `finished` key in meta, JSONL ends in `type: result` -> .done.
        try "{\"type\":\"result\",\"subtype\":\"success\"}\n".write(
            to: wfDir.appendingPathComponent("agent-done1.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        try "{\"toolUseId\":\"tu_done1\",\"agentType\":\"Worker\",\"description\":\"Result Done\"}\n".write(
            to: wfDir.appendingPathComponent("agent-done1.meta.json"),
            atomically: true,
            encoding: .utf8
        )

        // 2. No `finished` key in meta, stale mtime (> 60s old) -> .done.
        let staleURL = wfDir.appendingPathComponent("agent-stale.jsonl")
        try "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[]}}\n".write(
            to: staleURL,
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-300)],
            ofItemAtPath: staleURL.path
        )
        try "{\"toolUseId\":\"tu_stale\",\"agentType\":\"Worker\",\"description\":\"Stale Done\"}\n".write(
            to: wfDir.appendingPathComponent("agent-stale.meta.json"),
            atomically: true,
            encoding: .utf8
        )

        // 3. No `finished` key in meta, fresh mtime and no completion marker -> .running.
        try "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[]}}\n".write(
            to: wfDir.appendingPathComponent("agent-live.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        try "{\"toolUseId\":\"tu_live\",\"agentType\":\"Worker\",\"description\":\"Still Running\"}\n".write(
            to: wfDir.appendingPathComponent("agent-live.meta.json"),
            atomically: true,
            encoding: .utf8
        )

        let found = ClaudeSessionDiscovery.discoverSubagents(sessionJSONLPath: sessionFile.path)
        #expect(found.first { $0.id == "tu_done1" }?.status == .done)
        #expect(found.first { $0.id == "tu_stale" }?.status == .done)
        #expect(found.first { $0.id == "tu_live" }?.status == .running)
    }

    @Test
    func claude_native_stream_events_reconcile_with_final_assistant_message_without_duplicating_blocks() {
        var parser = ClaudeEventParser()
        let state = AgentSessionState(harnessKind: .claude, mode: .nativeProtocol, workingDirectory: "/repo")
        state.beginTurn(userText: "Explain streaming")

        let lines = [
            #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_stream_1","model":"claude-opus-4-6"}}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}}"#,
            """
            {"type":"stream_event","event":{"type":"content_block_delta","index":0,\
            "delta":{"type":"thinking_delta","thinking":"Planning"}}}
            """,
            #"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"text"}}}"#,
            """
            {"type":"stream_event","event":{"type":"content_block_delta","index":1,\
            "delta":{"type":"text_delta","text":"Streamed "}}}
            """,
            """
            {"type":"stream_event","event":{"type":"content_block_delta","index":1,\
            "delta":{"type":"text_delta","text":"smoothly."}}}
            """,
            """
            {"type":"assistant","uuid":"a1","message":{"id":"msg_stream_1","model":"claude-opus-4-6","role":"assistant",\
            "content":[{"type":"thinking","thinking":"Planning"},{"type":"text","text":"Streamed smoothly."}]}}
            """,
        ]
        for line in lines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }

        let blocks = state.turns[0].blocks
        let thinkingCount = blocks.count {
            if case .thinking = $0.content { return true }
            return false
        }
        let markdownBlocks = blocks.compactMap { block -> String? in
            if case let .markdown(text) = block.content { return text }
            return nil
        }
        #expect(thinkingCount == 1)
        #expect(markdownBlocks == ["Streamed smoothly."])
    }
}
