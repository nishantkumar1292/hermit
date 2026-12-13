import Foundation
@testable import Macterm
import SQLite3
import Testing

@MainActor
struct AntigravityAdapterTests {
    @Test
    func antigravity_transcript_parser_parses_turns_thinking_steps_subagents_diffs_and_tool_results() {
        var parser = AntigravityTranscriptParser()
        let state = AgentSessionState(harnessKind: .antigravity, mode: .companionJSONL, workingDirectory: "/repo")

        let userStep = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE",\
        "created_at":"2026-12-13T04:25:45Z",\
        "content":"<USER_REQUEST>\\nBuild rich canvas\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>\\ntime\\n</ADDITIONAL_METADATA>"}
        """
        let plannerStep = #"""
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE",\#
        "created_at":"2026-12-13T04:25:46Z","model":"gemini-4-neon-xhigh",\#
        "input_tokens":1000,"cache_read_tokens":250,"output_tokens":300,\#
        "thinking":"Breaking work into parallel streams.","content":"Starting the swarm plan.",\#
        "tool_calls":[\#
        {"name":"update_steps","args":{"steps":"[{\"title\":\"Build core\",\"status\":\"in_progress\"},\#
        {\"title\":\"Write tests\",\"status\":\"pending\"}]"}},\#
        {"name":"swarm","args":{"action":"\"add\"","name":"\"harness-core\"","brief":"\"Implement adapters\""}},\#
        {"name":"edit_file","args":{"Path":"\"/repo/Foo.swift\"","Target":"\"old\"","Replacement":"\"new\""}}]}
        """#
        let lines = [
            userStep,
            plannerStep,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Steps updated"}"#,
            #"{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Added harness-core"}"#,
            #"{"step_index":4,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Edited Foo.swift"}"#,
            #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"All done!","tool_calls":[]}"#,
        ]

        for line in lines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }

        #expect(state.modelName == "gemini-4-neon-xhigh")
        #expect(state.turns.count == 1)
        #expect(state.turns[0].userText == "Build rich canvas")
        #expect(state.activePlan.count == 2)
        #expect(state.activePlan[0].status == .inProgress)
        #expect(state.subagents.contains { $0.id == "swarm:harness-core" })
        #expect(state.changedFiles.contains { $0.path == "/repo/Foo.swift" })
        #expect(state.totalTokenUsage.inputTokens == 1000)
        #expect(state.totalTokenUsage.cachedInputTokens == 250)
        #expect(state.runState == .idle)
    }

    @Test
    func antigravity_brain_discovery_loads_swarm_subagents_and_artifacts() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-agy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }

        let convDir = home.appendingPathComponent("brain/conv-root")
        let swarmDir = convDir.appendingPathComponent(".system_generated/swarm")
        let subDir = convDir.appendingPathComponent(".system_generated/subagents")
        try FileManager.default.createDirectory(at: swarmDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        try """
        {
          "goal": { "title": "Build Hermit Canvas", "line": "Native Markdown & media." },
          "tasks": { "harness-core": "Build adapters", "canvas-engine": "Build WebView" },
          "threads": [{ "id": "t1", "title": "Adapters", "goal": "Support all CLIs", "tasks": ["harness-core"] }]
        }
        """.write(to: swarmDir.appendingPathComponent("plan.json"), atomically: true, encoding: .utf8)

        try """
        {
          "title": "Hermit Canvas Swarm",
          "members": {
            "harness-core": {
              "conversation_id": "conv-child-1",
              "role": "worker",
              "phase": "RUNNING",
              "applied_model": "gemini-4",
              "killed": false
            },
            "canvas-engine": {
              "conversation_id": "conv-child-2",
              "role": "worker",
              "phase": "WAITING",
              "applied_model": "gemini-4",
              "killed": false
            }
          }
        }
        """.write(to: swarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)

        try """
        {"seq":1,"agent":"coordinator","text":"Launch!","time":"2026-12-13 10:00:00","kind":"brief"}
        {"seq":2,"agent":"harness-core","text":"Core landed.","time":"2026-12-13 10:05:00"}
        """.write(to: swarmDir.appendingPathComponent("board.jsonl"), atomically: true, encoding: .utf8)

        try """
        {
          "conversationId": "conv-sub-9",
          "spawnStepIndex": 12,
          "state": "SUBAGENT_STATE_ALIVE",
          "subagentDescriptor": { "role": "Schema Auditor", "typeName": "explorer" }
        }
        """.write(to: subDir.appendingPathComponent("conv-sub-9.json"), atomically: true, encoding: .utf8)

        try "# Implementation Plan\n".write(to: convDir.appendingPathComponent("implementation_plan.md"), atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: convDir.appendingPathComponent("media__screenshot.png"))

        let swarm = try #require(AntigravityBrainDiscovery.loadSwarmState(
            brainDirectory: convDir.path,
            antigravityHome: home.path
        ))
        #expect(swarm.title == "Hermit Canvas Swarm")
        #expect(swarm.goal == "Native Markdown & media.")
        #expect(swarm.threads.count == 1)
        #expect(swarm.members.count == 2)
        #expect(swarm.activeMemberCount == 1)
        #expect(swarm.boardMessages.count == 2)
        let coreMember = try #require(swarm.members.first { $0.name == "harness-core" })
        #expect(coreMember.conversationID == "conv-child-1")
        #expect(coreMember.lastPost == "Core landed.")
        #expect(coreMember.transcriptPath?.hasSuffix("brain/conv-child-1/.system_generated/logs/transcript.jsonl") == true)

        let subagents = AntigravityBrainDiscovery.discoverSubagents(brainDirectory: convDir.path, antigravityHome: home.path)
        #expect(subagents.count == 1)
        #expect(subagents[0].name == "Schema Auditor")
        #expect(subagents[0].status == .running)

        let artifacts = AntigravityBrainDiscovery.discoverArtifacts(brainDirectory: convDir.path)
        #expect(artifacts.count == 2)
        #expect(artifacts.contains { $0.title == "implementation_plan.md" && $0.kind == .markdownDoc })
        #expect(artifacts.contains { $0.title == "media__screenshot.png" && $0.kind == .image })
    }

    @Test
    func antigravity_transcript_suppresses_redundant_rich_tool_rows_and_surfaces_failures() {
        var parser = AntigravityTranscriptParser()
        let state = AgentSessionState(harnessKind: .antigravity, mode: .companionJSONL, workingDirectory: "/repo")

        let planner = #"""
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE",\#
        "tool_calls":[\#
        {"name":"update_steps","args":{"steps":"[{\"title\":\"Step 1\",\"status\":\"done\"}]"}},\#
        {"name":"swarm","args":{"action":"\"add\"","name":"\"worker-1\"","brief":"\"Work\""}},\#
        {"name":"invoke_subagent","args":{"Role":"\"Auditor\"","Prompt":"\"Check\""}},\#
        {"name":"edit_file","args":{"Path":"\"/repo/Bar.swift\"","Target":"\"a\"","Replacement":"\"b\""}}]}
        """#
        let lines = [
            #"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"Go"}"#,
            planner,
            #"{"step_index":2,"type":"GENERIC","status":"DONE","content":"updated"}"#,
            #"{"step_index":3,"type":"GENERIC","status":"DONE","content":"added"}"#,
            #"{"step_index":4,"type":"GENERIC","status":"ERROR","error":"subagent crashed"}"#,
            #"{"step_index":5,"type":"GENERIC","status":"DONE","content":"edited"}"#,
        ]

        for line in lines {
            for event in parser.parseLine(line) {
                state.applyEvent(event)
            }
        }

        let toolCalls = state.turns[0].blocks.compactMap { block -> AgentToolCall? in
            if case let .toolCall(call) = block.content { return call }
            return nil
        }
        #expect(!toolCalls.contains { $0.name == "update_steps" })
        #expect(!toolCalls.contains { $0.name == "swarm" })
        #expect(toolCalls.contains { $0.name == "invoke_subagent" && $0.status == .failed })
        #expect(toolCalls.contains { $0.name == "edit_file" && $0.status == .succeeded })
    }

    @Test
    func antigravity_discovery_maps_wake_mode_dedups_swarm_workers_and_skips_child_roots() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-agy-p18-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }

        let rootBrain = home.appendingPathComponent("brain/conv-root")
        let workerBrain = home.appendingPathComponent("brain/conv-worker-1")
        let swarmDir = rootBrain.appendingPathComponent(".system_generated/swarm")
        let subDir = rootBrain.appendingPathComponent(".system_generated/subagents")
        let rootLogs = rootBrain.appendingPathComponent(".system_generated/logs")
        let workerLogs = workerBrain.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: swarmDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootLogs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workerLogs, withIntermediateDirectories: true)

        try #"{"goal":{"title":"Swarm","line":"Ship"}}"#.write(
            to: swarmDir.appendingPathComponent("plan.json"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "title": "Live Swarm",
          "members": {
            "coordinator": {
              "conversation_id": "conv-root",
              "role": "coordinator",
              "phase": "RUNNING",
              "wake_mode": "mentions",
              "killed": false
            },
            "worker-1": {
              "conversation_id": "conv-worker-1",
              "role": "worker",
              "phase": "RUNNING",
              "wake_mode": "working",
              "killed": false
            },
            "worker-2": {
              "conversation_id": "conv-worker-2",
              "role": "worker",
              "phase": "RUNNING",
              "wake_mode": "mentions",
              "killed": false
            }
          }
        }
        """.write(to: swarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)

