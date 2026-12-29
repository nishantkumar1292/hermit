import Foundation

/// A handoff can send text to another provider. Require a unique process
/// match. A folder and a modification time cannot identify a conversation.
enum AgentConversation {
    static func recentText(kind: ResumableAgentKind, foregroundPID: pid_t, directory: String) -> String? {
        guard let path = livePath(kind: kind, foregroundPID: foregroundPID, directory: directory) else { return nil }
        return readTranscript(path: path, kind: kind)
    }

    static func livePath(kind: ResumableAgentKind, foregroundPID: pid_t, directory: String, includeResume: Bool = false) -> String? {
        let pids = ProcessInspector.relatedPIDs(forForegroundPID: foregroundPID).filter { pid in
            AgentIcon.match(comm: ProcessInspector.comm(pid: pid)) { ProcessInspector.argv(pid: pid) } == kind.agentIcon
        }
        let home = ProjectPath.currentHome
        var files = pids.flatMap { ProcessInspector.openFilePaths(pid: $0) }
        if kind == .claude {
            for pid in pids {
                var context = AgentSessionDiscovery.ProcessContext(kind: kind, pids: [pid], exactOnly: true)
                if includeResume {
                    context.argvByPID[pid] = ProcessInspector.argv(pid: pid)
                }
                if let match = AgentSessionDiscovery.discover(context: context) {
                    files += claudeFiles(home: home, directory: directory, id: match.session.sessionID)
                }
            }
        }
        return transcriptPath(kind: kind, openFiles: files, home: home)
    }

    static func claudeFiles(home: String, directory: String, id: String) -> [String] {
        let normalized = (directory as NSString).standardizingPath
        let project = AgentSessionDiscovery.encodeClaudeProjectPath(normalized)
        let keys = ProjectPath.physicalTemporaryPath(normalized) == normalized ? [project] : [project, "-private" + project]
        return keys.map { "\(home)/.claude/projects/\($0)/\(id).jsonl" }.filter(FileManager.default.fileExists(atPath:))
    }

    static func recentText(kind: ResumableAgentKind, openFiles: [String], home: String) -> String? {
        guard let path = transcriptPath(kind: kind, openFiles: openFiles, home: home) else { return nil }
        return readTranscript(path: path, kind: kind)
    }

