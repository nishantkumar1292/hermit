import Foundation
@testable import Macterm
import Testing

struct CanvasBridgePayloadTests {
    @Test
    func round_trips_full_document_snapshot_json() throws {
        let snapshot = CanvasDocumentSnapshot(
            sessionID: "sess-1",
            workingDirectory: "/Users/dev/project",
            title: "Refactor renderer",
            harnessKind: "codex",
            runState: .running,
            activeSubagentName: nil,
            turns: [
                CanvasTurn(
                    id: "turn-1",
                    role: .assistant,
                    userPrompt: "Render math and diffs",
                    attachments: [
                        CanvasAttachment(id: "att-1", name: "spec.pdf", path: "/tmp/spec.pdf", kind: .pdf),
                    ],
                    blocks: [
                        CanvasBlock(
                            id: "b-think",
                            kind: .thinking(text: "Checking layout", summary: "Layout check", durationSeconds: 1.4, isComplete: true)
                        ),
                        CanvasBlock(
                            id: "b-tool",
                            kind: .toolCall(
                                CanvasToolCall(
                                    id: "tc-1",
                                    name: "read_file",
                                    category: .read,
                                    summary: "Read Theme.swift",
                                    status: .succeeded,
                                    durationSeconds: 0.2,
                                    filePath: "Macterm/Ghostty/Theme.swift"
                                )
                            )
                        ),
                        CanvasBlock(
                            id: "b-diff",
                            kind: .diff(
                                CanvasDiff(
                                    filePath: "Macterm/Ghostty/Theme.swift",
                                    unifiedDiff: "@@ -1,1 +1,1 @@\n-old\n+new",
                                    additions: 1,
                                    deletions: 1,
                                    language: "swift"
                                )
                            )
                        ),
                        CanvasBlock(
                            id: "b-sub",
                            kind: .subagentRef(
                                CanvasSubagentRef(
                                    id: "sub-1",
                                    name: "verifier",
                                    role: "Test runner",
                                    harnessKind: "claude",
                                    modelName: "opus",
                                    status: .running,
                                    currentActivity: "Running unit tests",
                                    stepCount: 3
                                )
                            )
                        ),
                        CanvasBlock(
                            id: "b-md",
                            isStreaming: true,
                            kind: .markdown(text: "Here is $E = mc^2$.")
                        ),
                    ],
                    isStreaming: true,
                    tokenUsage: CanvasTokenUsage(inputTokens: 1200, outputTokens: 340, costUSD: 0.012)
                ),
            ],
            activePlan: [
                CanvasPlanStep(id: "s1", title: "Build renderer", status: .done),
                CanvasPlanStep(id: "s2", title: "Verify tests", status: .inProgress),
            ],
            recommendedSkills: [
                CanvasSkillBadge(name: "run-workflow", description: "Fan out tasks", isRecommended: true),
            ],
            swarmSummary: CanvasSwarmSummary(
                title: "Rich Canvas Swarm",
                goal: "Ship offline canvas",
                activeWorkerCount: 2,
                totalWorkerCount: 4,
                members: [
                    CanvasSwarmMemberChip(id: "w1", name: "canvas-engine", role: "Renderer", status: .running),
                ]
            )
        )

        let json = try CanvasBridgeCodec.encodeJSONString(snapshot)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(CanvasDocumentSnapshot.self, from: Data(json.utf8))
        #expect(decoded == snapshot)
    }