        // Both a Swarm worker JSON and a real non-Swarm subagent exist in subagents/.
        try #"{"conversationId":"conv-worker-1","state":"ALIVE","subagentDescriptor":{"role":"worker-1"}}"#.write(
            to: subDir.appendingPathComponent("conv-worker-1.json"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"conversationId":"conv-extra-sub","state":"ALIVE","subagentDescriptor":{"role":"Explorer"}}"#.write(
            to: subDir.appendingPathComponent("conv-extra-sub.json"),
            atomically: true,
            encoding: .utf8
        )

        let rootTranscript = rootLogs.appendingPathComponent("transcript.jsonl")
        let workerTranscript = workerLogs.appendingPathComponent("transcript.jsonl")
        try #"{"step_index":0,"type":"USER_INPUT","content":"/repo/hermit"}"#.write(
            to: rootTranscript,
            atomically: true,
            encoding: .utf8
        )
        try #"{"step_index":0,"type":"USER_INPUT","content":"/repo/hermit worker"}"#.write(
            to: workerTranscript,
            atomically: true,
            encoding: .utf8
        )
        // Make root older than worker to verify fallback still skips child worker and picks root!
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-120)],
            ofItemAtPath: rootTranscript.path
        )

        let swarm = try #require(AntigravityBrainDiscovery.loadSwarmState(
            brainDirectory: rootBrain.path,
            antigravityHome: home.path
        ))
        #expect(swarm.members.count == 3)
        #expect(swarm.activeMemberCount == 1)
        #expect(swarm.members.first { $0.name == "coordinator" }?.status == .waiting)
        #expect(swarm.members.first { $0.name == "worker-1" }?.status == .running)
        #expect(swarm.members.first { $0.name == "worker-2" }?.status == .waiting)

        // discoverSubagents must exclude Swarm member `conv-worker-1` and keep only `conv-extra-sub`.
        let subagents = AntigravityBrainDiscovery.discoverSubagents(
            brainDirectory: rootBrain.path,
            antigravityHome: home.path
        )
        #expect(subagents.count == 1)
        #expect(subagents[0].conversationID == "conv-extra-sub")

        // Fallback discovery without SQLite DB must skip child `conv-worker-1` and select `conv-root`.
        let discovered = try #require(AntigravityBrainDiscovery.findActiveConversation(
            workingDirectory: "/repo/hermit",
            antigravityHome: home.path
        ))
        #expect(discovered.conversationID == "conv-root")
    }

    @Test
    func sqlite_read_only_store_reads_wal_database_via_uri() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-sql-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("summaries.db").path
        var db: OpaquePointer?
        #expect(sqlite3_open(dbPath, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let setupSQL = "PRAGMA journal_mode=WAL; CREATE TABLE t(id TEXT, name TEXT); INSERT INTO t VALUES('c1', 'Root Conv');"
        #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)

        let rows = SQLiteReadOnlyStore.query(
            databasePath: dbPath,
            sql: "SELECT id, name FROM t WHERE id = ?",
            bindings: ["c1"]
        )
        #expect(rows.count == 1)
        #expect(rows[0]["name"] == "Root Conv")

        // Checkpoint cleanly and remove sidecars to match a closed WAL-flagged DB (e.g. conversation_summaries.db).
        #expect(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        db = nil
        try? FileManager.default.removeItem(atPath: dbPath + "-wal")
        try? FileManager.default.removeItem(atPath: dbPath + "-shm")
        #expect(!FileManager.default.fileExists(atPath: dbPath + "-wal"))
        let postCloseRows = SQLiteReadOnlyStore.query(
            databasePath: dbPath,
            sql: "SELECT id, name FROM t WHERE id = ?",
            bindings: ["c1"]
        )
        #expect(postCloseRows.count == 1)
        #expect(postCloseRows[0]["name"] == "Root Conv")
    }
}
