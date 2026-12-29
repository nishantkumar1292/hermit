import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentConversationTests {
    @Test
    func readsOnlyConversationMessages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(ResumableAgentKind, String, String)] = [
            (
                .codex,
                #"{"type":"event_msg","payload":{"type":"user_message","message":"Goal"}}"# + "\n" +
                    #"{"type":"event_msg","payload":{"type":"agent_message","message":"Done"}}"# + "\n" +
                    #"{"type":"response_item","payload":{"type":"function_call_output","output":"secret"}}"#,
                "User: Goal\n\nAssistant: Done"
            ),
            (.codex, """
            {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"Goal"}]}}}
            {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"OK"}]}}}
            """, "User: Goal\n\nAssistant: OK"),
            (
                .claude,
                #"{"type":"user","message":{"role":"user","content":"Goal"}}"# + "\n" +
                    #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking"}, {"type":"text","text":"Done"}]}}"# +
                    "\n" +
                    #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"secret"}]}}"#,
                "User: Goal\n\nAssistant: Done"
            ),
            (
                .antigravity,
                #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>Goal</USER_REQUEST><ADDITIONAL_METADATA>"}"# +
                    "\n" +
                    #"{"type":"PLANNER_RESPONSE","source":"MODEL","content":"Done","thinking":"secret"}"# + "\n" +
                    #"{"type":"GENERIC","source":"MODEL","content":"secret"}"#,
                "User: Goal\n\nAssistant: Done"
            ),
        ]
        for (kind, data, expected) in cases {
            let file = root.appendingPathComponent(UUID().uuidString)
            try data.write(to: file, atomically: true, encoding: .utf8)
            #expect(AgentConversation.readTranscript(path: file.path, kind: kind) == expected)
        }
    }

    @Test
    func claudeCanUseThePhysicalPathOfATemporaryProject() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = home.appendingPathComponent(".claude/projects/-private-tmp-demo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = folder.appendingPathComponent("session.jsonl")
        try Data().write(to: file)
        for path in ["/tmp/demo", "/private/tmp/demo"] {
            #expect(AgentConversation.claudeFiles(home: home.path, directory: path, id: "session") == [file.path])
        }
    }

    @Test
    func rejectsAmbiguousOpenFiles() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let projects = home.appendingPathComponent(".claude/projects/repo")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let first = projects.appendingPathComponent("first.jsonl")
        let second = projects.appendingPathComponent("second.jsonl")
        let record = #"{"type":"user","message":{"role":"user","content":"Goal"}}"#
        try record.write(to: first, atomically: true, encoding: .utf8)
        try record.write(to: second, atomically: true, encoding: .utf8)
        #expect(AgentConversation.recentText(kind: .claude, openFiles: [first.path], home: home.path) == "User: Goal")
        #expect(AgentConversation.recentText(kind: .claude, openFiles: [first.path, second.path], home: home.path) == nil)
    }

    @Test
    func ambiguousAntigravityConversationsNeverUseModificationTime() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folders = ["amber", "blue"].map {
            home.appendingPathComponent(".gemini/antigravity-cli/brain/\($0)/.system_generated")
        }
        for folder in folders {
            let logs = folder.appendingPathComponent("logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let transcript = logs.appendingPathComponent("transcript.jsonl")
            let message = #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Goal"}"#
            let large = String(repeating: "x", count: 1_100_000) + "\n" + message + "\n{"
            try large.write(to: transcript, atomically: true, encoding: .utf8)
        }
        let files = folders.map(\.path)
        let text = AgentConversation.recentText(kind: .antigravity, openFiles: [files[0]], home: home.path)
        #expect(text == "[Earlier conversation omitted]\n\nUser: Goal")
        #expect(AgentConversation.recentText(kind: .antigravity, openFiles: files, home: home.path) == nil)
    }
}
