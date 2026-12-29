import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentHistoryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @discardableResult
    private func write(_ path: String, _ contents: String) throws -> URL {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: file)
        return file
    }

    @Test
    func claudeTaskUpdatesKeepTheEventAndReplyWithoutRoutingText() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let notice = #"<task-notification>\n<task-id>abc</task-id>\n<summary>Monitor event: \"Build 42\"</summary>"#
            + #"\n<event>Lint passed</event>\nInternalRule\n</task-notification>"#
        let done = "<task-notification><summary>Build complete</summary><output-file>/tmp/task</output-file></task-notification>"
        let file = try write(".claude/projects/demo/updates.jsonl", """
        {"type":"user","message":{"role":"user","content":"Watch the build"}}
        {"type":"assistant","message":{"role":"assistant","content":"Started"}}
        {"type":"user","turnOrigin":"task_notification","promptSource":"system","message":{"role":"user","content":"\(notice)"}}
        {"type":"assistant","message":{"role":"assistant","content":"Two tests remain."}}
        {"type":"system","subtype":"turn_duration","durationMs":1423,"timestamp":"2026-12-29T12:22:03.182Z"}
        {"type":"system","subtype":"away_summary","content":"Waiting for tests."}
        {"type":"user","origin":{"kind":"task-notification"},"message":{"role":"user","content":"\(done)"}}
        """)
        let source = AgentHistory.Source(kind: .claude, path: file.path)
        let transcript = try #require(AgentHistory.load(source))
        #expect(transcript.turns.map(\.prompt) == ["Watch the build", "Lint passed · Build 42", "Build complete"])
        #expect(transcript.turns.map(\.isTask) == [false, true, true])
        let update = try #require(transcript.turns.first { $0.isTask })
        #expect(update.answer == "Two tests remain.")
        #expect(update.durationMS == 1423)
        #expect(update.finishedAt != nil)
        #expect(update.recap == "Waiting for tests.")
        #expect(AgentHistory.search(query: "InternalRule", home: root.path).isEmpty)
        let handoff = try #require(AgentConversation.readTranscript(path: file.path, kind: .claude))
        #expect(handoff.contains("Task: Lint passed · Build 42"))
        #expect(!handoff.contains("InternalRule") && !handoff.contains("<task-id>") && !handoff.contains("/tmp/task"))
    }

    @Test
    func pastedMarkupRemainsUserTextAndBrokenNoticesDoNotHideTheNextUpdate() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let example = "<task-notification><summary>Example</summary></task-notification>"
        let file = try write("example.jsonl", """
        {"type":"user","turnOrigin":"human","promptSource":"typed","message":{"role":"user","content":"\(example)"}}
        {"type":"user","turnOrigin":"task_notification","message":{"role":"user","content":"<task-notification><task-id>partial"}}
        {"type":"user","promptSource":"system","message":{"role":"user","content":[{"type":"text","text":"\(example)"}]}}
        {"type":"assistant","message":{"role":"assistant","content":"OK"}}
        """)
        let transcript = try #require(AgentHistory.load(.init(kind: .claude, path: file.path)))
        #expect(transcript.turns.map(\.prompt) == [example, "Example"])
        #expect(transcript.turns.map(\.isTask) == [false, true])
        #expect(transcript.turns.last?.answer == "OK")
    }

    @Test
    func shortUpdatesStayTogetherAndLargeRepliesRemainAvailableByTurn() {
        var turns = (0 ..< 20).map { AgentHistory.Turn(id: $0, prompt: "Check", steps: [.init(text: "OK")]) }
        func transcript() -> AgentHistory.Transcript {
            .init(source: .init(kind: .claude, path: "/demo"), turns: turns, partial: false, project: "demo")
        }
        #expect(transcript().recentTurns.map(\.id) == Array(4 ..< 20))
        turns[14].steps[0].text = String(repeating: "x", count: 20000)
        #expect(transcript().recentTurns.map(\.id) == Array(15 ..< 20))
        #expect(transcript().turns[14].answer.count == 20000)
        turns[19].steps = turns[14].steps
        #expect(transcript().recentTurns.map(\.id) == [19])
    }

    @Test
    func liveUpdatesAddToTheCurrentTurnAndKeepToolsBetweenReplies() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "live.jsonl"
        let prompt = #"{"type":"user","message":{"role":"user","content":"Compare builds"}}"#
        let file = try write(path, prompt)
        let source = AgentHistory.Source(kind: .claude, path: file.path)
        let before = try #require(AgentHistory.load(source)?.recentTurns.last)
        let blocks = #"{"type":"text","text":"Reading"},{"type":"tool_use","name":"Read"},"#
            + #"{"type":"text","text":"|A|B|"},{"type":"text","text":"|---|---|"},{"type":"text","text":"|1|2|"}"#
        let reply = """
        \(prompt)
        {"type":"assistant","message":{"role":"assistant","content":[\(blocks)]}}
        """
        try write(path, reply)
        let current = try #require(AgentHistory.load(source)?.recentTurns.last)
        #expect(current.id == before.id)
        #expect(current.displaySteps == [.init(text: "Reading", tools: ["Read"]), .init(text: "|A|B|\n|---|---|\n|1|2|")])
        try write(path, reply + "\n" + prompt)
        let next = try #require(AgentHistory.load(source)?.recentTurns.last)
        #expect(next.id != current.id)
        #expect(next.answer.isEmpty)
    }

    @Test
    func longRunsKeepTheLatestActivityInOrderAndRetainAllText() {
        var turn = AgentHistory.Turn(id: 0, prompt: "Build")
        for index in 1 ... 24 {
            turn.appendText("Step \(index)")
            turn.appendTool("Bash")
        }
        #expect(turn.displaySteps.count == 16)
        #expect(turn.displaySteps.last?.text == "Step 24")
        #expect(turn.displaySteps.flatMap(\.tools).count == 24)
        #expect(turn.displaySteps.map(\.text).joined(separator: "\n\n") == turn.answer)
    }

    @Test
    func claudeKeepsTheWholeAnswerAndOnlyExplicitEditTargets() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let text = String(repeating: "明", count: 12500)
        let file = try write(".claude/projects/repo/sample.jsonl", """
        {"cwd":"/Users/developer/app","type":"user","message":{"role":"user","content":"Compare builds"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"First"},{"type":"thinking","text":"private"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Edit","input":{"file_path":"a.swift"}}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Read","input":{"file_path":"b.swift"}}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"private"}]}}
        {"type":"user","isMeta":true,"message":{"role":"user","content":"private"}}
        {"type":"assistant","isSidechain":true,"message":{"role":"assistant","content":"private"}}
        {"type":"assistant","uuid":"end","message":{"role":"assistant","content":"\(text)"}}
        {"type":"assistant","uuid":"end","message":{"role":"assistant","content":"duplicate"}}
        {
        """)
        let transcript = try #require(AgentHistory.load(.init(kind: .claude, path: file.path)))
        #expect(transcript.project == "app")
        #expect(transcript.turns.count == 1)
        let turn = try #require(transcript.turns.first)
        #expect(turn.id == 0 && turn.prompt == "Compare builds")
        #expect(turn.files == ["a.swift"])
        #expect(turn.answer == "First\n\n" + text)
        #expect(turn.displaySteps == [.init(text: "First", tools: ["Edit", "Read"]), .init(text: text)])
        let brief = try #require(AgentConversation.readTranscript(path: file.path, kind: .claude))
        #expect(brief.contains("[Message truncated]"))
        #expect(!brief.contains("private"))
    }

    @Test
    func codexCombinesLegacyEventsAndCompletedItemsWithoutLosingRepeatedTurns() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let turn = """
        {"type":"event_msg","payload":{"type":"task_started"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Build"}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"Build"}]}}}
        {"type":"response_item","payload":{"type":"message","role":"developer","content":"private"}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","changes":{"file.swift":{"diff":"private"}}}}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"Done"}]}}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"Done"}}
        """
        let file = try write(".codex/sessions/2026/12/01/rollout-thread.jsonl", turn + "\n" + turn)
        let transcript = try #require(AgentHistory.load(.init(kind: .codex, path: file.path)))
        #expect(transcript.turns.map(\.prompt) == ["Build", "Build"])
        #expect(transcript.turns.map(\.answer) == ["Done", "Done"])
        let offset = turn.utf8.prefix { $0 != 10 }.count + 1
        #expect(transcript.turns.map(\.id) == [offset, offset + turn.utf8.count + 1])
        #expect(transcript.turns.first?.files == ["file.swift"])
    }

    @Test
    func exactPhrasesHideScatteredMatchesAndKeepFuzzyFallback() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = ".claude/projects/app/"
        try write(folder + "spread.jsonl", #"{"type":"user","message":{"role":"user","content":"Map of leaves and spices"}}"#)
        #expect(AgentHistory.search(query: "maple spice", home: root.path).count == 1)
        try write(folder + "exact.jsonl", #"{"type":"user","message":{"role":"user","content":"Maple Spíce"}}"#)
        #expect(AgentHistory.search(query: "maple spice", home: root.path).map(\.title) == ["Maple Spíce"])
    }

    @Test
    func searchOpensTheMatchingTurnAfterNewMessagesArrive() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let prompt = #"{"type":"user","message":{"role":"user","content":"Check a build"}}"#
        let samples = """
        \(prompt)
        {"type":"assistant","message":{"role":"assistant","content":"All checks passed."}}
        \(prompt)
        {"type":"assistant","message":{"role":"assistant","content":"\(String(repeating: ".", count: 249))Turbine testing"}}
        """
        let rootPath = ".claude/projects/repo/"
        for id in 1 ... 19 {
            try write(rootPath + "\(id).jsonl", prompt)
        }
        let file = try write(rootPath + "20.jsonl", samples)
        let results = AgentHistory.search(query: "turbine testing", home: root.path)
        #expect(results.count == 1)
        let hit = try #require(results.first)
        #expect(hit.snippet.contains("Turbine testing"))
        #expect(hit.source.path == file.path)
        try write(rootPath + "20.jsonl", samples + "\n" + prompt)
        let transcript = try #require(AgentHistory.load(hit.source))
        #expect(transcript.turns.firstIndex { $0.id == hit.turnID } == 1)
        #expect(AgentHistory.search(query: "turbine testing", kinds: [.codex], home: root.path).isEmpty)
    }

    @Test
    func antigravityShowsTheLatestRequestBeforeTheFirstReply() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let path = ".gemini/antigravity-cli/brain/run/.system_generated/logs/transcript.jsonl"
        var log = #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>Compare builds</USER_REQUEST>"}"#
        func request(_ tool: String, _ args: String) throws -> AgentHistory.Turn {
            log += """

            {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","thinking":"private","tool_calls":[{"name":"\(tool)","args":\(
                args
            )}]}
            {"type":"GENERIC","source":"MODEL","content":"private output"}
            """
            let file = try write(path, log)
            let source = AgentHistory.Source(kind: .antigravity, path: file.path)
            return try #require(AgentHistory.load(source)?.turns.last)
        }
        let first = try request("read_file", #"{"Path":"/tmp/HermitHandoffs/brief.txt"}"#)
        #expect(first.toolDetail == nil)
        let next = try request("run_command", #"{"CommandLine":"private","toolSummary":"Comparing builds"}"#)
        #expect(next.toolDetail == "Comparing builds")
        #expect(next.steps.last?.tools == ["read_file", "run_command"])
        #expect(next.answer.isEmpty)
        #expect(try request("run_command", #"{"CommandLine":"private","toolSummary":"Run private"}"#).toolDetail == nil)
        #expect(try request("run_command", #"{"CommandLine":"private","toolSummary":"one\ntwo"}"#).toolDetail == nil)
        #expect(try request("call_mcp_tool", #"{"ToolName":"get_builds"}"#).toolDetail == "get_builds")
        #expect(try request("read_file", #"{"Path":"/tmp/project/Build.md"}"#).toolDetail == "Build.md")
        #expect(try request("unknown", "{}").toolDetail == nil)
    }

    @Test
    func searchSkipsChildrenPrivateFilesAndLinksButKeepsHealthyResults() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ".gemini/antigravity-cli/brain/"
        let data = """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>marigold</USER_REQUEST><ADDITIONAL_METADATA>private"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","content":"OK","tool_calls":[{"name":"edit_file","args":{"Path":"README"}}]}
        """
        let primary = try write(agent + "root/.system_generated/logs/transcript.jsonl", data)
        try write(agent + "root/.system_generated/subagents/worker.json", #"{"conversationId":"child"}"#)
        try write(agent + "child/.system_generated/logs/transcript.jsonl", data)
        let claude = #"{"type":"user","message":{"role":"user","content":"marigold"}}"#
        try write(".claude/projects/app/hidden.jsonl", #"{"private":true}"# + "\n" + claude)
        try write(".claude/projects/app/agent-1.jsonl", claude)
        try write(".claude/projects/app/bad.jsonl", "false\nnot json\n{")
        let target = try write("real.jsonl", claude)
        let link = root.appendingPathComponent(".claude/projects/app/linked.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(AgentHistory.load(.init(kind: .claude, path: link.path)) == nil)
        try write(".codex/sessions/2026/01/01/rollout-child.jsonl", """
        {"type":"session_meta","payload":{"source":{"subagent":"worker"}}}
        {"type":"event_msg","payload":{"type":"user_message","message":"marigold"}}
        """)
        let results = AgentHistory.search(query: "marigold", home: root.path)
        #expect(results.map(\.source.path) == [primary.path])
        let match = try #require(results.first)
        let transcript = try #require(AgentHistory.load(match.source))
        #expect(transcript.turns.first?.files == ["README"])
        #expect(transcript.turns.first?.prompt == "marigold")
    }

    @Test
    func searchLimitsRecentFilesAndStopsOnCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = ".claude/projects/example/"
        let oldest = try write(folder + "old.jsonl", #"{"type":"user","message":{"role":"user","content":"Zircon"}}"#)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: oldest.path)
        for id in 0 ..< AgentHistory.fileLimit {
            try write(folder + "\(id).jsonl", #"{"type":"user","message":{"role":"user","content":"Current"}}"#)
        }
        let home = root.path
        #expect(AgentHistory.search(query: "Zircon", home: home).isEmpty)
        #expect(AgentHistory.search(query: "Current", home: home).count == AgentHistory.resultLimit)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return AgentHistory.search(query: "Current", home: home)
        }
        #expect(await cancelled.value.isEmpty)
    }

    @Test
    func largeFileKeepsAbsoluteOffsetsAndRejectsPrivateHeaders() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let prefix = "{}\n" + String(repeating: "x", count: 1_100_000) + "\n"
        let message = #"{"type":"event_msg","payload":{"type":"user_message","message":"Q"}}"#
        let path = ".codex/sessions/2026/01/01/rollout-task.jsonl"
        let file = try write(path, prefix + message + "\n{")
        let source = AgentHistory.Source(kind: .codex, path: file.path)
        let recent = try #require(AgentHistory.load(source))
        #expect(recent.partial)
        #expect(recent.turns.first?.id == prefix.utf8.count)
        try write(path, #"{"type":"session_meta","payload":{"ephemeral":true}}"# + "\n" + prefix + message)
        #expect(AgentHistory.load(source) == nil)
    }
}
