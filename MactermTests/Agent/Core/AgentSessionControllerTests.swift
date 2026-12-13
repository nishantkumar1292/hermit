import Foundation
@testable import Macterm
import Testing

@MainActor
private final class MockPTYBridge: PTYBridgeTransport {
    var sentInputs: [String] = []
    var interruptCount = 0
    var viewport: String?
    var scrollback: String?
    var rawMode = false
    var readingPassword = false
    var cwd: String?
    var command: String? = "claude"

    func sendInput(_ text: String) {
        sentInputs.append(text)
    }

    func sendInterrupt() {
        interruptCount += 1
    }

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
        cwd
    }

    func foregroundCommand() -> String? {
        command
    }
}

@MainActor
private final class StubAgentAdapter: AgentAdapter {
    let harnessKind: AgentHarnessKind
    let connectionMode: AgentConnectionMode
    let capabilities: AgentAdapterCapabilities = .fullNative
    let events: AsyncStream<AgentNormalizedEvent>

    private let continuation: AsyncStream<AgentNormalizedEvent>.Continuation
    var startedConfig: AgentAdapterStartConfig?
    var startError: Error?
    var sentPrompts: [String] = []
    var receivedResponses: [AgentPromptResponse] = []

    init(harnessKind: AgentHarnessKind, connectionMode: AgentConnectionMode) {
        self.harnessKind = harnessKind
        self.connectionMode = connectionMode
        let pair = AsyncStream<AgentNormalizedEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: AgentAdapterStartConfig) async throws {
        startedConfig = configuration
        if let startError {
            throw startError
        }
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: configuration.externalSessionID ?? "resumed-123",
            connectionMode: connectionMode
        )))
    }

    func sendPrompt(_ text: String, attachments _: [AgentAttachment]) async throws {
        sentPrompts.append(text)
        continuation.yield(.turnStarted(AgentTurnStartPayload(turnID: "t1", userText: text)))
        continuation.yield(.markdownCompleted(AgentTextBlockPayload(turnID: "t1", blockID: "b1", text: "Echo: \(text)")))
        continuation.yield(.turnCompleted(AgentTurnCompletionPayload(turnID: "t1")))
    }

    func interrupt() async throws {}

    func respond(to response: AgentPromptResponse) async throws {
        receivedResponses.append(response)
    }

    func stop() async {
        continuation.finish()
    }
}

@MainActor
struct AgentSessionControllerTests {
    @Test
    func native_controller_forwards_resume_id_and_persists_configuration() async {
        let stub = StubAgentAdapter(harnessKind: .codex, connectionMode: .nativeProtocol)
        let config = AgentSessionConfiguration(
            harnessKind: .codex,
            preferredMode: .nativeProtocol,
            workingDirectory: "/tmp/demo",
            externalSessionID: "thr-existing-42",
            modelName: "gpt-5.4",
            reasoningEffort: .high,
            approvalPolicy: .onRequest
        )
        let controller = AgentSessionController(configuration: config) { _, _, _ in stub }

        await controller.start()
        await controller.sendPrompt("Summarize git log")
        for _ in 0 ..< 25 where controller.state.turns.isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(stub.startedConfig?.externalSessionID == "thr-existing-42")
        #expect(controller.state.externalSessionID == "thr-existing-42")
        #expect(controller.state.turns.count == 1)
        #expect(controller.makePersistenceConfiguration().externalSessionID == "thr-existing-42")

        await controller.stop()
    }

    @Test
    func companion_mode_falls_back_to_pty_then_upgrades_and_detects_unrecognized_prompts() async {
        let bridge = MockPTYBridge()
        bridge.cwd = "/tmp/demo"
        bridge.viewport = "Select workspace:\n❯ Hermit\n  Other\nUse arrow keys, Enter to select"
        bridge.rawMode = true

        let fallbackStub = StubAgentAdapter(harnessKind: .claude, connectionMode: .companionPTYFallback)
        let jsonlStub = StubAgentAdapter(harnessKind: .claude, connectionMode: .companionJSONL)
        jsonlStub.startError = AgentAdapterError.sessionNotStarted

        let config = AgentSessionConfiguration(
            harnessKind: .claude,
            preferredMode: .companionJSONL,
            workingDirectory: "/tmp/demo"
        )
        let controller = AgentSessionController(configuration: config, ptyBridge: bridge) { _, mode, _ in
            mode == .companionJSONL ? jsonlStub : fallbackStub
        }

        await controller.start()
        #expect(controller.state.mode == .companionPTYFallback)

        // Once the CLI writes its JSONL, pollPTYHealth upgrades seamlessly and still flags the TUI picker.
        jsonlStub.startError = nil
        await controller.pollPTYHealth()
        #expect(controller.state.mode == .companionJSONL)
        if case let .unrecognizedPTYPrompt(prompt) = controller.state.pendingPrompt {
            #expect(prompt.lastLines.contains("Hermit"))
        } else {
            Issue.record("Expected unrecognizedPTYPrompt to be detected")
        }

        await controller.stop()
    }

    @Test
    func inspect_subagent_tails_fixture_transcript_into_nested_session() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-sub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let subTranscript = tempDir.appendingPathComponent("transcript.jsonl")
        let fixture = """
        {"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","content":"Audit tests"}
        {"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","model":"gemini-4","content":"All 12 tests pass."}
        """ + "\n"
        try fixture.write(to: subTranscript, atomically: true, encoding: .utf8)

        let stub = StubAgentAdapter(harnessKind: .antigravity, connectionMode: .nativeProtocol)
        let controller = AgentSessionController(
            configuration: AgentSessionConfiguration(harnessKind: .antigravity, workingDirectory: tempDir.path)
        ) { _, _, _ in stub }

