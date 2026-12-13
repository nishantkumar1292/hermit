import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "AntigravityAdapter")

/// Pure parser for Antigravity (`agy`) `.system_generated/logs/transcript.jsonl` records.
struct AntigravityTranscriptParser {
    private var activeTurnID: String?
    private var pendingToolCallQueue: [AgentToolCall] = []
    private var suppressedToolIDs: Set<String> = []

    /// Parses one Antigravity `transcript.jsonl` line into canonical events.
    mutating func parseLine(_ line: String) -> [AgentNormalizedEvent] {
        guard let root = JSONValue.parse(line),
              let type = root["type"]?.stringValue
        else { return [] }

        let stepIndex = root["step_index"]?.intValue ?? 0
        let status = root["status"]?.stringValue?.uppercased() ?? "DONE"
        let timestamp = parseISO8601(root["created_at"]?.stringValue) ?? Date()

        switch type {
        case "USER_INPUT":
            let rawContent = root["content"]?.stringValue ?? ""
            let cleaned = Self.stripUserRequestEnvelope(rawContent)
            guard !cleaned.isEmpty else { return [] }
            let turnID = "agy-step-\(stepIndex)"
            activeTurnID = turnID
            pendingToolCallQueue.removeAll()
            suppressedToolIDs.removeAll()
            return [.turnStarted(AgentTurnStartPayload(turnID: turnID, userText: cleaned, timestamp: timestamp))]

        case "PLANNER_RESPONSE":
            return parsePlannerResponse(root, stepIndex: stepIndex, status: status, timestamp: timestamp)

        case "GENERIC":
            return parseGenericToolResult(root, status: status, timestamp: timestamp)

        case "ERROR_MESSAGE":
            let message = root["error"]?.stringValue ?? root["content"]?.stringValue ?? "Antigravity error"
            return [.systemNotice(
                turnID: activeTurnID,
                notice: AgentSystemNotice(level: .error, title: "Error", message: message),
                timestamp: timestamp
            )]

        case "SYSTEM_MESSAGE",
             "CHECKPOINT":
            return []

        default:
            return []
        }
    }

