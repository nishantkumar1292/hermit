import Foundation

/// Read the agent's own files on demand. A live tab requires an exact match.
/// Search results can open saved text, but cannot identify a live tab.
enum AgentHistory {
    struct Source: Hashable {
        let kind: ResumableAgentKind
        let path: String
    }

    struct Transcript: Equatable {
        let source: Source
        let turns: [Turn]
        let partial: Bool
        let project: String

        /// Keep short updates together. Bound the extra work when earlier replies contain large tables.
        var recentTurns: ArraySlice<Turn> {
            guard !turns.isEmpty else { return [] }
            var first = turns.count - 1
            var budget = 16384
            for index in turns.indices.suffix(16).reversed() {
                let turn = turns[index]
                budget -= turn.prompt.utf8.count + (turn.recap?.utf8.count ?? 0)
                for step in turn.steps {
                    budget -= step.text.utf8.count + step.tools.reduce(0) { $0 + $1.utf8.count }
                }
                guard budget >= 0 else { break }
                first = index
            }
            return turns[first...]
        }
    }

    struct Turn: Identifiable, Equatable {
        struct Step: Equatable {
            var text = ""
            var tools: [String] = []
        }

        /// The byte offset stays the same when the file grows.
        let id: Int
        let prompt: String
        var isTask = false
        var steps: [Step] = []
        var finishedAt: Date?
        var durationMS: Int?
        var recap: String?
        /// Only a display label for the most recent request. Never include command lines or tool results.
        var toolDetail: String?
        /// Paths that an edit tool named. A request can fail or need permission.
        var files: [String] = []

        var answer: String { Self.text(in: steps[...]) }

        private static func text(in steps: ArraySlice<Step>) -> String {
            steps.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        }

        /// Limit the number of separate Markdown views in a long run. Keep the full text.
        var displaySteps: [Step] {
            if steps.count <= 16 { return steps }
            let older = steps.dropLast(15)
            return [Step(text: Self.text(in: older), tools: older.flatMap(\.tools))] + steps.suffix(15)
        }

        mutating func appendText(_ text: String) {
            toolDetail = nil
            if steps.last?.tools.isEmpty == true {
                steps[steps.count - 1].text += "\n\n" + text
            } else {
                steps.append(Step(text: text))
            }
        }

        mutating func appendTool(_ name: String, detail: String? = nil) {
            if steps.isEmpty { steps.append(Step()) }
            steps[steps.count - 1].tools.append(name)
            toolDetail = detail
        }
    }

    static func load(_ source: Source) -> Transcript? {
        guard !Task.isCancelled, let handle = AgentConversation.openHistoryFile(source.path) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end > 0, (try? handle.seek(toOffset: 0)) != nil else { return nil }
        let limit = 1_048_576
        let start = max(0, Int(end) - limit)
        var parser = Parser(kind: source.kind)
        if start > 0 {
            // The session header can mark a child or private conversation.
            guard let head = try? handle.read(upToCount: limit), let end = head.firstIndex(of: 10),
                  let record = json(head[..<end]), parser.accepts(record),
                  (try? handle.seek(toOffset: UInt64(start - 1))) != nil
            else { return nil }
        }
        guard let data = try? handle.read(upToCount: start > 0 ? limit + 1 : limit) else { return nil }
        for line in data.split(separator: 10, omittingEmptySubsequences: false).dropFirst(start > 0 ? 1 : 0) {
            if Task.isCancelled { return nil }
            guard !line.isEmpty, let record = json(line) else { continue }
            guard parser.accepts(record) else { return nil }
            parser.append(record, offset: max(0, start - 1) + line.startIndex)
        }
        guard !parser.turns.isEmpty else { return nil }
        return Transcript(source: source, turns: parser.turns, partial: start > 0, project: parser.project)
    }

    private typealias Object = [String: Any]