    private static func transcriptPath(kind: ResumableAgentKind, openFiles: [String], home: String) -> String? {
        let root = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let paths = Set(openFiles.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        let candidates: Set<String>
        switch kind {
        case .claude:
            let prefix = root + "/.claude/projects/"
            candidates = paths.filter { path in
                guard path.hasPrefix(prefix), path.hasSuffix(".jsonl") else { return false }
                let parts = path.dropFirst(prefix.count).split(separator: "/")
                return parts.count == 2 && !parts[1].hasPrefix("agent-")
            }
        case .codex:
            candidates = codexTranscripts(paths, home: root + "/.codex")
        case .antigravity:
            let brain = root + "/.gemini/antigravity-cli/brain"
            let ids = Set(paths.compactMap { path -> String? in
                guard path.hasPrefix(brain + "/") else { return nil }
                let parts = path.dropFirst(brain.count + 1).split(separator: "/")
                guard parts.count >= 2, ResumableAgentSession.isValidSessionID(String(parts[0])) else { return nil }
                return String(parts[0])
            })
            let children = AgentSessionDiscovery.collectAntigravityChildIDs(
                brainRoot: brain, candidateIDs: Array(ids), fileManager: .default
            )
            candidates = Set(ids.subtracting(children).map { "\(brain)/\($0)/.system_generated/logs/transcript.jsonl" })
        }
        guard candidates.count == 1, let path = candidates.first,
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path,
              (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular
        else { return nil }
        return path
    }

    /// New Codex versions hold a writer lock between writes to the rollout.
    private static func codexTranscripts(_ paths: Set<String>, home: String) -> Set<String> {
        let locks = home + "/thread-writer-locks/"
        let prefix = home + "/sessions/"
        var candidates = paths.filter { $0.hasPrefix(prefix) }
        let ids = paths.compactMap { path -> String? in
            guard path.hasPrefix(locks), path.hasSuffix(".lock") else { return nil }
            let id = String(path.dropFirst(locks.count).dropLast(5))
            return UUID(uuidString: id) == nil ? nil : id
        }
        guard ids.count <= 1 else { return [] }
        if let id = ids.first {
            guard let path = codexThread(id: id, home: home)?.path else { return [] }
            candidates.insert(path)
        }
        return candidates.filter { path in
            guard path.hasPrefix(prefix) else { return false }
            let parts = path.dropFirst(prefix.count).split(separator: "/")
            return parts.count == 4 && parts[3].hasPrefix("rollout-") && parts[3].hasSuffix(".jsonl")
        }
    }

    /// A shared Codex server can have many files open. Use only the thread
    /// that the pane names. Never search for the latest file in a project.
    static func codexThread(id: String, home: String) -> (path: String, directory: String)? {
        guard UUID(uuidString: id) != nil else { return nil }
        let rows = SQLiteReadOnlyStore.query(
            databasePath: home + "/state_5.sqlite",
            sql: "SELECT rollout_path, cwd FROM threads WHERE id = ? AND archived = 0 LIMIT 1",
            bindings: [id]
        )
        guard let row = rows.first, let rawPath = row["rollout_path"], let directory = row["cwd"] else { return nil }
        let url = URL(fileURLWithPath: rawPath).standardizedFileURL
        let path = url.path
        guard path.hasPrefix(home + "/sessions/"), path.hasSuffix("-\(id).jsonl"),
              url.lastPathComponent.hasPrefix("rollout-"),
              url.resolvingSymlinksInPath().path == path,
              (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular
        else { return nil }
        return (path, directory)
    }

    /// A path can change between listing and opening. Do not follow a link or
    /// wait for a writer if a file was replaced with a pipe.
    static func openHistoryFile(_ path: String) -> FileHandle? {
        let resolved = ProjectPath.physicalTemporaryPath(path)
        let fd = open(resolved, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func transcriptTail(path: String) -> (data: Data, partial: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let limit: UInt64 = 1_048_576
        let start = end > limit ? end - limit : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(limit)), !data.isEmpty
        else { return nil }
        return (data, start > 0)
    }

    static func readTranscript(path: String, kind: ResumableAgentKind) -> String? {
        guard let (data, partial) = transcriptTail(path: path) else { return nil }
        var messages: [String] = []
        var remaining = 24000
        var omitted = partial
        for line in data.split(separator: 10).dropFirst(partial ? 1 : 0).reversed() {
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let (role, text) = message(record, kind: kind)
            else { continue }
            let clipped = text.count > 12000 ? String(text.prefix(12000)) + "\n[Message truncated]" : text
            let message = "\(role): \(clipped)"
            remaining -= message.count + 2
            if remaining < 0 {
                omitted = true
                break
            }
            messages.append(message)
        }
        guard !messages.isEmpty else { return nil }
        if omitted { messages.append("[Earlier conversation omitted]") }
        return messages.reversed().joined(separator: "\n\n")
    }

    private static func textBlocks(_ content: Any?) -> String? {
        guard let blocks = content as? [[String: Any]] else { return nil }
        return blocks.compactMap { block in
            guard let type = block["type"] as? String, type.lowercased() == "text" else { return nil }
            return block["text"] as? String
        }.joined(separator: "\n")
    }

    static func codexMessage(_ record: [String: Any]) -> (role: String, text: String?)? {
        guard record["type"] as? String == "event_msg", let payload = record["payload"] as? [String: Any] else { return nil }
        if payload["type"] as? String == "item_completed", let item = payload["item"] as? [String: Any] {
            switch item["type"] as? String {
            case "UserMessage": return ("User", textBlocks(item["content"]))
            case "AgentMessage": return ("Assistant", textBlocks(item["content"]))
            default: return nil
            }
        }
        switch payload["type"] as? String {
        case "user_message": return ("User", payload["message"] as? String)
        case "agent_message": return ("Assistant", payload["message"] as? String)
        default: return nil
        }
    }

    static func message(_ record: [String: Any], kind: ResumableAgentKind) -> (role: String, text: String)? {
        let role: String
        var content: String?
        switch kind {
        case .codex:
            guard let message = codexMessage(record) else { return nil }
            role = message.role
            content = message.text
        case .antigravity:
            content = record["content"] as? String
            switch (record["type"] as? String, record["source"] as? String) {
            case ("USER_INPUT", "USER_EXPLICIT"):
                role = "User"
                if let raw = content, raw.hasPrefix("<USER_REQUEST>") {
                    guard let close = raw.range(of: "</USER_REQUEST>") else { return nil }
                    content = String(raw[..<close.lowerBound].dropFirst("<USER_REQUEST>".count))
                }
            case ("PLANNER_RESPONSE", "MODEL"): role = "Assistant"
            default: return nil
            }
        case .claude:
            guard record["isSidechain"] as? Bool != true, record["isMeta"] as? Bool != true,
                  let type = record["type"] as? String, type == "user" || type == "assistant",
                  let message = record["message"] as? [String: Any], message["role"] as? String == type
            else { return nil }
            role = type == "user" ? "User" : "Assistant"
            content = message["content"] as? String ?? textBlocks(message["content"])
            if type == "user", let content, isTaskNotification(record, content: content) {
                guard let update = taskUpdate(content) else { return nil }
                return ("Task", update)
            }
        }
        guard let text = content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return (role, text)
    }

    /// Claude records background work as user messages. A person can also paste the same XML.
    private static func isTaskNotification(_ record: [String: Any], content: String) -> Bool {
        guard record["turnOrigin"] as? String != "human", record["promptSource"] as? String != "typed" else { return false }
        return record["turnOrigin"] as? String == "task_notification"
            || (record["origin"] as? [String: Any])?["kind"] as? String == "task-notification"
            || (record["promptSource"] as? String == "system" && content.hasPrefix("<task-notification>"))
    }

    /// Only these fields belong in chat, search results and handoffs. Ignore the routing instructions.
    private static func taskUpdate(_ envelope: String) -> String? {
        func field(_ name: String) -> String? {
            guard let start = envelope.range(of: "<\(name)>")?.upperBound,
                  let end = envelope[start...].range(of: "</\(name)>")?.lowerBound
            else { return nil }
            let value = envelope[start ..< end].trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        let summary = field("summary")
        guard let event = field("event") else { return summary ?? field("status") }
        guard var summary, summary != event else { return event }
        let prefix = "Monitor event: \""
        if summary.hasPrefix(prefix), summary.hasSuffix("\"") {
            summary = String(summary.dropFirst(prefix.count).dropLast())
        }
        return event + " · " + summary
    }
}