    /// Removes `<USER_REQUEST>`, `<ADDITIONAL_METADATA>`, and `<USER_SETTINGS_CHANGE>` tags.
    static func stripUserRequestEnvelope(_ raw: String) -> String {
        if let start = raw.range(of: "<USER_REQUEST>"),
           let end = raw.range(of: "</USER_REQUEST>", range: start.upperBound ..< raw.endIndex)
        {
            return String(raw[start.upperBound ..< end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Private helpers

    private mutating func parsePlannerResponse(
        _ root: JSONValue,
        stepIndex: Int,
        status: String,
        timestamp: Date
    ) -> [AgentNormalizedEvent] {
        var events: [AgentNormalizedEvent] = []

        if let model = root["model"]?.stringValue, !model.isEmpty {
            events.append(.sessionMetadata(AgentSessionMetadataUpdate(modelName: model)))
        }

        let inputTokens = root["input_tokens"]?.intValue ?? 0
        let outputTokens = root["output_tokens"]?.intValue ?? 0
        let cacheRead = root["cache_read_tokens"]?.intValue ?? 0
        if inputTokens > 0 || outputTokens > 0 || cacheRead > 0 {
            events.append(.tokenUsageRecorded(
                turnID: activeTurnID,
                usage: AgentTokenUsage(
                    inputTokens: inputTokens,
                    outputTokens: outputTokens,
                    cachedInputTokens: cacheRead
                )
            ))
        }

        if let thinking = root["thinking"]?.stringValue, !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let blockID = "agy-think-\(stepIndex)"
            events.append(.thinkingDelta(AgentThinkingDeltaPayload(
                turnID: activeTurnID,
                blockID: blockID,
                delta: thinking,
                timestamp: timestamp
            )))
            if status == "DONE" {
                events.append(.thinkingCompleted(AgentThinkingCompletedPayload(
                    turnID: activeTurnID,
                    blockID: blockID,
                    timestamp: timestamp
                )))
            }
        }

        if let content = root["content"]?.stringValue, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            events.append(.markdownCompleted(AgentTextBlockPayload(
                turnID: activeTurnID,
                blockID: "agy-md-\(stepIndex)",
                text: content,
                timestamp: timestamp
            )))
        }

        let toolCalls = root["tool_calls"]?.arrayValue ?? []
        for (idx, callObj) in toolCalls.enumerated() {
            let name = callObj["name"]?.stringValue ?? "tool"
            let args = callObj["args"] ?? .object([:])
            let callID = "agy-tool-\(stepIndex)-\(idx)"
            events.append(contentsOf: parseAntigravityToolCall(
                callID: callID,
                name: name,
                args: args,
                timestamp: timestamp
            ))
        }

        if status == "RUNNING" {
            events.append(.runStateChanged(.running))
        } else if toolCalls.isEmpty, status == "DONE" {
            events.append(.turnCompleted(AgentTurnCompletionPayload(turnID: activeTurnID, timestamp: timestamp)))
        }

        return events
    }

    private mutating func parseAntigravityToolCall(
        callID: String,
        name: String,
        args: JSONValue,
        timestamp: Date
    ) -> [AgentNormalizedEvent] {
        var events: [AgentNormalizedEvent] = []
        let parsedArgs = Self.unwrapStringifiedArgs(args)
        var emittedRichCard = false

        switch name {
        case "update_steps":
            if let steps = parsedArgs["steps"]?.arrayValue {
                let items: [AgentPlanItem] = steps.enumerated().map { idx, step in
                    let title = step["title"]?.stringValue ?? "Step \(idx + 1)"
                    let rawStatus = step["status"]?.stringValue ?? "pending"
                    let status: AgentPlanItem.Status = switch rawStatus {
                    case "in_progress": .inProgress
                    case "done": .done
                    case "skipped": .skipped
                    case "failed": .failed
                    default: .pending
                    }
                    return AgentPlanItem(id: "agy-plan-\(idx)", title: title, status: status)
                }
                if !items.isEmpty {
                    emittedRichCard = true
                    events.append(.planUpdated(
                        turnID: activeTurnID,
                        checklist: AgentPlanChecklist(title: "Checklist", items: items),
                        timestamp: timestamp
                    ))
                }
            }

        case "ask_question":
            if let rawQuestions = parsedArgs["questions"]?.arrayValue {
                let questions: [AgentPromptQuestion] = rawQuestions.enumerated().compactMap { idx, item in
                    guard let prompt = item["question"]?.stringValue else { return nil }
                    let options: [AgentPromptOption] = (item["options"]?.arrayValue ?? []).enumerated().map { optIdx, opt in
                        let label = opt.stringValue ?? opt["label"]?.stringValue ?? "Option \(optIdx + 1)"
                        return AgentPromptOption(id: label, label: label, kind: .choice)
                    }
                    return AgentPromptQuestion(
                        id: "agy-q-\(idx)",
                        prompt: prompt,
                        options: options,
                        allowsMultipleSelection: item["is_multi_select"]?.boolValue ?? false,
                        allowsFreeform: true
                    )
                }
                if !questions.isEmpty {
                    emittedRichCard = true
                    events.append(.pendingPromptChanged(.userQuestion(AgentUserQuestionRequest(
                        id: callID,
                        title: "Antigravity Question",
                        questions: questions,
                        harnessRequestID: callID
                    ))))
                }
            }

        case "invoke_subagent":
            emittedRichCard = true
            let role = parsedArgs["Role"]?.stringValue ?? parsedArgs["TypeName"]?.stringValue ?? "Subagent"
            let prompt = parsedArgs["Prompt"]?.stringValue
            let summary = AgentSubagentSummary(
                id: callID,
                name: role,
                role: parsedArgs["TypeName"]?.stringValue ?? role,
                modelName: parsedArgs["Model"]?.stringValue,
                harnessKind: .antigravity,
                status: .running,
                currentActivity: prompt.map { String($0.prefix(120)) },
                stepCount: 0
            )
            events.append(.subagentUpdated(AgentSubagentUpdatePayload(
                turnID: activeTurnID,
                summary: summary,
                addTimelineCard: true,
                timestamp: timestamp
            )))

        case "swarm":
            let action = parsedArgs["action"]?.stringValue ?? ""
            if action == "add", let workerName = parsedArgs["name"]?.stringValue {
                emittedRichCard = true
                let summary = AgentSubagentSummary(
                    id: "swarm:\(workerName)",
                    name: workerName,
                    role: "Swarm Worker",
                    modelName: parsedArgs["model"]?.stringValue,
                    harnessKind: .antigravity,
                    status: .running,
                    currentActivity: parsedArgs["brief"]?.stringValue.map { String($0.prefix(120)) },
                    stepCount: 0
                )
                events.append(.subagentUpdated(AgentSubagentUpdatePayload(
                    turnID: activeTurnID,
                    summary: summary,
                    addTimelineCard: true,
                    timestamp: timestamp
                )))
            }

        case "write_file",
             "edit_file":
            if let path = parsedArgs["Path"]?.stringValue {
                let oldText = parsedArgs["Target"]?.stringValue ?? ""
                let newText = parsedArgs["Replacement"]?.stringValue ?? parsedArgs["Content"]?.stringValue ?? ""
                let changeKind: AgentFileChangeKind = (name == "write_file" && oldText.isEmpty) ? .added : .modified
                var diffLines = ["--- a/\(path)", "+++ b/\(path)", "@@ -1 +1 @@"]
                if !oldText.isEmpty {
                    diffLines.append(contentsOf: oldText.split(separator: "\n", omittingEmptySubsequences: false).map { "-\($0)" })
                }
                if !newText.isEmpty {
                    diffLines.append(contentsOf: newText.split(separator: "\n", omittingEmptySubsequences: false).map { "+\($0)" })
                }
                events.append(.diffRecorded(
                    turnID: activeTurnID,
                    diff: AgentFileDiff(
                        id: "\(callID):\(path)",
                        path: path,
                        changeKind: changeKind,
                        unifiedDiff: diffLines.joined(separator: "\n")
                    ),
                    timestamp: timestamp
                ))
            }

        default:
            break
        }

        let summary = Self.summarizeAntigravityTool(name: name, args: parsedArgs)
        let pathArg = parsedArgs["Path"]?.stringValue
        let call = AgentToolCall(
            id: callID,
            name: name,
            summary: summary,
            inputPreview: parsedArgs.displayPreview,
            status: .running,
            filePaths: pathArg.map { [$0] } ?? []
        )
        pendingToolCallQueue.append(call)
        if emittedRichCard {
            suppressedToolIDs.insert(callID)
        } else {
            events.insert(.toolCallUpdated(turnID: activeTurnID, toolCall: call, timestamp: timestamp), at: 0)
        }
        return events
    }

    private mutating func parseGenericToolResult(_ root: JSONValue, status: String, timestamp: Date) -> [AgentNormalizedEvent] {
        guard !pendingToolCallQueue.isEmpty else { return [] }
        var call = pendingToolCallQueue.removeFirst()
        let content = root["content"]?.stringValue ?? ""
        let error = root["error"]?.stringValue
        call.outputPreview = error ?? content
        call.status = (status == "ERROR" || error != nil) ? .failed : .succeeded
        let wasSuppressed = suppressedToolIDs.remove(call.id) != nil
        if wasSuppressed, call.status != .failed {
            return []
        }
        return [.toolCallUpdated(turnID: activeTurnID, toolCall: call, timestamp: timestamp)]
    }

    private static func unwrapStringifiedArgs(_ args: JSONValue) -> JSONValue {
        guard let dict = args.objectValue else { return args }
        var unwrapped: [String: JSONValue] = [:]
        for (key, value) in dict {
            if let str = value.stringValue,
               (str.hasPrefix("\"") && str.hasSuffix("\""))
               || (str.hasPrefix("{") && str.hasSuffix("}"))
               || (str.hasPrefix("[") && str.hasSuffix("]")),
               let parsed = JSONValue.parse(str)
            {
                unwrapped[key] = parsed
            } else {
                unwrapped[key] = value
            }
        }
        return .object(unwrapped)
    }

    private static func summarizeAntigravityTool(name: String, args: JSONValue) -> String {
        if let summary = args["toolSummary"]?.stringValue, !summary.isEmpty {
            return summary
        }
        if let path = args["Path"]?.stringValue {
            return "\(name) \((path as NSString).lastPathComponent)"
        }
        if let cmd = args["CommandLine"]?.stringValue {
            return cmd.count > 72 ? String(cmd.prefix(71)) + "…" : cmd
        }
        if let query = args["query"]?.stringValue {
            return "Search: \(query)"
        }
        if name == "swarm", let action = args["action"]?.stringValue {
            if let target = args["name"]?.stringValue {
                return "Swarm \(action): \(target)"
            }
            return "Swarm \(action)"
        }
        return name
    }

    private func parseISO8601(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

/// Discovers Antigravity conversations, subagent descriptors, Swarm state (`plan.json`, `members.json`, `board.jsonl`),
/// and top-level Markdown/media artifacts under `~/.gemini/antigravity-cli/`.
enum AntigravityBrainDiscovery {
    struct DiscoveredConversation: Hashable {
        var conversationID: String
        var brainDirectory: String
        var transcriptPath: String
        var title: String?
    }

    /// Finds the active root Antigravity conversation matching `workingDirectory`.
    /// When `createdAfter` is set (live Companion CLI launch time), ignores conversations
    /// whose transcript was created earlier so a fresh CLI pane does not hijack another window.
    static func findActiveConversation(
        workingDirectory: String,
        antigravityHome: String = "\(NSHomeDirectory())/.gemini/antigravity-cli",
        createdAfter: Date? = nil,
        fileManager: FileManager = .default
    ) -> DiscoveredConversation? {
        let normalizedCWD = (workingDirectory as NSString).standardizingPath
        let dbPath = (antigravityHome as NSString).appendingPathComponent("conversation_summaries.db")
        let brainRoot = (antigravityHome as NSString).appendingPathComponent("brain")
        let cutoff = createdAfter?.addingTimeInterval(-15)

        let sql = """
        SELECT conversation_id, title, preview
        FROM conversation_summaries
        WHERE workspace_uris LIKE ?
          AND (parent_conversation_id IS NULL OR parent_conversation_id = '')
          AND (killed IS NULL OR killed = 0)
        ORDER BY last_modified_time DESC
        LIMIT 5
        """
        let rows = SQLiteReadOnlyStore.query(databasePath: dbPath, sql: sql, bindings: ["%\(normalizedCWD)%"])
        for row in rows {
            guard let convID = row["conversation_id"], !convID.isEmpty else { continue }
            let brainDir = (brainRoot as NSString).appendingPathComponent(convID)
            let transcriptPath = transcriptPath(forBrainDirectory: brainDir)
            guard fileManager.fileExists(atPath: transcriptPath) else { continue }
            if let cutoff,
               let attrs = try? fileManager.attributesOfItem(atPath: transcriptPath)
            {
                let created = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date) ?? .distantPast
                if created < cutoff { continue }
            }
            return DiscoveredConversation(
                conversationID: convID,
                brainDirectory: brainDir,
                transcriptPath: transcriptPath,
                title: row["title"]?.isEmpty == false ? row["title"] : row["preview"]
            )
        }

        // Fallback: filter brain folders by `cutoff` BEFORE reading any subagent JSON or transcript bytes
        // so polling an idle Antigravity pane never scans hundreds of older conversations.
        guard let entries = try? fileManager.contentsOfDirectory(atPath: brainRoot) else { return nil }

        struct RawCandidate {
            let convID: String
            let brainDir: String
            let transcript: String
            let mtime: Date
        }

        var recentEntries: [RawCandidate] = []
        for entry in entries where !entry.hasPrefix(".") {
            let brainDir = (brainRoot as NSString).appendingPathComponent(entry)
            let transcript = transcriptPath(forBrainDirectory: brainDir)
            guard let attrs = try? fileManager.attributesOfItem(atPath: transcript),
                  let mtime = attrs[.modificationDate] as? Date
            else { continue }
            if let cutoff {
                let created = (attrs[.creationDate] as? Date) ?? mtime
                if created < cutoff { continue }
            }
            recentEntries.append(RawCandidate(convID: entry, brainDir: brainDir, transcript: transcript, mtime: mtime))
        }
        guard !recentEntries.isEmpty else { return nil }

        // Only collect child IDs from candidate folders (or all folders when unfiltered) so we exclude workers/subagents.
        let childScanEntries = cutoff == nil ? entries : recentEntries.map(\.convID)
        let childIDs = collectChildConversationIDs(brainRoot: brainRoot, entries: childScanEntries, fileManager: fileManager)

        struct TranscriptCandidate {
            let convID: String
            let brainDir: String
            let transcript: String
            let matchesCWD: Bool
            let hasSwarm: Bool
            let mtime: Date
        }

        var candidates: [TranscriptCandidate] = []
        for item in recentEntries where !childIDs.contains(item.convID) {
            let planPath = (item.brainDir as NSString).appendingPathComponent(".system_generated/swarm/plan.json")
            let hasSwarm = fileManager.fileExists(atPath: planPath)
            let matchesCWD = !normalizedCWD.isEmpty && transcriptMentionsCWD(item.transcript, cwd: normalizedCWD)
            candidates.append(TranscriptCandidate(
                convID: item.convID,
                brainDir: item.brainDir,
                transcript: item.transcript,
                matchesCWD: matchesCWD,
                hasSwarm: hasSwarm,
                mtime: item.mtime
            ))
        }

        let best: TranscriptCandidate? = if let cwdMatch = candidates
            .filter(\.matchesCWD)
            .max(by: { $0.mtime < $1.mtime })
        {
            cwdMatch
        } else {
            candidates.max { lhs, rhs in
                if lhs.hasSwarm != rhs.hasSwarm {
                    return !lhs.hasSwarm && rhs.hasSwarm
                }
                return lhs.mtime < rhs.mtime
            }
        }
        return best.map {
            DiscoveredConversation(conversationID: $0.convID, brainDirectory: $0.brainDir, transcriptPath: $0.transcript)
        }
    }

    private static func collectChildConversationIDs(
        brainRoot: String,
        entries: [String],
        fileManager: FileManager
    ) -> Set<String> {
        var childIDs: Set<String> = []
        for entry in entries where !entry.hasPrefix(".") {
            let brainDir = (brainRoot as NSString).appendingPathComponent(entry)
            let subDir = (brainDir as NSString).appendingPathComponent(".system_generated/subagents")
            if let subFiles = try? fileManager.contentsOfDirectory(atPath: subDir) {
                for file in subFiles where file.hasSuffix(".json") {
                    let path = (subDir as NSString).appendingPathComponent(file)
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                       let json = JSONValue.parse(String(decoding: data, as: UTF8.self)),
                       let convID = json["conversationId"]?.stringValue,
                       convID != entry
                    {
                        childIDs.insert(convID)
                    }
                }
            }
            let membersPath = (brainDir as NSString).appendingPathComponent(".system_generated/swarm/members.json")
            if let data = try? Data(contentsOf: URL(fileURLWithPath: membersPath)),
               let json = JSONValue.parse(String(decoding: data, as: UTF8.self)),
               let membersObj = json["members"]?.objectValue
            {
                for (_, info) in membersObj {
                    let role = info["role"]?.stringValue?.lowercased()
                    if role != "coordinator",
                       let convID = info["conversation_id"]?.stringValue,
                       convID != entry
                    {
                        childIDs.insert(convID)
                    }
                }
            }
        }
        return childIDs
    }

    private static func transcriptMentionsCWD(_ transcriptPath: String, cwd: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: transcriptPath) else { return false }
        defer { try? handle.close() }
        let prefix = handle.readData(ofLength: 32768)
        guard !prefix.isEmpty else { return false }
        let text = String(decoding: prefix, as: UTF8.self)
        return text.contains(cwd)
    }

    /// Loads live `AgentSwarmState` from `brain/<id>/.system_generated/swarm/{plan.json, members.json, board.jsonl}`.
    static func loadSwarmState(
        brainDirectory: String,
        antigravityHome: String = "\(NSHomeDirectory())/.gemini/antigravity-cli",
        fileManager: FileManager = .default
    ) -> AgentSwarmState? {
        let swarmDir = (brainDirectory as NSString).appendingPathComponent(".system_generated/swarm")
        guard fileManager.fileExists(atPath: swarmDir) else { return nil }

        let planPath = (swarmDir as NSString).appendingPathComponent("plan.json")
        let membersPath = (swarmDir as NSString).appendingPathComponent("members.json")
        let boardPath = (swarmDir as NSString).appendingPathComponent("board.jsonl")
        let brainRoot = (antigravityHome as NSString).appendingPathComponent("brain")

        var title = "Active Swarm"
        var goal = ""
        var tasksMap: [String: String] = [:]
        var threads: [AgentSwarmThread] = []

        if let data = try? Data(contentsOf: URL(fileURLWithPath: planPath)),
           let json = JSONValue.parse(String(decoding: data, as: UTF8.self))
        {
            if let goalTitle = json["goal"]?["title"]?.stringValue, !goalTitle.isEmpty {
                title = goalTitle
            }
            if let goalLine = json["goal"]?["line"]?.stringValue {
                goal = goalLine
            }
            if let rawTasks = json["tasks"]?.objectValue {
                for (name, desc) in rawTasks {
                    if let text = desc.stringValue {
                        tasksMap[name] = text
                    }
                }
            }
            if let rawThreads = json["threads"]?.arrayValue {
                threads = rawThreads.compactMap { entry in
                    guard let id = entry["id"]?.stringValue,
                          let tTitle = entry["title"]?.stringValue
                    else { return nil }
                    let tGoal = entry["goal"]?.stringValue ?? ""
                    let members = entry["tasks"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    return AgentSwarmThread(id: id, title: tTitle, goal: tGoal, memberNames: members)
                }
            }
        }

        var boardMessages: [AgentSwarmMessage] = []
        var lastPostByAgent: [String: String] = [:]
        if let boardText = try? String(contentsOfFile: boardPath, encoding: .utf8) {
            for line in boardText.split(separator: "\n") {
                guard let msg = JSONValue.parse(String(line)),
                      let seq = msg["seq"]?.intValue,
                      let agent = msg["agent"]?.stringValue,
                      let text = msg["text"]?.stringValue
                else { continue }
                boardMessages.append(AgentSwarmMessage(
                    seq: seq,
                    agent: agent,
                    text: text,
                    timestamp: msg["time"]?.stringValue,
                    kind: msg["kind"]?.stringValue
                ))
                let compact = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
                lastPostByAgent[agent] = String(compact.prefix(120))
            }
        }

        var members: [AgentSwarmMember] = []
        if let data = try? Data(contentsOf: URL(fileURLWithPath: membersPath)),
           let json = JSONValue.parse(String(decoding: data, as: UTF8.self))
        {
            if let swarmTitle = json["title"]?.stringValue, !swarmTitle.isEmpty {
                title = swarmTitle
            }
            if let membersObj = json["members"]?.objectValue {
                for (name, info) in membersObj.sorted(by: { $0.key < $1.key }) {
                    let convID = info["conversation_id"]?.stringValue
                    let phase = info["phase"]?.stringValue ?? "RUNNING"
                    let wakeMode = info["wake_mode"]?.stringValue?.lowercased()
                    let killed = info["killed"]?.boolValue ?? false
                    let status: AgentSubagentStatus = if killed {
                        .failed
                    } else if phase.uppercased() == "RUNNING",
                              let wakeMode,
                              !wakeMode.isEmpty,
                              wakeMode != "working"
                    {
                        .waiting
                    } else {
                        AgentSubagentStatus(harnessStatus: phase)
                    }
                    let model = info["applied_model"]?.stringValue ?? info["model"]?.stringValue
                    let role = tasksMap[name] ?? info["role"]?.stringValue
                    let childTranscript = convID.map { id in
                        transcriptPath(forBrainDirectory: (brainRoot as NSString).appendingPathComponent(id))
                    }
                    members.append(AgentSwarmMember(
                        name: name,
                        model: model,
                        status: status,
                        role: role,
                        lastPost: lastPostByAgent[name],
                        conversationID: convID,
                        transcriptPath: childTranscript
                    ))
                }
            }
        } else if !tasksMap.isEmpty {
            for (name, taskDesc) in tasksMap.sorted(by: { $0.key < $1.key }) {
                members.append(AgentSwarmMember(
                    name: name,
                    status: .running,
                    role: taskDesc,
                    lastPost: lastPostByAgent[name]
                ))
            }
        }

        guard !members.isEmpty || !threads.isEmpty || !boardMessages.isEmpty else { return nil }
        return AgentSwarmState(
            title: title,
            goal: goal,
            threads: threads,
            members: members,
            boardMessages: boardMessages,
            planPath: fileManager.fileExists(atPath: planPath) ? planPath : nil,
            boardPath: fileManager.fileExists(atPath: boardPath) ? boardPath : nil
        )
    }

    /// Discovers subagents recorded in `brain/<id>/.system_generated/subagents/<child-id>.json`.
    /// By default excludes conversation IDs already owned by `.system_generated/swarm/members.json`
    /// so Swarm workers are not duplicated alongside non-Swarm subagents.
    static func discoverSubagents(
        brainDirectory: String,
        antigravityHome: String = "\(NSHomeDirectory())/.gemini/antigravity-cli",
        excludingSwarmMembers: Bool = true,
        fileManager: FileManager = .default
    ) -> [AgentSubagentSummary] {
        let subagentsDir = (brainDirectory as NSString).appendingPathComponent(".system_generated/subagents")
        guard let entries = try? fileManager.contentsOfDirectory(atPath: subagentsDir) else { return [] }
        let brainRoot = (antigravityHome as NSString).appendingPathComponent("brain")
        let excludedConvIDs: Set<String> = excludingSwarmMembers
            ? swarmMemberConversationIDs(brainDirectory: brainDirectory)
            : []

        var summaries: [AgentSubagentSummary] = []
        for entry in entries where entry.hasSuffix(".json") {
            let path = (subagentsDir as NSString).appendingPathComponent(entry)
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let json = JSONValue.parse(String(decoding: data, as: UTF8.self)),
                  let convID = json["conversationId"]?.stringValue,
                  !excludedConvIDs.contains(convID)
            else { continue }

            let stateStr = json["state"]?.stringValue?.uppercased() ?? "ALIVE"
            let status: AgentSubagentStatus = if stateStr.contains("DONE") || stateStr.contains("COMPLETED") {
                .done
            } else if stateStr.contains("FAIL") || stateStr.contains("ERROR") || stateStr.contains("KILL") {
                .failed
            } else if stateStr.contains("WAIT") || stateStr.contains("IDLE") {
                .waiting
            } else {
                .running
            }

            let descriptor = json["subagentDescriptor"]
            let role = descriptor?["role"]?.stringValue ?? "Subagent"
            let typeName = descriptor?["typeName"]?.stringValue
            let childTranscript = transcriptPath(forBrainDirectory: (brainRoot as NSString).appendingPathComponent(convID))
            summaries.append(AgentSubagentSummary(
                id: convID,
                name: role,
                role: typeName ?? role,
                harnessKind: .antigravity,
                status: status,
                currentActivity: typeName,
                stepCount: 0,
                transcriptPath: childTranscript,
                conversationID: convID
            ))
        }
        return summaries.sorted { $0.name < $1.name }
    }

    private static func swarmMemberConversationIDs(brainDirectory: String) -> Set<String> {
        let membersPath = (brainDirectory as NSString).appendingPathComponent(".system_generated/swarm/members.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: membersPath)),
              let json = JSONValue.parse(String(decoding: data, as: UTF8.self)),
              let membersObj = json["members"]?.objectValue
        else { return [] }
        return Set(membersObj.values.compactMap { $0["conversation_id"]?.stringValue })
    }

    /// Discovers top-level Markdown artifacts (`*.md`) and media files (`media__*`) inside `brain/<id>/`.
    static func discoverArtifacts(
        brainDirectory: String,
        fileManager: FileManager = .default
    ) -> [AgentMediaArtifact] {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: brainDirectory) else { return [] }
        var artifacts: [AgentMediaArtifact] = []
        for entry in entries.sorted() where !entry.hasPrefix(".") && entry != "scratch" {
            let fullPath = (brainDirectory as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDir), !isDir.boolValue else { continue }
            if entry.hasSuffix(".md") || entry.hasPrefix("media__") {
                artifacts.append(AgentMediaArtifact(
                    id: "agy-art-\(entry)",
                    title: entry,
                    path: fullPath
                ))
            }
        }
        return artifacts
    }

    /// Standard transcript path under a conversation brain folder.
    static func transcriptPath(forBrainDirectory brainDirectory: String) -> String {
        (brainDirectory as NSString).appendingPathComponent(".system_generated/logs/transcript.jsonl")
    }
}

/// Unified Antigravity (`agy`) adapter supporting Native (`agy acp --stdio` + live brain Swarm/Subagent watching)
/// and Companion Mode (`~/.gemini/antigravity-cli/brain/<id>/`).
@MainActor
final class AntigravityAdapter: AgentAdapter {
    let harnessKind: AgentHarnessKind = .antigravity
    let connectionMode: AgentConnectionMode
    var capabilities: AgentAdapterCapabilities {
        connectionMode == .nativeProtocol ? .fullNative : .companionLive
    }

    let events: AsyncStream<AgentNormalizedEvent>

    private let continuation: AsyncStream<AgentNormalizedEvent>.Continuation
    private let processTransport: any ProcessTransport
    private let fileTransport: any FileTailTransport
    private weak var ptyBridge: (any PTYBridgeTransport)?
    private let antigravityHome: String

    private var acpAdapter: GenericACPAdapter?
    private var streamJSONProcess: (any ProcessTransport)?
    private var streamJSONReaderTask: Task<Void, Never>?
    private var forwardTask: Task<Void, Never>?
    private var companionTailTask: Task<Void, Never>?
    private var brainWatcherTask: Task<Void, Never>?
    private var knownArtifactIDs: Set<String> = []

    init(
        mode: AgentConnectionMode = .nativeProtocol,
        processTransport: any ProcessTransport = LocalProcessTransport(),
        fileTransport: any FileTailTransport = LocalFileTailTransport(),
        ptyBridge: (any PTYBridgeTransport)? = nil,
        antigravityHome: String = "\(NSHomeDirectory())/.gemini/antigravity-cli"
    ) {
        connectionMode = mode
        self.processTransport = processTransport
        self.fileTransport = fileTransport
        self.ptyBridge = ptyBridge
        self.antigravityHome = antigravityHome
        let pair = AsyncStream<AgentNormalizedEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: AgentAdapterStartConfig) async throws {
        if connectionMode == .nativeProtocol {
            do {
                try await startNativeACP(configuration: configuration)
            } catch let error as AgentAdapterError {
                switch error {
                case .binaryNotFound:
                    throw error
                default:
                    logger.warning("agy acp startup failed (\(error.englishDescription, privacy: .public)); falling back to stream-json")
                    if let acpAdapter {
                        await acpAdapter.stop()
                        self.acpAdapter = nil
                    }
                    try startNativeStreamJSONFallback(configuration: configuration)
                }
            }
        } else {
            try await startCompanion(configuration: configuration)
        }
    }

    func sendPrompt(_ text: String, attachments: [AgentAttachment]) async throws {
        if let acpAdapter {
            try await acpAdapter.sendPrompt(text, attachments: attachments)
            return
        }
        if let streamJSONProcess {
            let payload: JSONValue = .object([
                "type": .string("user"),
                "message": .object([
                    "role": .string("user"),
                    "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                ]),
            ])
            try streamJSONProcess.writeLine(payload.encodeCompactString())
            continuation.yield(.turnStarted(AgentTurnStartPayload(userText: text, attachments: attachments)))
            return
        }
        guard let bridge = ptyBridge else {
            throw AgentAdapterError.unsupportedOperation("sendPrompt without PTY bridge")
        }
        bridge.sendInput(text.hasSuffix("\n") ? text : "\(text)\r")
        continuation.yield(.runStateChanged(.running))
    }

    func interrupt() async throws {
        if let acpAdapter {
            try await acpAdapter.interrupt()
        } else if let streamJSONProcess {
            streamJSONProcess.sendInterrupt()
        } else {
            ptyBridge?.sendInterrupt()
        }
    }

    func respond(to response: AgentPromptResponse) async throws {
        if let acpAdapter {
            try await acpAdapter.respond(to: response)
        } else {
            continuation.yield(.pendingPromptChanged(nil))
        }
    }

    func setModel(_ modelID: String) async throws {
        if let acpAdapter {
            try await acpAdapter.setModel(modelID)
        }
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(modelName: modelID)))
    }

    func setReasoningEffort(_ effort: AgentReasoningEffort) async throws {
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(reasoningEffort: effort)))
    }

    func setApprovalPolicy(_ policy: AgentApprovalPolicy) async throws {
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(approvalPolicy: policy)))
    }

    func stop() async {
        forwardTask?.cancel()
        streamJSONReaderTask?.cancel()
        companionTailTask?.cancel()
        brainWatcherTask?.cancel()
        forwardTask = nil
        streamJSONReaderTask = nil
        companionTailTask = nil
        brainWatcherTask = nil
        streamJSONProcess?.terminate()
        streamJSONProcess = nil
        if let acpAdapter {
            await acpAdapter.stop()
            self.acpAdapter = nil
        }
        continuation.finish()
    }

    private func startNativeStreamJSONFallback(configuration: AgentAdapterStartConfig) throws {
        let binaryName = configuration.customBinaryPath ?? "agy"
        guard let executablePath = CLIPathResolver.resolve(binaryName) else {
            throw AgentAdapterError.binaryNotFound(binaryName)
        }
        var args = [
            "--print",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
        ]
        if let model = configuration.modelName, !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }
        if let effort = configuration.reasoningEffort {
            args.append(contentsOf: ["--effort", effort.rawValue])
        }
        if let resumeID = configuration.externalSessionID, !resumeID.isEmpty {
            args.append(contentsOf: ["--resume", resumeID])
        }

        let transport = LocalProcessTransport()
        let env = CLIPathResolver.childEnvironment(overrides: configuration.environmentOverrides)
        try transport.start(
            executablePath: executablePath,
            arguments: args,
            workingDirectory: configuration.workingDirectory,
            environment: env
        )
        streamJSONProcess = transport
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: configuration.externalSessionID,
            modelName: configuration.modelName,
            reasoningEffort: configuration.reasoningEffort,
            connectionMode: .nativeProtocol
        )))
        continuation.yield(.runStateChanged(.idle))

        streamJSONReaderTask?.cancel()
        streamJSONReaderTask = Task { [weak self, transport] in
            var parser = ClaudeEventParser()
            for await line in transport.stdoutLines {
                guard !Task.isCancelled, let self else { break }
                for event in parser.parseLine(line) {
                    continuation.yield(event)
                }
            }
            self?.continuation.yield(.runStateChanged(.idle))
        }
    }

    // MARK: - Native ACP startup

    private func startNativeACP(configuration: AgentAdapterStartConfig) async throws {
        var acpConfig = configuration
        if acpConfig.customBinaryPath == nil {
            acpConfig.customBinaryPath = "agy"
        }
        if acpConfig.customArguments.isEmpty {
            var args = ["acp", "--stdio"]
            if configuration.approvalPolicy == .never {
                args.append("--dangerously-skip-permissions")
            }
            acpConfig.customArguments = args
        }

        let acp = GenericACPAdapter(
            harnessKind: .antigravity,
            command: ["agy", "acp", "--stdio"],
            transport: processTransport
        )
        acpAdapter = acp

        forwardTask?.cancel()
        forwardTask = Task { [weak self, antigravityHome] in
            for await event in acp.events {
                guard !Task.isCancelled, let self else { break }
                if case let .sessionMetadata(meta) = event, let sessionID = meta.externalSessionID, !sessionID.isEmpty {
                    let brainDir = ((antigravityHome as NSString).appendingPathComponent("brain") as NSString)
                        .appendingPathComponent(sessionID)
                    startBrainDirectoryWatcher(brainDirectory: brainDir)
                }
                continuation.yield(event)
            }
        }

        try await acp.start(configuration: acpConfig)
    }

    // MARK: - Companion Mode startup

    private func startCompanion(configuration: AgentAdapterStartConfig) async throws {
        let brainDir: String
        let transcriptPath: String
        let convID: String

        if let explicitTranscript = configuration.transcriptPath, fileTransport.fileExists(at: explicitTranscript) {
            transcriptPath = explicitTranscript
            // .../brain/<convID>/.system_generated/logs/transcript.jsonl
            brainDir = (((explicitTranscript as NSString)
                    .deletingLastPathComponent as NSString)
                .deletingLastPathComponent as NSString)
                .deletingLastPathComponent
            convID = configuration.externalSessionID ?? (brainDir as NSString).lastPathComponent
        } else if let discovered = AntigravityBrainDiscovery.findActiveConversation(
            workingDirectory: configuration.workingDirectory,
            antigravityHome: antigravityHome,
            createdAfter: configuration.processStartDate
        ) {
            brainDir = discovered.brainDirectory
            transcriptPath = discovered.transcriptPath
            convID = discovered.conversationID
            if let title = discovered.title {
                continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(title: title)))
            }
        } else {
            throw AgentAdapterError.sessionNotStarted
        }

        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: convID,
            transcriptPath: transcriptPath,
            connectionMode: .companionJSONL
        )))

        companionTailTask?.cancel()
        companionTailTask = Task { [weak self, fileTransport] in
            var parser = AntigravityTranscriptParser()
            for await batch in fileTransport.tailLineBatches(at: transcriptPath, pollInterval: .milliseconds(150)) {
                guard !Task.isCancelled, let self else { break }
                var batchEvents: [AgentNormalizedEvent] = []
                batchEvents.reserveCapacity(batch.count)
                for line in batch {
                    batchEvents.append(contentsOf: parser.parseLine(line))
                }
                if !batchEvents.isEmpty {
                    continuation.yield(.batch(batchEvents))
                }
            }
        }

        startBrainDirectoryWatcher(brainDirectory: brainDir)
    }

    private func startBrainDirectoryWatcher(brainDirectory: String) {
        brainWatcherTask?.cancel()
        brainWatcherTask = Task { [weak self, antigravityHome] in
            var lastSwarm: AgentSwarmState?
            var lastEmittedSubagents: [String: AgentSubagentSummary] = [:]
            while !Task.isCancelled {
                guard let self else { break }
                if let swarm = AntigravityBrainDiscovery.loadSwarmState(
                    brainDirectory: brainDirectory,
                    antigravityHome: antigravityHome
                ), swarm != lastSwarm {
                    lastSwarm = swarm
                    continuation.yield(.swarmUpdated(swarm))
                }

                let swarmConversationIDs = Set((lastSwarm?.members ?? []).compactMap(\.conversationID))
                let subagents = AntigravityBrainDiscovery.discoverSubagents(
                    brainDirectory: brainDirectory,
                    antigravityHome: antigravityHome
                )
                for subagent in subagents {
                    if let convID = subagent.conversationID, swarmConversationIDs.contains(convID) {
                        continue
                    }
                    if lastEmittedSubagents[subagent.id] != subagent {
                        lastEmittedSubagents[subagent.id] = subagent
                        continuation.yield(.subagentUpdated(AgentSubagentUpdatePayload(
                            summary: subagent,
                            addTimelineCard: false
                        )))
                    }
                }

                let artifacts = AntigravityBrainDiscovery.discoverArtifacts(brainDirectory: brainDirectory)
                for artifact in artifacts where !knownArtifactIDs.contains(artifact.id) {
                    knownArtifactIDs.insert(artifact.id)
                    continuation.yield(.mediaArtifactAdded(turnID: nil, artifact: artifact, timestamp: Date()))
                }

                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }
}
