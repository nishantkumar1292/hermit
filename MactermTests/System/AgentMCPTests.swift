import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentMCPTests {
    @Test
    func all_clients_read_the_same_stdio_command_and_http_headers() throws {
        let json = Data(#"""
        {"mcpServers":{
          "local":{"command":"node","args":["/path with spaces/test.js"],"env":{"EXAMPLE":"a \"quote\" and \\ slash"}},
          "remote":{"type":"streamable-http","url":"https://example.org/mcp","headers":{"X-Sample":"sample"}}
        }}
        """#.utf8)
        let entries = try AgentMCP.entries(in: json, for: .claude)
        let servers = try #require(portable(entries))
        #expect(servers.count == 2)
        let requiresReview = servers.values.allSatisfy(\.needsReview)
        #expect(requiresReview)
        for kind in ResumableAgentKind.allCases {
            let output = try AgentMCP.adding(servers, to: Data(), for: kind)
            #expect(try AgentMCP.entries(in: output, for: kind) == entries)
            #expect(try AgentMCP.adding(servers, to: output, for: kind) == output)
        }
    }

    @Test
    func json_insertion_preserves_other_values_and_skips_occupied_names() throws {
        let source = Data(#"{"mcpServers":{"new":{"command":"tool"},"off":{"command":"tool"},"unknown":{"command":"tool"}}}"#.utf8)
        let servers = try #require(try portable(AgentMCP.entries(in: source, for: .antigravity)))
        let target = Data(#"""
        {"extra":[{"mcpServers":{"keep":12345678901234567890123456789012345678901234567890}}],
        "comment":"braces {} and a quote \"","mcp\u0053ervers":{"off":{"disabled":true},"unknown":{"future":1}}}
        """#.utf8)
        let output = try AgentMCP.adding(servers, to: target, for: .antigravity)
        let insertion = #""new":{"command":"tool"},"#
        let rest = String(decoding: output, as: UTF8.self).replacingOccurrences(of: insertion, with: "")
        #expect(Data(rest.utf8) == target)
        let entries = try AgentMCP.entries(in: output, for: .antigravity)
        #expect(entries["off"] == .disabled)
        #expect(entries["unknown"] == .unsupported)
        #expect(entries["new"] == servers["new"].map(AgentMCP.Entry.portable))
    }

    @Test
    func codex_preserves_comments_and_refuses_conflicting_tables() throws {
        let source = Data(#"{"mcpServers":{"sample":{"type":"http","url":"https://example.org/mcp"}}}"#.utf8)
        let servers = try #require(try portable(AgentMCP.entries(in: source, for: .claude)))
        #expect(servers["sample"]?.needsReview == false)
        let target = Data("# Keep this comment.\n[projects.other]\nvalue = 123".utf8)
        let output = try AgentMCP.adding(servers, to: target, for: .codex)
        #expect(output.starts(with: target))
        #expect(throws: (any Error).self) {
            try AgentMCP.adding(servers, to: Data("mcp_servers = 7".utf8), for: .codex)
        }
        #expect(throws: (any Error).self) {
            try AgentMCP.adding(servers, to: Data(#"{"mcpServers":null}"#.utf8), for: .claude)
        }
    }

    @Test
    func restrictions_invalid_rows_and_transport_mismatches_stay_occupied() throws {
        let data = Data("""
        [mcp_servers.hidden]
        command = "program"
        enabled = false
        [mcp_servers.filtered]
        url = "https://example.org/mcp"
        enabled_tools = ["list"]
        [mcp_servers.environment]
        command = "program"
        env_vars = ["EXAMPLE"]
        [mcp_servers.literal]
        command = "program"
        env_vars = []
        [mcp_servers.expanded]
        command = "program"
        args = ["${EXAMPLE}"]
        """.utf8)
        let entries = try AgentMCP.entries(in: data, for: .codex)
        #expect(entries["hidden"] == .disabled)
        for name in ["filtered", "environment", "expanded"] {
            #expect(entries[name] == .unsupported)
        }
        guard case let .portable(server) = entries["literal"] else {
            Issue.record("The command with an empty environment list must transfer.")
            return
        }
        #expect(server.needsReview)

        let invalid = Data(#"""
        {"mcpServers":{"sse":{"type":"sse","url":"https://example.org/stream"},
        "mistyped":{"url":"https://example.org/mcp"},"bad":{"command":null,"type":"http","url":"https://example.org"},
        "empty":false},"projects":{"elsewhere":{"mcpServers":{"private":{"command":"program"}}}}}
        """#.utf8)
        let errors = try AgentMCP.entries(in: invalid, for: .claude)
        #expect(errors.count == 4)
        #expect(errors.values.allSatisfy { $0 == .unsupported })
    }

    private func portable(_ entries: [String: AgentMCP.Entry]) -> [String: AgentMCP.Server]? {
        let servers: [String: AgentMCP.Server] = entries.compactMapValues {
            if case let .portable(server) = $0 {
                return server
            }
            return nil
        }
        return servers.count == entries.count ? servers : nil
    }
}