    @Test
    func decodes_all_bridge_events_and_rejects_malformed_messages() {
        #expect(CanvasBridgeCodec.decodeEvent(from: ["type": "ready"]) == .ready)
        #expect(
            CanvasBridgeCodec.decodeEvent(from: [
                "type": "openLink",
                "url": "https://example.com",
                "filePath": "/repo/a.swift",
                "line": 42,
                "column": 7,
            ]) == .openLink(url: "https://example.com", filePath: "/repo/a.swift", line: 42, column: 7)
        )
        #expect(
            CanvasBridgeCodec.decodeEvent(from: ["type": "inspectSubagent", "id": "sub-9"])
                == .inspectSubagent(id: "sub-9")
        )
        #expect(
            CanvasBridgeCodec.decodeEvent(from: ["type": "copyText", "text": "hello"])
                == .copyText(text: "hello")
        )
        #expect(
            CanvasBridgeCodec.decodeEvent(from: ["type": "openQuickLook", "path": "/tmp/a.pdf"])
                == .openQuickLook(path: "/tmp/a.pdf")
        )
        #expect(
            CanvasBridgeCodec.decodeEvent(from: ["type": "promptAction", "promptId": "p1", "decision": "allow"])
                == .promptAction(promptID: "p1", decision: "allow")
        )
        #expect(CanvasBridgeCodec.decodeEvent(from: ["type": "toggleRawPTY"]) == .toggleRawPTY)
        #expect(
            CanvasBridgeCodec.decodeEvent(from: ["type": "invokeSkill", "name": "plan"])
                == .invokeSkill(name: "plan")
        )
        #expect(
            CanvasBridgeCodec.decodeEvent(from: ["type": "scrollStateChanged", "isAtBottom": false])
                == .scrollStateChanged(isAtBottom: false)
        )
        #expect(
            CanvasBridgeCodec.decodeEvent(from: ["type": "findResults", "count": 5, "activeIndex": 2])
                == .findResults(count: 5, activeIndex: 2)
        )

        // Malformed events safely return nil.
        #expect(CanvasBridgeCodec.decodeEvent(from: "not a dictionary") == nil)
        #expect(CanvasBridgeCodec.decodeEvent(from: ["type": "unknownEvent"]) == nil)
        #expect(CanvasBridgeCodec.decodeEvent(from: ["type": "inspectSubagent", "id": ""]) == nil)
        #expect(CanvasBridgeCodec.decodeEvent(from: ["type": "openLink"]) == nil)
    }

    @Test
    func detects_incremental_streaming_patches_vs_full_rebuilds() {
        let base = CanvasDocumentSnapshot(
            sessionID: "s1",
            runState: .running,
            turns: [
                CanvasTurn(
                    id: "t1",
                    userPrompt: "Explain",
                    blocks: [
                        CanvasBlock(id: "b1", isStreaming: true, kind: .markdown(text: "Hello")),
                    ],
                    isStreaming: true
                ),
            ]
        )

        // Tail markdown token update -> incremental patch.
        var next = base
        next.turns[0].blocks[0] = CanvasBlock(id: "b1", isStreaming: true, kind: .markdown(text: "Hello world"))
        let patch = CanvasSnapshotDiff.streamingPatch(from: base, to: next)
        #expect(patch?.turnID == "t1")
        #expect(patch?.block.id == "b1")
        #expect(patch?.appendIfMissing == false)

        // Single newly appended markdown block -> incremental append patch.
        var appended = next
        appended.turns[0].blocks.append(CanvasBlock(id: "b2", isStreaming: true, kind: .markdown(text: "Second")))
        let appendPatch = CanvasSnapshotDiff.streamingPatch(from: next, to: appended)
        #expect(appendPatch?.block.id == "b2")
        #expect(appendPatch?.appendIfMissing == true)

        // New turn added -> requires full keyed document sync (nil patch).
        var withNewTurn = next
        withNewTurn.turns.append(CanvasTurn(id: "t2", userPrompt: "Next"))
        #expect(CanvasSnapshotDiff.streamingPatch(from: next, to: withNewTurn) == nil)

        // ToolCall appended -> nil so consecutive tool grouping stays consistent.
        var withTool = next
        withTool.turns[0].blocks.append(
            CanvasBlock(id: "b-tool", kind: .toolCall(CanvasToolCall(id: "tc1", name: "bash", summary: "ls")))
        )
        #expect(CanvasSnapshotDiff.streamingPatch(from: next, to: withTool) == nil)
    }

    @Test
    func streaming_patch_preserves_fast_path_when_token_usage_ticks_mid_stream() {
        let base = CanvasDocumentSnapshot(
            sessionID: "s-stream",
            runState: .running,
            turns: [
                CanvasTurn(
                    id: "t1",
                    userPrompt: "Stream response",
                    blocks: [
                        CanvasBlock(id: "b1", isStreaming: true, kind: .markdown(text: "Chunk 1")),
                    ],
                    isStreaming: true,
                    tokenUsage: CanvasTokenUsage(inputTokens: 100, outputTokens: 10)
                ),
            ]
        )

        var next = base
        next.turns[0].blocks[0] = CanvasBlock(id: "b1", isStreaming: true, kind: .markdown(text: "Chunk 1 Chunk 2"))
        next.turns[0].tokenUsage = CanvasTokenUsage(inputTokens: 100, outputTokens: 28)

        let patch = CanvasSnapshotDiff.streamingPatch(from: base, to: next)
        #expect(patch != nil)
        #expect(patch?.block.id == "b1")
        #expect(patch?.appendIfMissing == false)
        #expect(patch?.tokenUsage?.outputTokens == 28)
    }
}
