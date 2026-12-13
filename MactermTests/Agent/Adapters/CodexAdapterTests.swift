import Foundation
@testable import Macterm
import Testing

final class MockProcessTransport: ProcessTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var writtenLinesStorage: [String] = []
    private var startedArgumentsStorage: [String] = []
    private var running = false
    private let stdoutPair = AsyncStream<String>.makeStream()
    private let stderrPair = AsyncStream<String>.makeStream()
    var onWriteLine: (@Sendable (String) -> Void)?

    var stdoutLines: AsyncStream<String> { stdoutPair.stream }
    var stderrLines: AsyncStream<String> { stderrPair.stream }
    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var writtenLines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return writtenLinesStorage
    }

    var startedArguments: [String] {
        lock.lock()
        defer { lock.unlock() }
        return startedArgumentsStorage
    }

    func start(
        executablePath _: String,
        arguments: [String],
        workingDirectory _: String,
        environment _: [String: String]
    ) throws {
        lock.lock()
        startedArgumentsStorage = arguments
        running = true
        lock.unlock()
    }

    func writeLine(_ line: String) throws {
        lock.lock()
        writtenLinesStorage.append(line)
        let handler = onWriteLine
        lock.unlock()
        handler?(line)
    }

    func emitStdout(_ line: String) {
        stdoutPair.continuation.yield(line)
    }

    func sendInterrupt() {}

    func terminate() {
        lock.lock()
        running = false
        lock.unlock()
        stdoutPair.continuation.finish()
        stderrPair.continuation.finish()
    }
}

@MainActor
struct CodexAdapterTests {
    @Test
    func codex_jsonrpc_client_works_without_jsonrpc_version_field() async throws {
        let transport = MockProcessTransport()
        transport.onWriteLine = { line in
            guard let json = JSONValue.parse(line),
                  let id = json["id"]?.int64Value,
                  let method = json["method"]?.stringValue
            else { return }
            if method == "initialize" {
                transport.emitStdout("{\"id\":\(id),\"result\":{\"userAgent\":\"codex-cli/0.177.3\"}}")
            }
        }

        let client = JSONRPCStdioClient(transport: transport, includeJSONRPCField: false)
        try client.start(executablePath: "/bin/true", arguments: [], workingDirectory: "/tmp", environment: [:])

        let result = try await client.sendRequest(method: "initialize", params: CodexProtocolCodec.initializeParams())
        #expect(result["userAgent"]?.stringValue == "codex-cli/0.177.3")
        try client.sendNotification(method: "initialized")

        let firstWritten = try #require(transport.writtenLines.first)
        #expect(!firstWritten.contains("\"jsonrpc\""))
        #expect(transport.writtenLines.last == "{\"method\":\"initialized\"}")
        client.stop()
    }

