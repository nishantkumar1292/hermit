import Foundation

/// Read saved messages only when the user searches local history.
enum AgentHistory {
    struct Source: Hashable {
        let kind: ResumableAgentKind
        let path: String
    }

    struct Transcript {
        let turns: [Turn]
        let project: String
    }

    struct Turn {
        /// The byte offset stays the same when the file grows.
        let id: Int
        let prompt: String
        var answer = ""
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
        return Transcript(turns: parser.turns, project: parser.project)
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
            if payload?["type"] as? String == "task_started" { lastCodexMessage = nil }
            guard let message = AgentConversation.message(record, kind: kind) else { return }
            if kind == .codex {
                // A rollout can contain both the legacy event and the completed item.
                if let last = lastCodexMessage, last.value == message, last.completed != (item != nil) {
                    lastCodexMessage = nil
                    return
                }
                lastCodexMessage = (message, item != nil)
            }
            if message.role == "User" || message.role == "Task" {
                turns.append(Turn(id: offset, prompt: message.text))
                return
            }
            if turns.isEmpty { turns.append(Turn(id: offset, prompt: "")) }
            let index = turns.count - 1
            if !turns[index].answer.isEmpty { turns[index].answer += "\n\n" }
            turns[index].answer += message.text
        }
    }
}