        controller.state.upsertSubagent(AgentSubagentSummary(
            id: "sub-1",
            name: "verifier",
            role: "Verifier",
            harnessKind: .antigravity,
            status: .running,
            transcriptPath: subTranscript.path,
            conversationID: "sub-1"
        ))

        await controller.inspectSubagent(id: "sub-1")
        try? await Task.sleep(for: .milliseconds(120))

        #expect(controller.state.activeSubagentID == "sub-1")
        #expect(controller.state.activeSession.turns.count == 1)
        #expect(controller.exportMarkdownTranscript().contains("All 12 tests pass."))

        controller.navigateBackToParent()
        #expect(controller.state.activeSubagentID == nil)

        await controller.stop()
    }

    @Test
    func dismissed_unrecognized_pty_prompt_stays_suppressed_until_viewport_clears() async {
        let bridge = MockPTYBridge()
        bridge.cwd = "/tmp/demo"
        bridge.viewport = "Select workspace:\n❯ Hermit\n  Other\nUse arrow keys, Enter to select"
        bridge.rawMode = true

        let jsonlStub = StubAgentAdapter(harnessKind: .claude, connectionMode: .companionJSONL)
        let config = AgentSessionConfiguration(
            harnessKind: .claude,
            preferredMode: .companionJSONL,
            workingDirectory: "/tmp/demo"
        )
        let controller = AgentSessionController(configuration: config, ptyBridge: bridge) { _, _, _ in jsonlStub }
        await controller.start()

        await controller.pollPTYHealth()
        guard case let .unrecognizedPTYPrompt(prompt) = controller.state.pendingPrompt else {
            Issue.record("Expected initial unrecognizedPTYPrompt")
            await controller.stop()
            return
        }

        // User dismisses the inline PTY drawer; repeated polls with unchanged viewport must NOT re-open it.
        await controller.respondToPrompt(.dismissed(promptID: prompt.id))
        #expect(controller.state.pendingPrompt == nil)

        await controller.pollPTYHealth()
        await controller.pollPTYHealth()
        #expect(controller.state.pendingPrompt == nil)

        // Once the prompt leaves the viewport, suppression clears so a future prompt opens cleanly.
        bridge.viewport = "user@mac demo % "
        bridge.rawMode = false
        await controller.pollPTYHealth()
        #expect(controller.state.pendingPrompt == nil)

        bridge.viewport = "Select workspace:\n❯ Hermit\n  Other\nUse arrow keys, Enter to select"
        bridge.rawMode = true
        await controller.pollPTYHealth()
        if case .unrecognizedPTYPrompt = controller.state.pendingPrompt {
            // Re-triggered cleanly after viewport cleared.
        } else {
            Issue.record("Expected prompt to re-trigger after viewport cleared")
        }

        await controller.stop()
    }

    @Test
    func send_prompt_awaits_in_flight_native_handshake_without_failing_or_duplicating_turn() async {
        let slowStub = SlowStartAdapter(harnessKind: .antigravity)
        let config = AgentSessionConfiguration(
            harnessKind: .antigravity,
            preferredMode: .nativeProtocol,
            workingDirectory: "/tmp/demo"
        )
        let controller = AgentSessionController(configuration: config) { _, _, _ in slowStub }

        let startTask = Task { await controller.start() }
        // Yield briefly so start() enters its handshake before sendPrompt runs.
        try? await Task.sleep(for: .milliseconds(25))

        await controller.sendPrompt("Explain hash tables")
        await startTask.value
        for _ in 0 ..< 25 where !controller.exportMarkdownTranscript().contains("Answer: Explain hash tables") {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(slowStub.sentPrompts == ["Explain hash tables"])
        #expect(controller.state.turns.count == 1)
        #expect(controller.state.turns[0].userText == "Explain hash tables")
        #expect(controller.exportMarkdownTranscript().contains("Answer: Explain hash tables"))

        await controller.stop()
    }
}

@MainActor
private final class SlowStartAdapter: AgentAdapter {
    let harnessKind: AgentHarnessKind
    let connectionMode: AgentConnectionMode = .nativeProtocol
    let capabilities: AgentAdapterCapabilities = .fullNative
    let events: AsyncStream<AgentNormalizedEvent>

    private let continuation: AsyncStream<AgentNormalizedEvent>.Continuation
    private var ready = false
    var sentPrompts: [String] = []

    init(harnessKind: AgentHarnessKind) {
        self.harnessKind = harnessKind
        let pair = AsyncStream<AgentNormalizedEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration _: AgentAdapterStartConfig) async throws {
        try? await Task.sleep(for: .milliseconds(120))
        ready = true
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: "slow-sess-1",
            connectionMode: .nativeProtocol
        )))
        continuation.yield(.runStateChanged(.idle))
    }

    func sendPrompt(_ text: String, attachments _: [AgentAttachment]) async throws {
        guard ready else {
            throw AgentAdapterError.sessionNotStarted
        }
        sentPrompts.append(text)
        continuation.yield(.turnStarted(AgentTurnStartPayload(turnID: "srv-turn-1", userText: text)))
        continuation.yield(.markdownCompleted(AgentTextBlockPayload(
            turnID: "srv-turn-1",
            blockID: "b1",
            text: "Answer: \(text)"
        )))
        continuation.yield(.turnCompleted(AgentTurnCompletionPayload(turnID: "srv-turn-1")))
    }

    func interrupt() async throws {}
    func respond(to _: AgentPromptResponse) async throws {}
    func stop() async {
        continuation.finish()
    }
}
