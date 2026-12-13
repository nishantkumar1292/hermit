import Foundation
@testable import Macterm
import Testing

@MainActor
private final class FallbackTestPTYBridge: PTYBridgeTransport {
    var scrollback: String?
    var viewport: String?
    var rawMode = false
    var readingPassword = false
    var foregroundCmd: String? = "custom-cli"
    var sentInputs: [String] = []

    func sendInput(_ text: String) {
        sentInputs.append(text)
    }

    func sendInterrupt() {}
    func readViewportSnapshot() -> String? {
        viewport
    }

    func readScrollbackSnapshot() -> String? {
        scrollback
    }

    func isRawMode() -> Bool {
        rawMode
    }

    func isReadingPassword() -> Bool {
        readingPassword
    }

    func workingDirectory() -> String? {
        "/tmp/repo"
    }

    func foregroundCommand() -> String? {
        foregroundCmd
    }
}

@MainActor
struct GenericACPAndPTYAdapterTests {
    @Test
    func acp_codec_parses_all_session_update_variants_and_permission_requests() throws {
        let state = AgentSessionState(
            harnessKind: .acp(name: "OpenCode", command: ["opencode", "acp"]),
            workingDirectory: "/repo"
        )
        state.beginTurn(id: "t1", userText: "Inspect README")

        let updates = [
            #"{"sessionId":"s1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Reading file"}}}"#,
            #"{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Here is **README**."}}}"#,
            """
            {"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc1",\
            "title":"Edit README.md","kind":"edit","status":"completed",\
            "content":[{"type":"diff","path":"README.md","oldText":"v1","newText":"v2"}]}}
            """,
            """
            {"sessionId":"s1","update":{"sessionUpdate":"plan",\
            "entries":[{"content":"Inspect","status":"completed"},{"content":"Ship","status":"in_progress"}]}}
            """,
            """
            {"sessionId":"s1","update":{"sessionUpdate":"available_commands_update",\
            "availableCommands":[{"name":"review","description":"Review changes"}]}}
            """,
        ]

        for raw in updates {
            let params = try #require(JSONValue.parse(raw))
            for event in ACPProtocolCodec.parseSessionUpdate(params: params, turnID: "t1", harnessKind: state.harnessKind) {
                state.applyEvent(event)
            }
        }

        #expect(state.exportMarkdown().contains("Here is **README**."))
        #expect(state.changedFiles.count == 1)
        #expect(state.changedFiles[0].path == "README.md")
        #expect(state.activePlan.count == 2)
        #expect(state.slashCommands.contains { $0.name == "/review" })

        let permParams = try #require(JSONValue.parse("""
        {"sessionId":"s1","toolCall":{"toolCallId":"tc2","title":"Run cargo test",\
        "kind":"execute","rawInput":{"cmd":"cargo test"}},\
        "options":[{"optionId":"allow_once","name":"Allow once","kind":"allow_once"},\
        {"optionId":"reject_once","name":"Reject","kind":"reject_once"}]}
        """))
        let permReq = ACPProtocolCodec.parsePermissionRequest(id: .int(4), params: permParams)
        #expect(permReq.title == "Run cargo test")
        #expect(permReq.riskLevel == .high)
        #expect(permReq.options.count == 2)

        let selected = ACPProtocolCodec.permissionOutcome(optionID: "allow_once")
        #expect(selected["outcome"]?["outcome"]?.stringValue == "selected")
        #expect(selected["outcome"]?["optionId"]?.stringValue == "allow_once")

        let cancelled = ACPProtocolCodec.permissionOutcome(optionID: nil)
        #expect(cancelled["outcome"]?["outcome"]?.stringValue == "cancelled")
    }

    @Test
    func pty_semantic_extractor_segments_prompts_and_strips_ansi() {
        let scrollback = """
        \u{1B}[36m❯ Explain Swift actors\u{1B}[0m
        Actors isolate mutable state safely.

        ```swift
        actor Counter { var value = 0 }
        ```

        ❯ Show an example
        Here is a short example.
        """
        let turns = PTYSemanticExtractor.extractTurns(fromScrollback: scrollback)
        #expect(turns.count == 2)
        #expect(turns[0].userPrompt == "Explain Swift actors")
        #expect(turns[0].assistantMarkdown.contains("actor Counter"))
        #expect(turns[1].userPrompt == "Show an example")
        #expect(turns[1].assistantMarkdown == "Here is a short example.")
    }

    @Test
    func pty_semantic_fallback_adapter_emits_turns_and_unrecognized_prompt() async throws {
        let bridge = FallbackTestPTYBridge()
        bridge.scrollback = "❯ Hello\nWelcome to custom CLI.\n"
        bridge.viewport = "Continue deployment? [y/N]"

        let adapter = PTYSemanticFallbackAdapter(ptyBridge: bridge)
        let state = AgentSessionState(harnessKind: .genericPTY, mode: .companionPTYFallback, workingDirectory: "/tmp/repo")

        let collector = Task {
            for await event in adapter.events {
                state.applyEvent(event)
            }
        }

        try await adapter.start(configuration: AgentAdapterStartConfig(workingDirectory: "/tmp/repo"))
        for _ in 0 ..< 25 where state.turns.isEmpty || state.pendingPrompt == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }

        let firstTurn = try #require(state.turns.first)
        #expect(state.turns.count == 1)
        #expect(firstTurn.userText == "Hello")
        #expect(!firstTurn.isStreaming)
        if case let .unrecognizedPTYPrompt(prompt) = state.pendingPrompt {
            #expect(prompt.lastLines.contains("[y/N]"))
            // Dismissing the prompt must keep it suppressed across subsequent polls while viewport is unchanged.
            try await adapter.respond(to: .dismissed(promptID: prompt.id))
            adapter.pollOnce()
            for _ in 0 ..< 10 where state.pendingPrompt != nil {
                try? await Task.sleep(for: .milliseconds(15))
            }
            #expect(state.pendingPrompt == nil)
        } else {
            Issue.record("Expected unrecognizedPTYPrompt from PTY fallback adapter")
        }

        try await adapter.sendPrompt("Next step", attachments: [])
        #expect(bridge.sentInputs.last == "Next step\r")

        await adapter.stop()
        collector.cancel()
    }

    @Test
    func pty_fallback_waits_idle_without_scraping_tui_banner_for_structured_harnesses() async throws {
        let bridge = FallbackTestPTYBridge()
        bridge.scrollback = """
        Last login: Mon Dec 14 00:25:44 on ttys019
            ▄▀▄   Antigravity CLI 1.5.30
        ────────────────────────────────────────
        > Auto mode: edits & safe commands auto-approved
        """
        bridge.viewport = bridge.scrollback

        let adapter = PTYSemanticFallbackAdapter(harnessKind: .antigravity, ptyBridge: bridge)
        let state = AgentSessionState(harnessKind: .antigravity, mode: .companionPTYFallback, workingDirectory: "/tmp/repo")
        let collector = Task {
            for await event in adapter.events {
                state.applyEvent(event)
            }
        }

        try await adapter.start(configuration: AgentAdapterStartConfig(workingDirectory: "/tmp/repo"))
        try? await Task.sleep(for: .milliseconds(60))

        // Structured harnesses must NOT scrape raw TUI splash screens into fake turns or lock into `.running`.
        #expect(state.turns.isEmpty)
        #expect(state.runState == .idle)

        try await adapter.sendPrompt("Analyze repo", attachments: [])
        #expect(bridge.sentInputs.last == "Analyze repo\r")

        await adapter.stop()
        collector.cancel()
    }

    @Test
    func local_file_tail_transport_streams_appended_jsonl_lines() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("session.jsonl")
        try "{\"line\":1}\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let transport = LocalFileTailTransport()
        let collected = Task<[String], Never> {
            var lines: [String] = []
            for await line in transport.tailLines(at: fileURL.path, pollInterval: .milliseconds(50)) {
                lines.append(line)
                if lines.count >= 2 {
                    break
                }
            }
            return lines
        }

        try? await Task.sleep(for: .milliseconds(80))
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"line\":2}\n".utf8))
        try handle.close()

        let result = await collected.value
        #expect(result == ["{\"line\":1}", "{\"line\":2}"])
    }

    @Test
    func generic_acp_adapter_completes_handshake_prompt_streaming_and_resume() async throws {
        let transport = MockProcessTransport()
        transport.onWriteLine = { line in
            guard let json = JSONValue.parse(line),
                  let method = json["method"]?.stringValue,
                  let id = json["id"]?.int64Value
            else { return }
            switch method {
            case "initialize":
                transport.emitStdout(
                    #"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#
                )
            case "session/load":
                transport.emitStdout(#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#)
            case "session/prompt":
                transport.emitStdout("""
                {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-sess-7",\
                "update":{"sessionUpdate":"agent_message_chunk",\
                "content":{"type":"text","text":"ACP streamed reply."}}}}
                """)
                transport.emitStdout(
                    #"{"jsonrpc":"2.0","id":\#(id),"result":{"stopReason":"end_turn","usage":{"inputTokens":200,"outputTokens":40}}}"#
                )
            default:
                transport.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}")
            }
        }

        let adapter = GenericACPAdapter(
            harnessKind: .antigravity,
            command: ["/bin/sh"],
            transport: transport
        )
        let state = AgentSessionState(harnessKind: .antigravity, workingDirectory: "/tmp")
        let collector = Task {
            for await event in adapter.events {
                state.applyEvent(event)
            }
        }

        try await adapter.start(configuration: AgentAdapterStartConfig(
            workingDirectory: "/tmp",
            externalSessionID: "acp-sess-7",
            customBinaryPath: "/bin/sh"
        ))
        try await adapter.sendPrompt("Hello ACP", attachments: [])
        try? await Task.sleep(for: .milliseconds(60))

        #expect(state.externalSessionID == "acp-sess-7")
        #expect(state.exportMarkdown().contains("ACP streamed reply."))
        #expect(state.totalTokenUsage.inputTokens == 200)
        #expect(transport.writtenLines.contains { $0.contains("\"method\":\"session/load\"") })

        await adapter.stop()
        collector.cancel()
    }

    @Test
    func acp_usage_update_parses_thought_tokens_and_markdown_delta_completes_open_thinking() throws {
        let state = AgentSessionState(harnessKind: .antigravity, workingDirectory: "/tmp")
        state.beginTurn(id: "t-acp", userText: "Test")
        state.appendThinkingDelta("Reasoning...", blockID: "th1", turnID: "t-acp")
        state.appendMarkdownDelta("Final answer.", blockID: "md1", turnID: "t-acp")
        if case let .thinking(thinking) = state.turns[0].blocks.first?.content {
            #expect(thinking.isComplete)
        } else {
            Issue.record("Expected thinking block")
        }

        let usageParams = try #require(JSONValue.parse("""
        {"update":{"sessionUpdate":"usage_update","usage":\
        {"inputTokens":1200,"outputTokens":250,"cachedReadTokens":100,"thoughtTokens":80}}}
        """))
        for event in ACPProtocolCodec.parseSessionUpdate(params: usageParams, turnID: "t-acp", harnessKind: .antigravity) {
            state.applyEvent(event)
        }
        #expect(state.totalTokenUsage.inputTokens == 1200)
        #expect(state.totalTokenUsage.reasoningTokens == 80)
    }
}