    private static func json(_ data: Data) -> Object? {
        (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    private struct Parser {
        let kind: ResumableAgentKind
        var project = ""
        var turns: [Turn] = []
        var seen: Set<String> = []
        var editTargets: Set<String> = []
        var lastCodexMessage: (value: (String, String), completed: Bool)?

        mutating func accepts(_ record: Object) -> Bool {
            let metadata = record["type"] as? String == "session_meta" ? record["payload"] as? Object ?? record : record
            let source = metadata["source"]
            guard metadata["isPrivate"] as? Bool != true, metadata["private"] as? Bool != true,
                  metadata["isTemporary"] as? Bool != true, metadata["ephemeral"] as? Bool != true,
                  (source as? Object)?["subagent"] == nil, (source as? String)?.lowercased().contains("subagent") != true
            else { return false }
            if project.isEmpty, let cwd = metadata["cwd"] as? String, cwd.hasPrefix("/") {
                project = (cwd as NSString).lastPathComponent
            }
            return true
        }

        mutating func append(_ record: Object, offset: Int) {
            guard record["isSidechain"] as? Bool != true, record["isMeta"] as? Bool != true else { return }
            let payload = record["type"] as? String == "event_msg" ? record["payload"] as? Object : nil
            let item = payload?["type"] as? String == "item_completed" ? payload?["item"] as? Object : nil
            if let id = record["uuid"] as? String ?? item?["id"] as? String, !seen.insert(id).inserted { return }
            if kind == .claude, record["type"] as? String == "assistant", let message = record["message"] as? Object,
               message["role"] as? String == "assistant", let blocks = message["content"] as? [Object]
            {
                appendClaudeBlocks(blocks, offset: offset)
                return
            }
            if kind == .claude, record["type"] as? String == "system", let index = turns.indices.last {
                switch record["subtype"] as? String {
                case "turn_duration":
                    turns[index].durationMS = record["durationMs"] as? Int
                    if let time = record["timestamp"] as? String {
                        turns[index].finishedAt = (try? Date(time, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                            ?? (try? Date(time, strategy: .iso8601))
                    }
                case "away_summary": turns[index].recap = record["content"] as? String
                default: break
                }
                return
            }
            if payload?["type"] as? String == "task_started" { lastCodexMessage = nil }
            if let message = AgentConversation.message(record, kind: kind) {
                if kind == .codex {
                    // A rollout can contain both the legacy event and the completed item.
                    if let last = lastCodexMessage, last.value == message, last.completed != (item != nil) {
                        lastCodexMessage = nil
                        return
                    }
                    lastCodexMessage = (message, item != nil)
                }
                if message.role == "User" || message.role == "Task" {
                    editTargets.removeAll(keepingCapacity: true)
                    turns.append(Turn(id: offset, prompt: message.text, isTask: message.role == "Task"))
                    return
                }
                if turns.isEmpty { turns.append(Turn(id: offset, prompt: "")) }
                turns[turns.count - 1].appendText(message.text)
            }
            guard !turns.isEmpty else { return }
            switch kind {
            case .claude: break
            case .codex:
                guard let payload else { return }
                let event = item ?? payload
                switch event["type"] as? String {
                case "CommandExecution",
                     "exec_command_end": addTool("exec_command")
                case "FileChange",
                     "patch_apply_end":
                    guard event["success"] as? Bool != false, let changes = event["changes"] as? Object else { return }
                    addTool("apply_patch", paths: changes.keys.sorted())
                case "McpToolCall":
                    if let tool = event["tool"] as? String { addTool(tool) }
                default: break
                }
            case .antigravity:
                guard record["type"] as? String == "PLANNER_RESPONSE", record["source"] as? String == "MODEL",
                      let calls = record["tool_calls"] as? [Object]
                else { return }
                for call in calls {
                    guard let name = call["name"] as? String else { continue }
                    let args = call["args"] as? Object
                    let path = ["edit_file", "write_file"].contains(name) ? args?["Path"] as? String : nil
                    addTool(name, paths: path.map { [$0] } ?? [], detail: Self.antigravityDetail(name, args: args))
                }
            }
        }

        private static func antigravityDetail(_ name: String, args: Object?) -> String? {
            let value: String?
            switch name {
            case "run_command":
                value = args?["toolSummary"] as? String
                if let command = args?["CommandLine"] as? String, !command.isEmpty, value?.contains(command) == true { return nil }
            case "call_mcp_tool":
                value = args?["ToolName"] as? String
            case "read_file",
                 "edit_file",
                 "write_file",
                 "view_file":
                guard let path = args?["Path"] as? String, !path.contains("/HermitHandoffs/") else { return nil }
                value = (path as NSString).lastPathComponent
            default: return nil
            }
            guard let label = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty, label.utf8.count <= 240, label.rangeOfCharacter(from: .controlCharacters) == nil
            else { return nil }
            return label
        }

        mutating func appendClaudeBlocks(_ blocks: [Object], offset: Int) {
            var lines: [String] = []
            func flushText() {
                let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                lines.removeAll(keepingCapacity: true)
                guard !text.isEmpty else { return }
                if turns.isEmpty { turns.append(Turn(id: offset, prompt: "")) }
                turns[turns.count - 1].appendText(text)
            }
            for block in blocks {
                switch (block["type"] as? String)?.lowercased() {
                case "text":
                    if let text = block["text"] as? String { lines.append(text) }
                case "tool_use":
                    flushText()
                    guard !turns.isEmpty, let name = block["name"] as? String else { continue }
                    let input = block["input"] as? Object
                    let path = ["Edit", "Write", "MultiEdit"].contains(name) ? input?["file_path"] as? String : nil
                    addTool(name, paths: path.map { [$0] } ?? [])
                default: continue
                }
            }
            flushText()
        }

        mutating func addTool(_ name: String, paths: [String] = [], detail: String? = nil) {
            let index = turns.count - 1
            if !name.isEmpty, name.utf8.count <= 128, !name.contains(where: \.isWhitespace) {
                turns[index].appendTool(name, detail: detail)
            }
            for path in paths where !path.isEmpty && path.utf8.count < 4096 && !path.contains(where: \.isNewline) {
                if editTargets.insert(path).inserted { turns[index].files.append(path) }
            }
        }
    }
}