    @Test
    func codex_v2_codec_parses_streaming_deltas_items_diffs_plans_subagents_and_approvals() throws {
        let state = AgentSessionState(harnessKind: .codex, workingDirectory: "/repo")
        let notifications: [(String, String)] = [
            ("thread/started", #"{"thread":{"id":"thr_01","name":"Refactor Canvas"}}"#),
            ("turn/started", #"{"threadId":"thr_01","turn":{"id":"turn_01","status":"inProgress","items":[]}}"#),
            (
                "item/reasoning/summaryTextDelta",
                #"{"threadId":"thr_01","turnId":"turn_01","itemId":"r1","summaryIndex":0,"delta":"Checking tests"}"#
            ),
            ("item/agentMessage/delta", #"{"threadId":"thr_01","turnId":"turn_01","itemId":"m1","delta":"Updated **Canvas**."}"#),
            (
                "item/completed",
                """
                {"threadId":"thr_01","turnId":"turn_01","item":{"id":"cmd1","type":"commandExecution",\
                "command":"swift test","commandActions":[{"type":"unknown","command":"swift test"}],\
                "cwd":"/repo","status":"completed","exitCode":0,"durationMs":420,"aggregatedOutput":"ok"}}
                """
            ),
            (
                "item/completed",
                """
                {"threadId":"thr_01","turnId":"turn_01","item":{"id":"fc1","type":"fileChange",\
                "status":"completed","changes":[{"path":"Sources/App.swift","kind":{"type":"update"},\
                "diff":"--- a/Sources/App.swift\\n+++ b/Sources/App.swift\\n@@ -1 +1 @@\\n-old\\n+new"}]}}
                """
            ),
            (
                "item/completed",
                """
                {"threadId":"thr_01","turnId":"turn_01","item":{"id":"ca1","type":"collabAgentToolCall",\
                "tool":"spawnAgent","status":"inProgress","senderThreadId":"thr_01",\
                "receiverThreadIds":["thr_sub_1"],\
                "agentsStates":{"thr_sub_1":{"status":"running","message":"Auditing"}},"model":"gpt-5.4"}}
                """
            ),
            (
                "turn/plan/updated",
                """
                {"threadId":"thr_01","turnId":"turn_01","explanation":"Rollout",\
                "plan":[{"step":"Write codec","status":"completed"},{"step":"Run tests","status":"inProgress"}]}
                """
            ),
            (
                "thread/tokenUsage/updated",
                """
                {"threadId":"thr_01","turnId":"turn_01","tokenUsage":{\
                "last":{"inputTokens":400,"outputTokens":100,"cachedInputTokens":50,"reasoningOutputTokens":25,"totalTokens":500},\
                "total":{"inputTokens":400,"outputTokens":100,"cachedInputTokens":50,"reasoningOutputTokens":25,"totalTokens":500}}}
                """
            ),
            ("turn/completed", #"{"threadId":"thr_01","turn":{"id":"turn_01","status":"completed","items":[]}}"#),
        ]

        for (method, rawParams) in notifications {
            let params = try #require(JSONValue.parse(rawParams))
            for event in CodexProtocolCodec.parseNotification(method: method, params: params, fallbackTurnID: nil) {
                state.applyEvent(event)
            }
        }

        #expect(state.externalSessionID == "thr_01")
        #expect(state.title == "Refactor Canvas")
        #expect(state.runState == .idle)
        #expect(state.changedFiles.count == 1)
        #expect(state.changedFiles[0].path == "Sources/App.swift")
        #expect(state.activePlan.count == 2)
        #expect(state.activePlan[0].status == .done)
        #expect(state.subagents.count == 1)
        #expect(state.subagents[0].id == "thr_sub_1")
        #expect(state.totalTokenUsage.inputTokens == 400)

        // Verify approval and user-input server request parsing and response encoding.
        let approvalParams = try #require(JSONValue.parse("""
        {"threadId":"thr_01","turnId":"turn_01","itemId":"cmd2","startedAtMs":1000,\
        "command":"rm -rf build","reason":"Clean build dir"}
        """))
        let approval = CodexProtocolCodec.parseServerRequest(
            id: .int(7),
            method: "item/commandExecution/requestApproval",
            params: approvalParams
        )
        if case let .permissionApproval(req) = approval {
            #expect(req.commandOrPatch == "rm -rf build")
            let encoded = CodexProtocolCodec.encodeServerResponse(
                method: "item/commandExecution/requestApproval",
                response: .permissionDecision(promptID: req.id, optionID: "acceptForSession")
            )
            #expect(encoded["decision"]?.stringValue == "acceptForSession")
        } else {
            Issue.record("Expected permissionApproval prompt")
        }

        let inputParams = try #require(JSONValue.parse("""
        {"threadId":"thr_01","turnId":"turn_01","itemId":"u1","isBlocking":true,\
        "questions":[{"id":"q1","header":"Mode","question":"Pick build mode",\
        "options":[{"label":"Debug","description":"Fast"},{"label":"Release","description":"Optimized"}]}]}
        """))
        let userInput = CodexProtocolCodec.parseServerRequest(
            id: .int(8),
            method: "item/tool/requestUserInput",
            params: inputParams
        )
        if case let .userQuestion(req) = userInput {
            #expect(req.questions.count == 1)
            let encoded = CodexProtocolCodec.encodeServerResponse(
                method: "item/tool/requestUserInput",
                response: .questionAnswers(promptID: req.id, answers: ["q1": ["Debug"]])
            )
            #expect(encoded["answers"]?["q1"]?["answers"]?[0]?.stringValue == "Debug")
        } else {
            Issue.record("Expected userQuestion prompt")
        }
    }

    @Test
    func codex_rollout_parser_prefers_item_completed_and_skips_developer_response_items() {
        var parser = CodexRolloutParser()
        let state = AgentSessionState(harnessKind: .codex, mode: .companionJSONL, workingDirectory: "/repo")

        let lines = [
            #"{"timestamp":"2026-12-13T10:00:00Z","type":"session_meta","payload":{"id":"thr_rollout_1","cwd":"/repo"}}"#,
            #"{"timestamp":"2026-12-13T10:00:01Z","type":"turn_context","payload":{"turn_id":"t1","model":"gpt-5.4","effort":"high"}}"#,
            // Raw response_item developer message must NOT leak into timeline or duplicate turns.
            """
            {"timestamp":"2026-12-13T10:00:01Z","type":"response_item",\
            "payload":{"type":"message","role":"developer",\
            "content":[{"type":"input_text","text":"SECRET SYSTEM INSTRUCTIONS"}]}}
            """,
            """
            {"timestamp":"2026-12-13T10:00:02Z","type":"event_msg",\
            "payload":{"type":"item_completed","turn_id":"t1",\
            "item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"Explain diff"}]}}}
            """,
            """
            {"timestamp":"2026-12-13T10:00:03Z","type":"event_msg",\
            "payload":{"type":"item_completed","turn_id":"t1",\
            "item":{"type":"Reasoning","id":"r1","summary_text":["Inspecting git diff"]}}}
            """,
            """
            {"timestamp":"2026-12-13T10:00:04Z","type":"event_msg",\
            "payload":{"type":"item_completed","turn_id":"t1",\
            "item":{"type":"AgentMessage","id":"a1","content":[{"type":"Text","text":"Here is the summary."}]}}}
            """,
            """
            {"timestamp":"2026-12-13T10:00:05Z","type":"event_msg",\
            "payload":{"type":"item_completed","turn_id":"t1",\
            "item":{"type":"ImageView","id":"img1","path":"/tmp/diagram.png"}}}
            """,
            #"{"timestamp":"2026-12-13T10:00:06Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}}"#,
        ]

        for line in lines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }

        #expect(state.externalSessionID == "thr_rollout_1")
        #expect(state.modelName == "gpt-5.4")
        #expect(state.reasoningEffort == .high)
        #expect(state.turns.count == 1)
        #expect(state.turns[0].userText == "Explain diff")
        #expect(!state.exportMarkdown().contains("SECRET SYSTEM INSTRUCTIONS"))
        #expect(state.exportMarkdown().contains("Here is the summary."))
        #expect(state.turns[0].blocks.contains {
            if case let .mediaArtifact(art) = $0.content {
                return art.kind == .image && art.path == "/tmp/diagram.png"
            }
            return false
        })
    }

    @Test
    func codex_native_adapter_completes_handshake_turn_and_approval_round_trip() async throws {
        let transport = MockProcessTransport()
        transport.onWriteLine = { line in
            guard let json = JSONValue.parse(line),
                  let method = json["method"]?.stringValue,
                  let id = json["id"]?.int64Value
            else { return }
            switch method {
            case "initialize":
                transport.emitStdout("{\"id\":\(id),\"result\":{\"userAgent\":\"codex-cli/0.177.3\"}}")
            case "model/list":
                transport.emitStdout("""
                {"id":\(id),"result":{"data":[{"id":"gpt-5.4","model":"gpt-5.4",\
                "displayName":"GPT-5.4","description":"Latest","hidden":false,"isDefault":true,\
                "defaultReasoningEffort":"high",\
                "supportedReasoningEfforts":[{"reasoningEffort":"medium","description":"Balanced"},\
                {"reasoningEffort":"high","description":"Deep"}]}]}}
                """)
            case "thread/start":
                transport.emitStdout("""
                {"id":\(id),"result":{"thread":{"id":"thr_live_1","turns":[]},\
                "cwd":"/tmp","model":"gpt-5.4","modelProvider":"openai",\
                "approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"workspaceWrite"}}}
                """)
            case "turn/start":
                transport.emitStdout("""
                {"id":\(id),"result":{"turn":{"id":"turn_live_1","status":"inProgress","items":[]}}}
                """)
                transport.emitStdout("""
                {"id":900,"method":"item/commandExecution/requestApproval",\
                "params":{"threadId":"thr_live_1","turnId":"turn_live_1","itemId":"cmd_9",\
                "startedAtMs":1,"command":"swift test"}}
                """)
                transport.emitStdout("""
                {"method":"item/agentMessage/delta",\
                "params":{"threadId":"thr_live_1","turnId":"turn_live_1",\
                "itemId":"msg_9","delta":"All tests green."}}
                """)
                transport.emitStdout("""
                {"method":"turn/completed",\
                "params":{"threadId":"thr_live_1","turn":{"id":"turn_live_1","status":"completed","items":[]}}}
                """)
            default:
                transport.emitStdout("{\"id\":\(id),\"result\":{}}")
            }
        }

        let adapter = CodexAdapter(mode: .nativeProtocol, processTransport: transport)
        let state = AgentSessionState(harnessKind: .codex, workingDirectory: "/tmp")
        let collector = Task {
            for await event in adapter.events {
                state.applyEvent(event)
            }
        }

        try await adapter.start(configuration: AgentAdapterStartConfig(
            workingDirectory: "/tmp",
            customBinaryPath: "/bin/sh"
        ))
        try await adapter.sendPrompt("Run unit tests", attachments: [])
        for _ in 0 ..< 25 where state.pendingPrompt == nil || !state.exportMarkdown().contains("All tests green.") {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(state.externalSessionID == "thr_live_1")
        #expect(state.availableModels.contains { $0.id == "gpt-5.4" })
        #expect(state.exportMarkdown().contains("All tests green."))
        if case let .permissionApproval(req) = state.pendingPrompt {
            try await adapter.respond(to: .permissionDecision(promptID: req.id, optionID: "accept"))
        } else {
            Issue.record("Expected pending command approval request")
        }

        let decisionReply = transport.writtenLines.last { $0.contains("\"id\":900") }
        #expect(decisionReply?.contains("\"decision\":\"accept\"") == true)

        await adapter.stop()
        collector.cancel()
    }

    @Test
    func codex_native_prompt_reconciles_turn_started_and_user_message_into_single_turn() async throws {
        let transport = MockProcessTransport()
        transport.onWriteLine = { line in
            guard let json = JSONValue.parse(line),
                  let method = json["method"]?.stringValue,
                  let id = json["id"]?.int64Value
            else { return }
            switch method {
            case "initialize":
                transport.emitStdout("{\"id\":\(id),\"result\":{\"userAgent\":\"codex-cli/0.177.3\"}}")
            case "model/list":
                transport.emitStdout("{\"id\":\(id),\"result\":{\"data\":[]}}")
            case "thread/start":
                transport.emitStdout("""
                {"id":\(id),"result":{"thread":{"id":"thr_dup_1","turns":[]},\
                "cwd":"/tmp","model":"gpt-5.4","approvalPolicy":"on-request"}}
                """)
            case "turn/start":
                transport.emitStdout("""
                {"id":\(id),"result":{"turn":{"id":"turn_srv_1","status":"inProgress","items":[]}}}
                """)
                transport.emitStdout("""
                {"method":"turn/started","params":{"threadId":"thr_dup_1",\
                "turn":{"id":"turn_srv_1","status":"inProgress","items":[]}}}
                """)
                transport.emitStdout("""
                {"method":"item/started","params":{"threadId":"thr_dup_1","turnId":"turn_srv_1",\
                "item":{"id":"u_item_1","type":"userMessage","content":[{"type":"text","text":"Explain Swift 6"}]}}}
                """)
                transport.emitStdout("""
                {"method":"item/completed","params":{"threadId":"thr_dup_1","turnId":"turn_srv_1",\
                "item":{"id":"u_item_1","type":"userMessage","content":[{"type":"text","text":"Explain Swift 6"}]}}}
                """)
                transport.emitStdout("""
                {"method":"item/agentMessage/delta","params":{"threadId":"thr_dup_1","turnId":"turn_srv_1",\
                "itemId":"m_1","delta":"Strict concurrency ensures data-race safety."}}
                """)
                transport.emitStdout("""
                {"method":"turn/completed","params":{"threadId":"thr_dup_1",\
                "turn":{"id":"turn_srv_1","status":"completed","items":[]}}}
                """)
            default:
                transport.emitStdout("{\"id\":\(id),\"result\":{}}")
            }
        }

        let adapter = CodexAdapter(mode: .nativeProtocol, processTransport: transport)
        let state = AgentSessionState(harnessKind: .codex, workingDirectory: "/tmp")
        let collector = Task {
            for await event in adapter.events {
                state.applyEvent(event)
            }
        }

        try await adapter.start(configuration: AgentAdapterStartConfig(
            workingDirectory: "/tmp",
            customBinaryPath: "/bin/sh"
        ))
        try await adapter.sendPrompt("Explain Swift 6", attachments: [])
        for _ in 0 ..< 25 where state.runState != .idle || !state.exportMarkdown().contains("Strict concurrency") {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(state.turns.count == 1)
        #expect(state.turns[0].id == "turn_srv_1")
        #expect(state.turns[0].userText == "Explain Swift 6")
        #expect(state.exportMarkdown().contains("Strict concurrency ensures data-race safety."))

        await adapter.stop()
        collector.cancel()
    }

    @Test
    func codex_rollout_and_native_token_usage_use_authoritative_totals_without_overcount() throws {
        var parser = CodexRolloutParser()
        let state = AgentSessionState(harnessKind: .codex, mode: .companionJSONL, workingDirectory: "/repo")

        let lines = [
            #"{"timestamp":"2026-12-13T10:00:00Z","type":"turn_context","payload":{"turn_id":"t1","model":"gpt-5.4"}}"#,
            """
            {"timestamp":"2026-12-13T10:00:01Z","type":"event_msg",\
            "payload":{"type":"token_count","info":{\
            "total_token_usage":{"input_tokens":5000,"output_tokens":200,"cached_input_tokens":1000},\
            "last_token_usage":{"input_tokens":5000,"output_tokens":200,"cached_input_tokens":1000}}}}
            """,
            """
            {"timestamp":"2026-12-13T10:00:02Z","type":"event_msg",\
            "payload":{"type":"token_count","info":{\
            "total_token_usage":{"input_tokens":12000,"output_tokens":550,"cached_input_tokens":4000},\
            "last_token_usage":{"input_tokens":7000,"output_tokens":350,"cached_input_tokens":3000}}}}
            """,
            // Legacy/cumulative token_usage_record arriving alongside token_count must NOT double-count.
            """
            {"timestamp":"2026-12-13T10:00:03Z","type":"token_usage_record",\
            "payload":{"turn_id":"t1","turn_token_usage":{"input_tokens":12000,"output_tokens":550}}}
            """,
        ]

        for line in lines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }

        #expect(state.totalTokenUsage.inputTokens == 12000)
        #expect(state.totalTokenUsage.outputTokens == 550)
        #expect(state.totalTokenUsage.cachedInputTokens == 4000)

        // Native thread/tokenUsage/updated notifications must also replace totals rather than summing.
        let tick1 = try #require(JSONValue.parse("""
        {"threadId":"thr_1","turnId":"t1","tokenUsage":{\
        "last":{"inputTokens":300,"outputTokens":50},"total":{"inputTokens":15000,"outputTokens":700}}}
        """))
        let tick2 = try #require(JSONValue.parse("""
        {"threadId":"thr_1","turnId":"t1","tokenUsage":{\
        "last":{"inputTokens":400,"outputTokens":80},"total":{"inputTokens":15400,"outputTokens":780}}}
        """))
        for params in [tick1, tick2] {
            for event in CodexProtocolCodec.parseNotification(method: "thread/tokenUsage/updated", params: params, fallbackTurnID: "t1") {
                state.applyEvent(event)
            }
        }
        #expect(state.totalTokenUsage.inputTokens == 15400)
        #expect(state.totalTokenUsage.outputTokens == 780)
    }

    @Test
    func codex_session_discovery_ignores_older_rollouts_when_created_after_filter_is_set() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-discovery-\(UUID().uuidString)", isDirectory: true)
        let sessionsDir = root.appendingPathComponent("sessions/2026/12/13", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let oldFile = sessionsDir.appendingPathComponent("rollout-2026-12-12T21-47-53-old-thread.jsonl")
        let meta = #"{"timestamp":"2026-12-12T21:47:53Z","type":"session_meta","payload":{"id":"thr_old","cwd":"/repo/troos"}}"#
        try (meta + "\n").write(to: oldFile, atomically: true, encoding: .utf8)
        let oldDate = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([
            .creationDate: oldDate,
            .modificationDate: oldDate,
        ], ofItemAtPath: oldFile.path)

        // Fresh process launched now must NOT hijack an hour-old session from another window.
        let filtered = CodexSessionDiscovery.findActiveThread(
            workingDirectory: "/repo/troos",
            codexHome: root.path,
            createdAfter: Date()
        )
        #expect(filtered == nil)

        // Explicit externalSessionID lookup still resolves the older rollout.
        let explicit = CodexSessionDiscovery.findActiveThread(
            workingDirectory: "/repo/troos",
            codexHome: root.path,
            externalSessionID: "thr_old",
            createdAfter: nil
        )
        #expect(explicit?.threadID == "thr_old")
    }

    @Test
    func codex_reasoning_completion_does_not_duplicate_streamed_deltas_and_rollout_unwraps_shell_commands() throws {
        let state = AgentSessionState(harnessKind: .codex, workingDirectory: "/repo")
        let notifications: [(String, String)] = [
            ("turn/started", #"{"threadId":"thr_1","turn":{"id":"t1","status":"inProgress","items":[]}}"#),
            ("item/reasoning/summaryTextDelta", #"{"threadId":"thr_1","turnId":"t1","itemId":"r1","delta":"Checking "}"#),
            ("item/reasoning/summaryTextDelta", #"{"threadId":"thr_1","turnId":"t1","itemId":"r1","delta":"tests"}"#),
            (
                "item/completed",
                #"{"threadId":"thr_1","turnId":"t1","item":{"id":"r1","type":"reasoning","summary":["Checking tests"]}}"#
            ),
        ]
        for (method, raw) in notifications {
            let params = try #require(JSONValue.parse(raw))
            for event in CodexProtocolCodec.parseNotification(method: method, params: params, fallbackTurnID: "t1") {
                state.applyEvent(event)
            }
        }
        let thinkingBlocks = state.turns[0].blocks.compactMap { block -> AgentThinkingBlock? in
            if case let .thinking(t) = block.content { return t }
            return nil
        }
        #expect(thinkingBlocks.count == 1)
        #expect(thinkingBlocks[0].text == "Checking tests")
        #expect(thinkingBlocks[0].isComplete)

        var parser = CodexRolloutParser()
        let cmdLine = """
        {"timestamp":"2026-12-13T10:00:00Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"t1",\
        "item":{"type":"CommandExecution","id":"c1","command":["/bin/zsh","-lc","ls -la src"],"status":"completed",\
        "exit_code":0,"parsed_cmd":[]}}}
        """
        let cmdEvents = parser.parseLine(cmdLine)
        if case let .toolCallUpdated(_, call, _) = cmdEvents.first {
            #expect(call.summary == "ls -la src")
            #expect(call.inputPreview == "/bin/zsh -lc ls -la src")
        } else {
            Issue.record("Expected toolCallUpdated event")
        }

        // Startup config warnings must NOT inject fake warning turns onto an empty session.
        let warnState = AgentSessionState(harnessKind: .codex, workingDirectory: "/repo")
        let warnParams = try #require(JSONValue.parse(#"{"summary":"[features].multi_agent is deprecated"}"#))
        for method in ["configWarning", "warning", "deprecationNotice"] {
            for event in CodexProtocolCodec.parseNotification(method: method, params: warnParams, fallbackTurnID: nil) {
                warnState.applyEvent(event)
            }
        }
        #expect(warnState.turns.isEmpty)
    }
}
