import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentToolsTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let claude = ".claude.json"
    private let codex = ".codex/config.toml"
    private let agy = ".gemini/config/mcp_config.json"

    private func write(_ path: String, _ text: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: home.appendingPathComponent(path), encoding: .utf8)
    }

    private func cleanup() {
        try? FileManager.default.removeItem(at: home)
    }

    @Test
    func addsMissingServersInEveryDirectionAndSkipsPrivateSettings() async throws {
        defer { cleanup() }
        try write(codex, "# Preserve this.\n[mcp_servers.figma]\nurl = 'https://example.org/mcp'\n")
        try write(claude, #"{"other":"preserve","mcpServers":{"tasks":{"type":"http","url":"https://tasks.example.org/mcp"}}}"#)
        try write(agy, #"""
        {"mcpServers":{
          "linear":{"serverUrl":"https://linear.example.org/mcp"},
          "slack":{"serverUrl":"https://slack.example.org/mcp","headers":{"Authorization":"Bearer PRIVATE"}},
          "script":{"command":"local-server"}
        }}
        """#)
        let tools = AgentTools(home: home)
        let before = await tools.review()
        #expect(before.unreadable.isEmpty)
        #expect(Set(before.suggested.keys) == ["mcp:linear", "mcp:tasks", "mcp:figma"])
        #expect(before.missing(from: .antigravity, in: .codex) == ["linear", "script", "slack"])
        try await tools.share(before.suggested, from: before)
        let after = await tools.review()
        #expect(after.suggested.isEmpty)
        #expect(after.missing(from: .codex, in: .claude).isEmpty)
        #expect(after.missing(from: .claude, in: .antigravity).isEmpty)
        #expect(after.missing(from: .antigravity, in: .codex) == ["script", "slack"])
        #expect(try read(codex).hasPrefix("# Preserve this."))
        #expect(try read(claude).contains(#""other":"preserve""#))
        for file in [codex, claude] {
            #expect(try !read(file).contains("PRIVATE"))
            #expect(try !read(file).contains("local-server"))
        }
        try await tools.share(["mcp:slack": .antigravity, "mcp:script": .antigravity], from: after)
        let final = await tools.review()
        #expect(final.items.allSatisfy { !$0.canShare && !$0.conflict })
        for file in [codex, claude] {
            #expect(try read(file).contains("Bearer PRIVATE"))
            let attributes = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(file).path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test
    func linksWholeSkillsAndRespectsConflictingSources() async throws {
        defer { cleanup() }
        try write(".claude/skills/plan/SKILL.md", "first")
        try write(".claude/skills/plan/check.sh", "script")
        try write(".claude/skills/notes/SKILL.md", "notes")
        try write(".gemini/config/skills/plan/SKILL.md", "second")
        try write(".codex/skills/code/SKILL.md", "code")
        try write(".codex/skills/.system/system/SKILL.md", "builtin")
        try write("some-project/.claude/skills/project/SKILL.md", "project")
        let tools = AgentTools(home: home)
        let before = await tools.review()
        #expect(before.items.count == 3)
        #expect(before.items.first { $0.name == "plan" }?.conflict == true)
        #expect(Set(before.suggested.keys) == ["skill:notes", "skill:code"])
        var selection = before.suggested
        selection["skill:plan"] = .claude
        try await tools.share(selection, from: before)
        #expect(try read(".codex/skills/plan/check.sh") == "script")
        #expect(try read(".gemini/config/skills/plan/SKILL.md") == "second")
        #expect(try read(".agents/skills/notes/SKILL.md") == "notes")
        #expect(try read(".claude/skills/code/SKILL.md") == "code")
        #expect(try read(".gemini/config/skills/code/SKILL.md") == "code")
        try write(".claude/skills/plan/SKILL.md", "changed")
        #expect(try read(".codex/skills/plan/SKILL.md") == "changed")
        let after = await tools.review()
        #expect(after.items.allSatisfy { !$0.canShare })
    }

    @Test
    func rejectsChangedDefinitionsButPreservesUnrelatedUpdates() async throws {
        defer { cleanup() }
        try write(agy, #"{"mcpServers":{"new":{"serverUrl":"https://example.org/mcp"}}}"#)
        let tools = AgentTools(home: home)
        let review = await tools.review()
        #expect(review.suggested.count == 1)
        try write(agy, #"{"mcpServers":{"new":{"command":"unexpected"}}}"#)
        await #expect(throws: (any Error).self) { try await tools.share(review.suggested, from: review) }
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(codex).path))
        try write(agy, #"{"mcpServers":{"new":{"serverUrl":"https://example.org/mcp"}}}"#)
        try write(claude, #"{"lastRun":5}"#)
        try await tools.share(review.suggested, from: review)
        #expect(try read(claude).contains(#""lastRun":5"#))
        #expect(try read(codex).contains("https://example.org/mcp"))
    }

    @Test
    func automaticSharingSkipsOldDisabledConflictingAndPrivateEntries() async throws {
        defer { cleanup() }
        try write(agy, #"""
        {"mcpServers":{
          "disabled":{"serverUrl":"https://d.example.org/mcp"},
          "conflict":{"serverUrl":"https://c.example.org/mcp"},
          "skipped":{"serverUrl":"https://k.example.org/mcp"},
          "private":{"serverUrl":"https://p.example.org/mcp?key=private"},
          "manual":{"command":"echo"},
          "fresh":{"serverUrl":"https://f.example.org/mcp"}
        }}
        """#)
        try write(codex, """
        [mcp_servers.disabled]
        enabled = false
        url = "https://d.example.org/mcp"
        [mcp_servers.conflict]
        url = "https://other.example.org/mcp"
        """)
        try write(".gemini/config/skills/new/SKILL.md", "new")
        let tools = AgentTools(home: home)
        let known = try await tools.shareNew(since: ["mcp:skipped"])
        #expect(known.count == 7)
        let shared = try AgentMCP.entries(in: Data(read(claude).utf8), for: .claude)
        #expect(Set(shared.keys) == ["fresh"])
        #expect(try read(".claude/skills/new/SKILL.md") == "new")
        try write(claude, "{}")
        #expect(try await tools.shareNew(since: known) == known)
        #expect(try read(claude) == "{}")
        #expect(try read(codex).contains("enabled = false"))
    }

    @Test
    func leavesInvalidLinkedAndOccupiedPathsIntact() async throws {
        defer { cleanup() }
        try write(agy, #"{"mcpServers":{"new":{"serverUrl":"https://example.org/mcp"}}}"#)
        try write(codex, "bad TOML")
        try write("other.json", "{}")
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(claude),
            withDestinationURL: home.appendingPathComponent("other.json")
        )
        try write(".claude/skills/demo/SKILL.md", "new")
        try write(".agents/skills/demo", "existing")
        let tools = AgentTools(home: home)
        let review = await tools.review()
        #expect(Set(review.unreadable) == [.claude, .codex])
        #expect(review.suggested == ["skill:demo": .claude])
        await #expect(throws: (any Error).self) { try await tools.share(review.suggested, from: review) }
        await #expect(throws: (any Error).self) { try await tools.shareNew(since: []) }
        #expect(try read(codex) == "bad TOML")
        #expect(try read("other.json") == "{}")
        #expect(try read(".agents/skills/demo") == "existing")
    }
}
