import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentSessionStateTests {
    @Test
    func harness_kind_maps_cleanly_to_agent_icon() {
        #expect(AgentHarnessKind(agentIcon: .codex) == .codex)
        #expect(AgentHarnessKind(agentIcon: .claude) == .claude)
        #expect(AgentHarnessKind(agentIcon: .antigravity) == .antigravity)
        #expect(AgentHarnessKind.codex.agentIcon == .codex)
        #expect(AgentHarnessKind.claude.agentIcon == .claude)
        #expect(AgentHarnessKind.antigravity.agentIcon == .antigravity)
        #expect(AgentHarnessKind.genericPTY.agentIcon == nil)

        if case let .acp(name, command) = AgentHarnessKind(agentIcon: .opencode) {
            #expect(name == "OpenCode")
            #expect(command == ["opencode", "acp"])
        } else {
            Issue.record("Expected OpenCode to map to ACP harness")
        }
    }

    @Test
    func streaming_markdown_thinking_tools_and_diffs_update_state_and_changed_files() {
        let state = AgentSessionState(harnessKind: .codex, workingDirectory: "/tmp/project")
        let turnID = state.beginTurn(userText: "Fix the parser bug in Foo.swift")
        #expect(state.runState == .running)
        #expect(state.title == "Fix the parser bug in Foo.swift")

        state.applyEvent(.thinkingDelta(AgentThinkingDeltaPayload(
            turnID: turnID,
            blockID: "think-1",
            delta: "Inspecting Foo.swift…",
            summary: "Planning fix"
        )))
        state.applyEvent(.thinkingCompleted(AgentThinkingCompletedPayload(
            turnID: turnID,
            blockID: "think-1",
            summary: "Planned fix"
        )))

        state.applyEvent(.markdownDelta(AgentTextDeltaPayload(turnID: turnID, blockID: "md-1", delta: "Found the ")))
        state.applyEvent(.markdownDelta(AgentTextDeltaPayload(turnID: turnID, blockID: "md-1", delta: "**bug**.")))

        let diffText = """
        --- a/Foo.swift
        +++ b/Foo.swift
        @@ -1,2 +1,2 @@
        -let x = 1
        +let x = 2
        """
        state.applyEvent(.diffRecorded(
            turnID: turnID,
            diff: AgentFileDiff(id: "d1", path: "Foo.swift", changeKind: .modified, unifiedDiff: diffText),
            timestamp: Date()
        ))

        state.applyEvent(.turnCompleted(AgentTurnCompletionPayload(
            turnID: turnID,
            usage: AgentTokenUsage(inputTokens: 1200, outputTokens: 300, cachedInputTokens: 500)
        )))

        #expect(state.runState == .idle)
        #expect(state.turns.count == 1)
        #expect(state.turns[0].blocks.count == 3)
        #expect(state.changedFiles.count == 1)
        #expect(state.changedFiles[0].path == "Foo.swift")
        #expect(state.changedFiles[0].additions == 1)
        #expect(state.changedFiles[0].deletions == 1)
        #expect(state.totalTokenUsage.totalTokens == 1500)

        let exported = state.exportMarkdown()
        #expect(exported.contains("Fix the parser bug in Foo.swift"))
        #expect(exported.contains("Found the **bug**."))
        #expect(exported.contains("```diff"))
    }

    @Test
    func subagent_drill_down_and_swarm_sync_work_cleanly() {
        let state = AgentSessionState(harnessKind: .antigravity, workingDirectory: "/tmp/project")
        let swarm = AgentSwarmState(
            title: "Build Canvas",
            goal: "Ship prototype",
            threads: [AgentSwarmThread(id: "t1", title: "Core", goal: "Adapters", memberNames: ["harness-core"])],
            members: [
                AgentSwarmMember(
                    name: "harness-core",
                    model: "gemini-4",
                    status: .running,
                    role: "Adapters",
                    lastPost: "Core landed",
                    conversationID: "conv-123",
                    transcriptPath: "/tmp/conv-123/transcript.jsonl"
                ),
            ],
            boardMessages: [AgentSwarmMessage(seq: 1, agent: "coordinator", text: "Go!")]
        )
        state.applyEvent(.swarmUpdated(swarm))

        #expect(state.activeSwarmWorkerCount == 1)
        #expect(state.subagents.count == 1)
        let worker = state.subagents[0]
        #expect(worker.id == "swarm:harness-core")
        #expect(worker.modelName == "gemini-4")

        let nested = AgentSessionState(harnessKind: .antigravity, workingDirectory: "/tmp/project", title: "harness-core")
        worker.nestedSession = nested
        state.activeSubagentID = worker.id

        #expect(state.activeSession === nested)
        #expect(state.breadcrumbChain.count == 2)
        #expect(state.breadcrumbChain[1].title == "harness-core")
    }

    @Test
    func session_configuration_round_trips_codable_for_resume() throws {
        let original = AgentSessionConfiguration(
            harnessKind: .acp(name: "OpenCode", command: ["opencode", "acp"]),
            preferredMode: .nativeProtocol,
            workingDirectory: "/Users/dev/repo",
            externalSessionID: "sess-xyz-99",
            modelName: "gpt-5.4",
            reasoningEffort: .xhigh,
            approvalPolicy: .autoApprove
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AgentSessionConfiguration.self, from: data)
        #expect(decoded == original)
    }

    @Test
    func begin_turn_reconciles_provisional_turns_without_duplication() {
        let state = AgentSessionState(harnessKind: .codex, workingDirectory: "/repo")
        let provisionalID = state.beginTurn(id: "prov-1", userText: "Fix parser bug")
        #expect(provisionalID == "prov-1")

        // Server `turn/started` arrives with empty userText and authoritative server turn ID.
        state.applyEvent(.turnStarted(AgentTurnStartPayload(turnID: "turn_server_1", userText: "")))
        // Server echoes `userMessage` item for the same turn.
        state.applyEvent(.turnStarted(AgentTurnStartPayload(turnID: "turn_server_1", userText: "Fix parser bug")))
        // Identical user prompt arriving with a separate provisional ID while blocks are still empty.
        state.applyEvent(.turnStarted(AgentTurnStartPayload(turnID: "turn_server_1", userText: "Fix parser bug")))

        #expect(state.turns.count == 1)
        #expect(state.turns[0].id == "turn_server_1")
        #expect(state.turns[0].userText == "Fix parser bug")
    }

    @Test
    func thinking_completion_omits_zero_duration_and_preserves_explicit_duration() {
        let state = AgentSessionState(harnessKind: .claude, workingDirectory: "/repo")
        let now = Date()
        let turnID = state.beginTurn(userText: "Analyze", timestamp: now)

        // Batch JSONL replay with identical timestamp and no explicit duration must not store 0s.
        state.applyEvent(.thinkingDelta(AgentThinkingDeltaPayload(
            turnID: turnID,
            blockID: "think-batch",
            delta: "Reading files",
            timestamp: now
        )))
        state.applyEvent(.thinkingCompleted(AgentThinkingCompletedPayload(
            turnID: turnID,
            blockID: "think-batch",
            timestamp: now
        )))

        // Explicit duration from harness metadata must be preserved without overwriting summary.
        state.applyEvent(.thinkingDelta(AgentThinkingDeltaPayload(
            turnID: turnID,
            blockID: "think-timed",
            delta: "Checking types",
            summary: nil,
            durationSeconds: 2.8,
            timestamp: now
        )))
        state.applyEvent(.thinkingCompleted(AgentThinkingCompletedPayload(
            turnID: turnID,
            blockID: "think-timed",
            summary: nil,
            durationSeconds: 2.8,
            timestamp: now
        )))

        let thinkingBlocks = state.turns[0].blocks.compactMap { block -> AgentThinkingBlock? in
            if case let .thinking(thinking) = block.content { return thinking }
            return nil
        }
        #expect(thinkingBlocks.count == 2)
        #expect(thinkingBlocks[0].durationSeconds == nil)
        #expect(thinkingBlocks[1].durationSeconds == 2.8)
        #expect(thinkingBlocks[1].summary == nil)
    }

    @Test
    func subagent_correlation_merges_placeholder_with_discovered_transcript_and_skips_noop_revisions() {
        let state = AgentSessionState(harnessKind: .antigravity, workingDirectory: "/repo")
        let turnID = state.beginTurn(userText: "Audit code")

        // Inline `invoke_subagent` placeholder without conversationID or transcriptPath.
        state.applyEvent(.subagentUpdated(AgentSubagentUpdatePayload(
            turnID: turnID,
            summary: AgentSubagentSummary(
                id: "agy-tool-1-0",
                name: "Verifier",
                role: "verifier",
                harnessKind: .antigravity,
                status: .running
            ),
            addTimelineCard: true
        )))
        #expect(state.subagents.count == 1)

        // Watcher discovers the real child folder with conversationID + transcriptPath.
        let discovered = AgentSubagentSummary(
            id: "conv-sub-7",
            name: "Verifier",
            role: "verifier",
            harnessKind: .antigravity,
            status: .done,
            transcriptPath: "/tmp/brain/conv-sub-7/transcript.jsonl",
            conversationID: "conv-sub-7"
        )
        state.applyEvent(.subagentUpdated(AgentSubagentUpdatePayload(
            summary: discovered,
            addTimelineCard: false
        )))

        #expect(state.subagents.count == 1)
        #expect(state.subagents[0].conversationID == "conv-sub-7")
        #expect(state.subagents[0].transcriptPath == "/tmp/brain/conv-sub-7/transcript.jsonl")
        #expect(state.subagents[0].status == .done)

        // Identical poll update must not bump revision.
        let revBefore = state.revision
        state.applyEvent(.subagentUpdated(AgentSubagentUpdatePayload(
            summary: discovered,
            addTimelineCard: false
        )))
        #expect(state.revision == revBefore)
    }

    @Test
    func batch_event_application_coalesces_hundreds_of_events_into_one_revision_bump() {
        let state = AgentSessionState(harnessKind: .codex, mode: .companionJSONL, workingDirectory: "/repo")
        let initialRev = state.revision
        var events: [AgentNormalizedEvent] = [
            .turnStarted(AgentTurnStartPayload(turnID: "t1", userText: "Inspect codebase")),
        ]
        for index in 0 ..< 250 {
            events.append(.toolCallUpdated(
                turnID: "t1",
                toolCall: AgentToolCall(
                    id: "cmd-\(index)",
                    name: "commandExecution",
                    category: .command,
                    summary: "ls \(index)",
                    status: .succeeded
                ),
                timestamp: Date()
            ))
        }
        events.append(.markdownCompleted(AgentTextBlockPayload(turnID: "t1", blockID: "m1", text: "Done.")))

        state.applyEvent(.batch(events))

        #expect(state.turns.count == 1)
        #expect(state.turns[0].blocks.count == 251)
        #expect(state.revision == initialRev + 1)
    }

    @Test
    func parse_explicit_resume_session_id_from_cli_command_lines() {
        #expect(AgentSessionController.parseExplicitResumeSessionID(from: "codex resume 01a26b0b-edb5-7642") == "01a26b0b-edb5-7642")
        #expect(AgentSessionController.parseExplicitResumeSessionID(from: "claude --resume 50c017d2-b874") == "50c017d2-b874")
        #expect(AgentSessionController.parseExplicitResumeSessionID(from: "agy --conversation=da9be0cb-3449") == "da9be0cb-3449")
        #expect(AgentSessionController.parseExplicitResumeSessionID(from: "codex") == nil)
    }
}
