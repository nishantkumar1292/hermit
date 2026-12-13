import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "ClaudeCodeAdapter")

/// Pure parser for Claude Code v2.1.346 NDJSON streams (both native `stream-json` and Companion JSONL).
struct ClaudeEventParser {
    /// Diagnostic JSONL record types emitted by Claude Code v2.1.346 that MUST be ignored
    /// (`api-request-blob` carries a full `message` object that duplicates turns).
    static let ignoredRecordTypes: Set<String> = [
        "api-request-blob",
        "api-request",
        "api-request-shape",
        "api-request-route",
        "atis-latch",
        "attachment",
        "queue-operation",
        "file-history-snapshot",
        "file-history-delta",
        "session-owner",
        "last-prompt",
        "tools-used",
    ]

    private var activeTurnID: String?
    private var activeAssistantMessageID: String?
    private var activeStreamMessageID: String?
    private var streamingBlockIDsByIndex: [Int: (id: String, kind: String)] = [:]
    private var toolCallsByID: [String: AgentToolCall] = [:]
    private var suppressedToolIDs: Set<String> = []
    private var pendingAskUserToolIDs: Set<String> = []
    private var seenPRLinks: Set<String> = []
    private(set) var continuedInSessionID: String?

    /// Parses one NDJSON line from Claude native stdout or a Companion `.jsonl` transcript.
    mutating func parseLine(_ line: String) -> [AgentNormalizedEvent] {
        guard let root = JSONValue.parse(line),
              let type = root["type"]?.stringValue
        else { return [] }

        if Self.ignoredRecordTypes.contains(type) {
            return []
        }

        let timestamp = parseISO8601(root["timestamp"]?.stringValue) ?? Date()

        switch type {
        case "system":
            return parseSystemEvent(root, timestamp: timestamp)

        case "stream_event":
            return parseStreamEvent(root, timestamp: timestamp)

        case "assistant":
            return parseAssistantRecord(root, timestamp: timestamp)

        case "user":
            return parseUserRecord(root, timestamp: timestamp)

        case "result":
            return parseResultEvent(root, timestamp: timestamp)

        case "ai-title":
            if let title = root["aiTitle"]?.stringValue, !title.isEmpty {
                return [.sessionMetadata(AgentSessionMetadataUpdate(title: title))]
            }
            return []

        case "agent-name":
            if let name = root["agentName"]?.stringValue, !name.isEmpty {
                return [.sessionMetadata(AgentSessionMetadataUpdate(title: name))]
            }
            return []

        case "permission-mode",
             "mode":
            let raw = root["permissionMode"]?.stringValue ?? root["mode"]?.stringValue ?? ""
            if let policy = mapClaudePermissionMode(raw) {
                return [.sessionMetadata(AgentSessionMetadataUpdate(approvalPolicy: policy))]
            }
            return []

        case "cost-state":
            if let cost = root["totalCostUSD"]?.doubleValue {
                return [.tokenUsageRecorded(turnID: activeTurnID, usage: AgentTokenUsage(costUSD: cost))]
            }
            return []

        case "pr-link":
            if let url = root["prUrl"]?.stringValue, !url.isEmpty {
                guard seenPRLinks.insert(url).inserted else { return [] }
                let title = root["prNumber"]?.intValue.map { "Pull Request #\($0)" } ?? "Pull Request"
                return [.systemNotice(
                    turnID: activeTurnID,
                    notice: AgentSystemNotice(level: .info, title: title, message: url),
                    timestamp: timestamp
                )]
            }
            return []

        case "continued-in":
            continuedInSessionID = root["continuedInSessionId"]?.stringValue
            return []

        default:
            return []
        }
    }

    /// Parsed native Claude CLI `control_request` ready to present as an interactive prompt.
    struct ParsedControlRequest {
        var requestID: String
        var prompt: AgentPendingPrompt
        var rawInput: JSONValue
    }

    /// Parses a native Claude CLI `control_request` (`subtype == "can_use_tool"`).
    static func parseControlRequest(_ root: JSONValue) -> ParsedControlRequest? {
        guard root["type"]?.stringValue == "control_request",
              let requestID = root["request_id"]?.stringValue,
              let request = root["request"],
              request["subtype"]?.stringValue == "can_use_tool"
        else { return nil }

        let toolName = request["tool_name"]?.stringValue ?? "Tool"
        let input = request["input"] ?? .object([:])

        if toolName == "AskUserQuestion", let rawQuestions = input["questions"]?.arrayValue, !rawQuestions.isEmpty {
            let questions = parseAskUserQuestions(rawQuestions)
            if !questions.isEmpty {
                return ParsedControlRequest(
                    requestID: requestID,
                    prompt: .userQuestion(AgentUserQuestionRequest(
                        id: "claude-q-\(requestID)",
                        title: "Claude Needs Input",
                        questions: questions,
                        harnessRequestID: requestID
                    )),
                    rawInput: input
                )
            }
        }

        let summary = summarizeToolInput(toolName: toolName, input: input)
        let risk: AgentRiskLevel = (toolName == "Bash" || toolName == "Write" || toolName == "Edit") ? .high : .medium
        let options = [
            AgentPromptOption(id: "allow", label: "Allow Once", kind: .approveOnce),
            AgentPromptOption(id: "allow_session", label: "Always Allow", kind: .approveSession),
            AgentPromptOption(id: "deny", label: "Deny", kind: .deny),
        ]
        return ParsedControlRequest(
            requestID: requestID,
            prompt: .permissionApproval(AgentPermissionRequest(
                id: "claude-perm-\(requestID)",
                title: "Allow \(toolName)?",
                detail: input["description"]?.stringValue,
                commandOrPatch: summary,
                riskLevel: risk,
                options: options,
                harnessRequestID: requestID
            )),
            rawInput: input
        )
    }

    /// Encodes a `control_response` replying to a Claude CLI `can_use_tool` control request.
    static func encodeControlResponse(
        requestID: String,
        originalInput: JSONValue,
        response: AgentPromptResponse
    ) -> JSONValue {
        switch response {
        case let .permissionDecision(_, optionID):
            if optionID == "allow" || optionID == "allow_once" || optionID == "allow_session" {
                return .object([
                    "type": .string("control_response"),
                    "response": .object([
                        "subtype": .string("success"),
                        "request_id": .string(requestID),
                        "response": .object([
                            "behavior": .string("allow"),
                            "updatedInput": originalInput,
                        ]),
                    ]),
                ])
            }
            return .object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("success"),
                    "request_id": .string(requestID),
                    "response": .object([
                        "behavior": .string("deny"),
                        "message": .string("User denied permission in Hermit."),
                    ]),
                ]),
            ])

        case let .questionAnswers(_, answers):
            var updated = originalInput.objectValue ?? [:]
            var answersMap: [String: JSONValue] = [:]
            for (qID, values) in answers {
                answersMap[qID] = .string(values.joined(separator: ", "))
            }
            updated["answers"] = .object(answersMap)
            return .object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("success"),
                    "request_id": .string(requestID),
                    "response": .object([
                        "behavior": .string("allow"),
                        "updatedInput": .object(updated),
                    ]),
                ]),
            ])

        case .dismissed:
            return .object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("success"),
                    "request_id": .string(requestID),
                    "response": .object([
                        "behavior": .string("deny"),
                        "message": .string("Dismissed by user."),
                    ]),
                ]),
            ])
        }
    }

    // MARK: - Private record parsers

    private mutating func parseSystemEvent(_ root: JSONValue, timestamp: Date) -> [AgentNormalizedEvent] {
        let subtype = root["subtype"]?.stringValue ?? ""
        switch subtype {
        case "init":
            let sessionID = root["session_id"]?.stringValue ?? root["sessionId"]?.stringValue
            let model = root["model"]?.stringValue
            let rawCommands = root["slash_commands"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let commands = rawCommands.map { name in
                AgentSlashCommand(name: name, description: "Claude command", harnessKind: .claude, source: .harness)
            }
            let policy = root["permissionMode"]?.stringValue.flatMap(mapClaudePermissionMode)
            return [.sessionMetadata(AgentSessionMetadataUpdate(
                externalSessionID: sessionID,
                modelName: model,
                approvalPolicy: policy,
                slashCommands: commands.isEmpty ? nil : commands
            ))]

        case "turn_duration":
            let pendingBg = root["pendingBackgroundAgentCount"]?.intValue ?? 0
            let pendingWf = root["pendingWorkflowCount"]?.intValue ?? 0
            if pendingBg == 0, pendingWf == 0 {
                return [.turnCompleted(AgentTurnCompletionPayload(turnID: activeTurnID, timestamp: timestamp))]
            }
            return []

        case "compact_boundary":
            let pre = root["compactMetadata"]?["preTokens"]?.intValue
            let post = root["compactMetadata"]?["postTokens"]?.intValue
            let detail = if let pre, let post {
                "Compacted context from \(pre) to \(post) tokens."
            } else {
                "Conversation context compacted."
            }
            return [.systemNotice(
                turnID: activeTurnID,
                notice: AgentSystemNotice(level: .info, title: "Context Compacted", message: detail),
                timestamp: timestamp
            )]

        case "local_command":
            if let content = root["content"]?.stringValue, !content.isEmpty {
                return [.systemNotice(
                    turnID: activeTurnID,
                    notice: AgentSystemNotice(level: .info, title: root["commandRun"]?.stringValue ?? "Command", message: content),
                    timestamp: timestamp
                )]
            }
            return []

        case "informational",
             "away_summary":
            if let content = root["content"]?.stringValue, !content.isEmpty {
                return [.systemNotice(
                    turnID: activeTurnID,
                    notice: AgentSystemNotice(level: .info, message: content),
                    timestamp: timestamp
                )]
            }
            return []

        default:
            return []
        }
    }

    private mutating func parseStreamEvent(_ root: JSONValue, timestamp: Date) -> [AgentNormalizedEvent] {
        guard let event = root["event"], let eventType = event["type"]?.stringValue else { return [] }
        // Keep subagent forwarded chunks separated from main prose if tagged with parent_tool_use_id.
        if let parentToolID = root["parent_tool_use_id"]?.stringValue, !parentToolID.isEmpty {
            if eventType == "content_block_delta",
               let text = event["delta"]?["text"]?.stringValue,
               !text.isEmpty
            {
                let summary = AgentSubagentSummary(
                    id: parentToolID,
                    name: "Claude Subagent",
                    harnessKind: .claude,
                    status: .running,
                    currentActivity: String(text.prefix(100)),
                    stepCount: 1
                )
                return [.subagentUpdated(AgentSubagentUpdatePayload(
                    turnID: activeTurnID,
                    summary: summary,
                    addTimelineCard: true,
                    timestamp: timestamp
                ))]
            }
            return []
        }

        switch eventType {
        case "message_start":
            streamingBlockIDsByIndex.removeAll()
            activeStreamMessageID = event["message"]?["id"]?.stringValue
            if let model = event["message"]?["model"]?.stringValue {
                return [.sessionMetadata(AgentSessionMetadataUpdate(modelName: model))]
            }
            return []

        case "content_block_start":
            let index = event["index"]?.intValue ?? 0
            let block = event["content_block"]
            let blockType = block?["type"]?.stringValue ?? "text"
            let blockID = block?["id"]?.stringValue ?? "claude-stream-\(activeTurnID ?? "t")-\(index)"
            streamingBlockIDsByIndex[index] = (blockID, blockType)
            if blockType == "tool_use", let name = block?["name"]?.stringValue {
                let call = AgentToolCall(id: blockID, name: name, summary: name, status: .running)
                toolCallsByID[blockID] = call
                return [.toolCallUpdated(turnID: activeTurnID, toolCall: call, timestamp: timestamp)]
            }
            return []

        case "content_block_delta":
            let index = event["index"]?.intValue ?? 0
            let delta = event["delta"]
            let deltaType = delta?["type"]?.stringValue ?? ""
            let blockID = streamingBlockIDsByIndex[index]?.id ?? "claude-stream-\(activeTurnID ?? "t")-\(index)"
            switch deltaType {
            case "text_delta":
                guard let text = delta?["text"]?.stringValue, !text.isEmpty else { return [] }
                return [.markdownDelta(AgentTextDeltaPayload(turnID: activeTurnID, blockID: blockID, delta: text, timestamp: timestamp))]

            case "thinking_delta":
                guard let thinking = delta?["thinking"]?.stringValue, !thinking.isEmpty else { return [] }
                return [.thinkingDelta(AgentThinkingDeltaPayload(
                    turnID: activeTurnID,
                    blockID: blockID,
                    delta: thinking,
                    timestamp: timestamp
                ))]

            default:
                return []
            }

        case "content_block_stop":
            let index = event["index"]?.intValue ?? 0
            if let tracked = streamingBlockIDsByIndex[index], tracked.kind == "thinking" {
                return [.thinkingCompleted(AgentThinkingCompletedPayload(
                    turnID: activeTurnID,
                    blockID: tracked.id,
                    timestamp: timestamp
                ))]
            }
            return []

        default:
            return []
        }
    }

    private mutating func parseAssistantRecord(_ root: JSONValue, timestamp: Date) -> [AgentNormalizedEvent] {
        guard let message = root["message"] else { return [] }
        // Ignore forwarded subagent assistant messages in root stream; update subagent status instead.
        if let parentToolID = root["parent_tool_use_id"]?.stringValue, !parentToolID.isEmpty {
            let textSnippet = message["content"]?.arrayValue?
                .compactMap { $0["text"]?.stringValue }
                .joined(separator: " ")
            let summary = AgentSubagentSummary(
                id: parentToolID,
                name: "Claude Subagent",
                modelName: message["model"]?.stringValue,
                harnessKind: .claude,
                status: .running,
                currentActivity: textSnippet.map { String($0.prefix(120)) },
                stepCount: 1
            )
            return [.subagentUpdated(AgentSubagentUpdatePayload(
                turnID: activeTurnID,
                summary: summary,
                addTimelineCard: true,
                timestamp: timestamp
            ))]
        }

        var events: [AgentNormalizedEvent] = []
        let msgID = message["id"]?.stringValue
        let isNewMessage = msgID != activeAssistantMessageID
        if let msgID {
            activeAssistantMessageID = msgID
        }

        let rawModel = message["model"]?.stringValue ?? root["requestedModel"]?.stringValue
        let model = (rawModel == "<synthetic>") ? nil : rawModel
        let effort = (root["perTurnEffort"]?.stringValue ?? root["effort"]?.stringValue)
            .flatMap(AgentReasoningEffort.init(harnessValue:))
        if model != nil || effort != nil || root["sessionId"]?.stringValue != nil {
            events.append(.sessionMetadata(AgentSessionMetadataUpdate(
                externalSessionID: root["sessionId"]?.stringValue ?? root["session_id"]?.stringValue,
                modelName: model,
                reasoningEffort: effort
            )))
        }

        if root["isApiErrorMessage"]?.boolValue == true {
            let errText = root["apiError"]?.displayPreview ?? "Claude API error"
            events.append(.systemNotice(
                turnID: activeTurnID,
                notice: AgentSystemNotice(level: .error, title: "API Error", message: errText),
                timestamp: timestamp
            ))
        }

        let blockIndex = root["apiBlockIndex"]?.intValue ?? 0
        let contentBlocks = message["content"]?.arrayValue ?? []
        let thinkingDuration = root["thinkingDurationMs"]?.doubleValue.map { $0 / 1000.0 }
        let matchesActiveStream = (msgID != nil && msgID == activeStreamMessageID)

        for (idx, block) in contentBlocks.enumerated() {
            let blockType = block["type"]?.stringValue ?? ""
            let streamSlotIndex = contentBlocks.count == 1 ? blockIndex : idx
            let streamedID: String? = if matchesActiveStream,
                                         let tracked = streamingBlockIDsByIndex[streamSlotIndex],
                                         tracked.kind == blockType
            {
                tracked.id
            } else {
                nil
            }
            let stableBlockID = streamedID ?? "\(msgID ?? root["uuid"]?.stringValue ?? "msg")-\(blockIndex)-\(idx)"

            switch blockType {
            case "text":
                guard let text = block["text"]?.stringValue, !text.isEmpty else { continue }
                events.append(.markdownCompleted(AgentTextBlockPayload(
                    turnID: activeTurnID,
                    blockID: stableBlockID,
                    text: text,
                    timestamp: timestamp
                )))

            case "thinking":
                guard let thinking = block["thinking"]?.stringValue, !thinking.isEmpty else { continue }
                let validDuration = thinkingDuration.flatMap { $0 > 0.05 ? $0 : nil }
                events.append(.thinkingCompleted(AgentThinkingCompletedPayload(
                    turnID: activeTurnID,
                    blockID: stableBlockID,
                    text: thinking,
                    summary: nil,
                    durationSeconds: validDuration,
                    timestamp: timestamp
                )))

            case "tool_use":
                let toolID = block["id"]?.stringValue ?? stableBlockID
                let name = block["name"]?.stringValue ?? "Tool"
                let input = block["input"] ?? .object([:])
                events.append(contentsOf: parseClaudeToolUse(
                    toolID: toolID,
                    name: name,
                    input: input,
                    timestamp: timestamp
                ))

            default:
                continue
            }
        }

        if isNewMessage, let usageObj = message["usage"] {
            let usage = parseClaudeUsage(usageObj)
            if !usage.isEmpty {
                events.append(.tokenUsageRecorded(turnID: activeTurnID, usage: usage))
            }
        }

        return events
    }

    private mutating func parseClaudeToolUse(
        toolID: String,
        name: String,
        input: JSONValue,
        timestamp: Date
    ) -> [AgentNormalizedEvent] {
        var events: [AgentNormalizedEvent] = []
        let summary = Self.summarizeToolInput(toolName: name, input: input)
        let filePath = input["file_path"]?.stringValue ?? input["path"]?.stringValue
        let filePaths = filePath.map { [$0] } ?? []

        var generatedDiff: String?
        if name == "Edit", let path = filePath {
            let oldStr = input["old_string"]?.stringValue ?? ""
            let newStr = input["new_string"]?.stringValue ?? ""
            let unified = Self.buildUnifiedDiff(path: path, oldText: oldStr, newText: newStr)
            generatedDiff = unified
            events.append(.diffRecorded(
                turnID: activeTurnID,
                diff: AgentFileDiff(id: "\(toolID):\(path)", path: path, changeKind: .modified, unifiedDiff: unified),
                timestamp: timestamp
            ))
        } else if name == "Write", let path = filePath {
            let content = input["content"]?.stringValue ?? ""
            let unified = Self.buildUnifiedDiff(path: path, oldText: "", newText: content)
            generatedDiff = unified
            events.append(.diffRecorded(
                turnID: activeTurnID,
                diff: AgentFileDiff(id: "\(toolID):\(path)", path: path, changeKind: .added, unifiedDiff: unified),
                timestamp: timestamp
            ))
        }

        var emittedRichCard = false

        if name == "TodoWrite", let todos = input["todos"]?.arrayValue {
            let items: [AgentPlanItem] = todos.enumerated().map { idx, todo in
                let title = todo["content"]?.stringValue ?? "Task \(idx + 1)"
                let rawStatus = todo["status"]?.stringValue ?? "pending"
                let status: AgentPlanItem.Status = switch rawStatus {
                case "in_progress": .inProgress
                case "completed": .done
                default: .pending
                }
                return AgentPlanItem(id: todo["id"]?.stringValue ?? "todo-\(idx)", title: title, status: status)
            }
            if !items.isEmpty {
                emittedRichCard = true
                events.append(.planUpdated(
                    turnID: activeTurnID,
                    checklist: AgentPlanChecklist(title: "Tasks", items: items),
                    timestamp: timestamp
                ))
            }
        }

        if name == "Agent" || name == "Task" || name == "Workflow" {
            emittedRichCard = true
            let subSummary = AgentSubagentSummary(
                id: toolID,
                name: input["description"]?.stringValue ?? input["subagent_type"]?.stringValue ?? name,
                role: input["subagent_type"]?.stringValue ?? name,
                modelName: input["model"]?.stringValue,
                harnessKind: .claude,
                status: .running,
                currentActivity: input["prompt"]?.stringValue.map { String($0.prefix(120)) },
                stepCount: 0
            )
            events.append(.subagentUpdated(AgentSubagentUpdatePayload(
                turnID: activeTurnID,
                summary: subSummary,
                addTimelineCard: true,
                timestamp: timestamp
            )))
        }

        if name == "Skill", let skillName = input["skill"]?.stringValue {
            emittedRichCard = true
            events.append(.systemNotice(
                turnID: activeTurnID,
                notice: AgentSystemNotice(
                    level: .skillRecommendation,
                    title: "Skill Active",
                    message: "Active skill: /\(skillName)"
                ),
                timestamp: timestamp
            ))
        }

        if name == "AskUserQuestion", let rawQuestions = input["questions"]?.arrayValue {
            let questions = Self.parseAskUserQuestions(rawQuestions)
            if !questions.isEmpty {
                emittedRichCard = true
                pendingAskUserToolIDs.insert(toolID)
                events.append(.pendingPromptChanged(.userQuestion(AgentUserQuestionRequest(
                    id: "claude-ask-\(toolID)",
                    title: "Claude Needs Input",
                    questions: questions,
                    harnessRequestID: toolID
                ))))
            }
        }

        let toolCall = AgentToolCall(
            id: toolID,
            name: name,
            summary: summary,
            inputPreview: input.displayPreview,
            status: .running,
            filePaths: filePaths,
            diff: generatedDiff
        )
        toolCallsByID[toolID] = toolCall
        if emittedRichCard {
            suppressedToolIDs.insert(toolID)
        } else {
            events.insert(.toolCallUpdated(turnID: activeTurnID, toolCall: toolCall, timestamp: timestamp), at: 0)
        }
        return events
    }

    private mutating func parseUserRecord(_ root: JSONValue, timestamp: Date) -> [AgentNormalizedEvent] {
        if root["isMeta"]?.boolValue == true {
            return []
        }
        if root["isCompactSummary"]?.boolValue == true {
            return [.systemNotice(
                turnID: activeTurnID,
                notice: AgentSystemNotice(level: .info, title: "Compact Summary", message: "Resumed from compacted summary."),
                timestamp: timestamp
            )]
        }

        guard let message = root["message"] else { return [] }
        let content = message["content"]

        // Plain string content -> Human user prompt starting a new turn.
        if let promptText = content?.stringValue, !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let turnID = root["uuid"]?.stringValue ?? UUID().uuidString
            activeTurnID = turnID
            activeAssistantMessageID = nil
            return [.turnStarted(AgentTurnStartPayload(turnID: turnID, userText: promptText, timestamp: timestamp))]
        }

        guard let blocks = content?.arrayValue else { return [] }

        var events: [AgentNormalizedEvent] = []
        var humanTexts: [String] = []
        let toolUseResult = root["toolUseResult"] ?? root["tool_use_result"]

        for block in blocks {
            let blockType = block["type"]?.stringValue ?? ""
            if blockType == "text", let text = block["text"]?.stringValue {
                humanTexts.append(text)
            } else if blockType == "tool_result", let toolUseID = block["tool_use_id"]?.stringValue {
                let isError = block["is_error"]?.boolValue ?? false
                let outputText = extractToolResultText(block["content"])
                var call = toolCallsByID[toolUseID] ?? AgentToolCall(id: toolUseID, name: "Tool", summary: "Tool result")
                call.outputPreview = outputText
                call.status = isError ? .failed : .succeeded
                toolCallsByID[toolUseID] = call
                let wasSuppressed = suppressedToolIDs.remove(toolUseID) != nil
                if !wasSuppressed || isError {
                    events.append(.toolCallUpdated(turnID: activeTurnID, toolCall: call, timestamp: timestamp))
                }

                if pendingAskUserToolIDs.remove(toolUseID) != nil {
                    events.append(.pendingPromptChanged(nil))
                }

                // Link subagent completion metadata from top-level `toolUseResult`.
                if let agentID = toolUseResult?["agentId"]?.stringValue {
                    let rawStatus = toolUseResult?["status"]?.stringValue ?? (isError ? "failed" : "done")
                    let subSummary = AgentSubagentSummary(
                        id: toolUseID,
                        name: toolUseResult?["description"]?.stringValue ?? call.summary,
                        modelName: toolUseResult?["resolvedModel"]?.stringValue,
                        harnessKind: .claude,
                        status: isError ? .failed : AgentSubagentStatus(harnessStatus: rawStatus),
                        currentActivity: outputText.map { String($0.prefix(120)) },
                        stepCount: 1,
                        transcriptPath: toolUseResult?["outputFile"]?.stringValue,
                        conversationID: agentID
                    )
                    events.append(.subagentUpdated(AgentSubagentUpdatePayload(
                        turnID: activeTurnID,
                        summary: subSummary,
                        addTimelineCard: true,
                        timestamp: timestamp
                    )))
                }
            }
        }

        if !humanTexts.isEmpty, events.isEmpty {
            let turnID = root["uuid"]?.stringValue ?? UUID().uuidString
            activeTurnID = turnID
            activeAssistantMessageID = nil
            events.append(.turnStarted(AgentTurnStartPayload(
                turnID: turnID,
                userText: humanTexts.joined(separator: "\n"),
                timestamp: timestamp
            )))
        }

        return events
    }

    private mutating func parseResultEvent(_ root: JSONValue, timestamp: Date) -> [AgentNormalizedEvent] {
        let isError = root["is_error"]?.boolValue ?? false
        let errorMsg: String? = isError ? (root["result"]?.stringValue ?? "Claude turn failed") : nil
        let cost = root["total_cost_usd"]?.doubleValue ?? root["cost_usd"]?.doubleValue
        var usage = root["usage"].map(parseClaudeUsage) ?? AgentTokenUsage()
        if let cost {
            usage.costUSD = cost
        }

        var events: [AgentNormalizedEvent] = []
        if let sessionID = root["session_id"]?.stringValue {
            events.append(.sessionMetadata(AgentSessionMetadataUpdate(externalSessionID: sessionID)))
        }
        events.append(.turnCompleted(AgentTurnCompletionPayload(
            turnID: activeTurnID,
            usage: usage.isEmpty ? nil : usage,
            errorMessage: errorMsg,
            timestamp: timestamp
        )))
        return events
    }

    private func parseClaudeUsage(_ obj: JSONValue) -> AgentTokenUsage {
        AgentTokenUsage(
            inputTokens: obj["input_tokens"]?.intValue ?? 0,
            outputTokens: obj["output_tokens"]?.intValue ?? 0,
            cachedInputTokens: (obj["cache_read_input_tokens"]?.intValue ?? 0)
                + (obj["cache_creation_input_tokens"]?.intValue ?? 0),
            reasoningTokens: obj["output_tokens_details"]?["thinking_tokens"]?.intValue ?? 0
        )
    }

    private func extractToolResultText(_ content: JSONValue?) -> String? {
        guard let content else { return nil }
        if let str = content.stringValue {
            return str
        }
        if let blocks = content.arrayValue {
            let parts = blocks.compactMap { $0["text"]?.stringValue }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        return content.displayPreview
    }

    private func mapClaudePermissionMode(_ raw: String) -> AgentApprovalPolicy? {
        switch raw {
        case "default",
             "manual",
             "plan": .onRequest
        case "acceptEdits",
             "auto": .autoApprove
        case "bypassPermissions",
             "dontAsk": .never
        default: nil
        }
    }

    private static func parseAskUserQuestions(_ rawQuestions: [JSONValue]) -> [AgentPromptQuestion] {
        rawQuestions.enumerated().compactMap { idx, item in
            guard let prompt = item["question"]?.stringValue else { return nil }
            let options: [AgentPromptOption] = (item["options"]?.arrayValue ?? []).enumerated().map { optIdx, opt in
                let label = opt["label"]?.stringValue ?? opt.stringValue ?? "Option \(optIdx + 1)"
                return AgentPromptOption(
                    id: label,
                    label: label,
                    description: opt["description"]?.stringValue,
                    kind: .choice
                )
            }
            return AgentPromptQuestion(
                id: item["header"]?.stringValue ?? "q-\(idx)",
                header: item["header"]?.stringValue,
                prompt: prompt,
                options: options,
                allowsMultipleSelection: item["multiSelect"]?.boolValue ?? false,
                allowsFreeform: true,
                isSecret: false
            )
        }
    }

    private static func summarizeToolInput(toolName: String, input: JSONValue) -> String {
        if let desc = input["description"]?.stringValue, !desc.isEmpty {
            return desc
        }
        if let cmd = input["command"]?.stringValue, !cmd.isEmpty {
            return cmd.count > 72 ? String(cmd.prefix(71)) + "…" : cmd
        }
        if let path = input["file_path"]?.stringValue ?? input["path"]?.stringValue {
            return "\(toolName) \((path as NSString).lastPathComponent)"
        }
        if let pattern = input["pattern"]?.stringValue {
            return "\(toolName) `\(pattern)`"
        }
        return toolName
    }

    private static func buildUnifiedDiff(path: String, oldText: String, newText: String) -> String {
        var lines = ["--- a/\(path)", "+++ b/\(path)", "@@ -1 +1 @@"]
        if !oldText.isEmpty {
            for line in oldText.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("-\(line)")
            }
        }
        if !newText.isEmpty {
            for line in newText.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("+\(line)")
            }
        }
        return lines.joined(separator: "\n")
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

/// Discovers Claude Code session JSONL files and BOTH direct and workflow subagent logs.
enum ClaudeSessionDiscovery {
    struct DiscoveredSubagent: Hashable {
        var id: String
        var agentID: String
        var name: String
        var role: String?
        var modelName: String?
        var status: AgentSubagentStatus
        var transcriptPath: String
        var workflowID: String?
    }

    /// Encodes a workspace path to Claude Code's project folder name (`/` -> `-`).
    static func encodeProjectPath(_ workingDirectory: String) -> String {
        let standardized = (workingDirectory as NSString).standardizingPath
        return standardized.map { char -> Character in
            (char == "/" || char == "_" || char == "." || char == " ") ? "-" : char
        }.reduce(into: "") { $0.append($1) }
    }

    /// Finds the most recently updated `<session-uuid>.jsonl` matching `workingDirectory`.
    /// When `createdAfter` is set (live Companion CLI launch time), ignores sessions created earlier
    /// so a fresh CLI pane never hijacks another window's session.
    static func findActiveSessionJSONL(
        workingDirectory: String,
        claudeHome: String = "\(NSHomeDirectory())/.claude",
        createdAfter: Date? = nil,
        fileManager: FileManager = .default
    ) -> (sessionID: String, jsonlPath: String)? {
        let projectsRoot = (claudeHome as NSString).appendingPathComponent("projects")
        let encoded = encodeProjectPath(workingDirectory)
        let exactDir = (projectsRoot as NSString).appendingPathComponent(encoded)

        if let match = mostRecentJSONL(in: exactDir, createdAfter: createdAfter, fileManager: fileManager) {
            return match
        }

        // Fallback: check slash-only encoding (in case workspace contains dots/underscores preserved by Claude).
        let slashOnly = (workingDirectory as NSString).standardizingPath.replacingOccurrences(of: "/", with: "-")
        let slashDir = (projectsRoot as NSString).appendingPathComponent(slashOnly)
        if slashDir != exactDir,
           let match = mostRecentJSONL(in: slashDir, createdAfter: createdAfter, fileManager: fileManager)
        {
            return match
        }

        // Last resort: scan recent project directories and match `cwd` inside the JSONL.
        guard let projectDirs = try? fileManager.contentsOfDirectory(atPath: projectsRoot) else { return nil }
        let normalizedTarget = (workingDirectory as NSString).standardizingPath
        var best: SessionFileCandidate?

        for dirName in projectDirs where !dirName.hasPrefix(".") {
            let fullDir = (projectsRoot as NSString).appendingPathComponent(dirName)
            guard let candidate = mostRecentJSONLWithDate(
                in: fullDir,
                createdAfter: createdAfter,
                fileManager: fileManager
            )
            else { continue }
            if let best, candidate.mtime <= best.mtime {
                continue
            }
            if fileMatchesCWD(candidate.path, expectedCWD: normalizedTarget) {
                best = candidate
            }
        }
        return best.map { ($0.sessionID, $0.path) }
    }

    /// Scans BOTH `<session-id>/subagents/agent-*.jsonl` AND `<session-id>/subagents/workflows/wf_*/agent-*.jsonl`
    /// along with their sibling `agent-*.meta.json` descriptors.
    static func discoverSubagents(
        sessionJSONLPath: String,
        fileManager: FileManager = .default
    ) -> [DiscoveredSubagent] {
        let sessionDir = (sessionJSONLPath as NSString).deletingPathExtension
        let subagentsRoot = (sessionDir as NSString).appendingPathComponent("subagents")
        guard fileManager.fileExists(atPath: subagentsRoot) else { return [] }

        var results: [DiscoveredSubagent] = []
        results.append(contentsOf: scanSubagentFolder(subagentsRoot, workflowID: nil, fileManager: fileManager))

        let workflowsRoot = (subagentsRoot as NSString).appendingPathComponent("workflows")
        if let workflowDirs = try? fileManager.contentsOfDirectory(atPath: workflowsRoot) {
            for wfName in workflowDirs where wfName.hasPrefix("wf_") {
                let wfDir = (workflowsRoot as NSString).appendingPathComponent(wfName)
                results.append(contentsOf: scanSubagentFolder(wfDir, workflowID: wfName, fileManager: fileManager))
            }
        }
        return results.sorted { $0.id < $1.id }
    }

    private static func scanSubagentFolder(
        _ directory: String,
        workflowID: String?,
        fileManager: FileManager
    ) -> [DiscoveredSubagent] {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: directory) else { return [] }
        var discovered: [DiscoveredSubagent] = []

        for entry in entries where entry.hasPrefix("agent-") && entry.hasSuffix(".jsonl") {
            let jsonlPath = (directory as NSString).appendingPathComponent(entry)
            let stem = (entry as NSString).deletingPathExtension
            let agentID = String(stem.dropFirst("agent-".count))
            let metaPath = (directory as NSString).appendingPathComponent("\(stem).meta.json")

            var toolUseID: String?
            var description: String?
            var agentType: String?
            var model: String?
            var explicitFinished: Bool?

            if let data = try? Data(contentsOf: URL(fileURLWithPath: metaPath)),
               let meta = JSONValue.parse(String(decoding: data, as: UTF8.self))
            {
                toolUseID = meta["toolUseId"]?.stringValue
                description = meta["description"]?.stringValue
                agentType = meta["agentType"]?.stringValue
                model = meta["model"]?.stringValue
                explicitFinished = meta["finished"]?.boolValue
            }

            let status: AgentSubagentStatus = if let explicitFinished {
                explicitFinished ? .done : .running
            } else {
                inferSubagentStatus(jsonlPath: jsonlPath, fileManager: fileManager)
            }
            let id = toolUseID ?? agentID
            let name = description ?? agentType ?? "Agent \(agentID.prefix(6))"
            discovered.append(DiscoveredSubagent(
                id: id,
                agentID: agentID,
                name: name,
                role: agentType,
                modelName: model,
                status: status,
                transcriptPath: jsonlPath,
                workflowID: workflowID
            ))
        }
        return discovered
    }

    private static func inferSubagentStatus(jsonlPath: String, fileManager: FileManager) -> AgentSubagentStatus {
        if let tail = readTailString(atPath: jsonlPath, maxBytes: 8192),
           tail.contains("\"type\":\"result\"")
           || tail.contains("\"stop_reason\":\"end_turn\"")
           || tail.contains("\"subtype\":\"turn_duration\"")
        {
            return .done
        }
        if let attrs = try? fileManager.attributesOfItem(atPath: jsonlPath),
           let mtime = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(mtime) > 60
        {
            return .done
        }
        return .running
    }

    private static func readTailString(atPath path: String, maxBytes: UInt64) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let fileSize = handle.seekToEndOfFile()
        let offset = fileSize > maxBytes ? fileSize - maxBytes : 0
        handle.seek(toFileOffset: offset)
        let data = handle.readDataToEndOfFile()
        guard !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private struct SessionFileCandidate {
        let sessionID: String
        let path: String
        let mtime: Date
    }

    private static func mostRecentJSONL(
        in directory: String,
        createdAfter: Date? = nil,
        fileManager: FileManager
    ) -> (sessionID: String, jsonlPath: String)? {
        mostRecentJSONLWithDate(in: directory, createdAfter: createdAfter, fileManager: fileManager)
            .map { ($0.sessionID, $0.path) }
    }

    private static func mostRecentJSONLWithDate(
        in directory: String,
        createdAfter: Date? = nil,
        fileManager: FileManager
    ) -> SessionFileCandidate? {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: directory) else { return nil }
        let cutoff = createdAfter?.addingTimeInterval(-15)
        var latest: SessionFileCandidate?
        for entry in entries where entry.hasSuffix(".jsonl") && !entry.hasPrefix("agent-") {
            let fullPath = (directory as NSString).appendingPathComponent(entry)
            guard let attrs = try? fileManager.attributesOfItem(atPath: fullPath),
                  let mtime = attrs[.modificationDate] as? Date
            else { continue }
            if let cutoff {
                let created = (attrs[.creationDate] as? Date) ?? mtime
                if created < cutoff { continue }
            }
            if latest == nil || mtime > (latest?.mtime ?? .distantPast) {
                latest = SessionFileCandidate(
                    sessionID: (entry as NSString).deletingPathExtension,
                    path: fullPath,
                    mtime: mtime
                )
            }
        }
        return latest
    }

    private static func fileMatchesCWD(_ path: String, expectedCWD: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 16384)) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n").prefix(12) {
            guard let json = JSONValue.parse(String(line)),
                  let cwd = json["cwd"]?.stringValue
            else { continue }
            if (cwd as NSString).standardizingPath == expectedCWD {
                return true
            }
        }
        return false
    }
}

/// Unified Claude Code adapter supporting Native bidirectional `stream-json` AND Companion JSONL + Subagents.
@MainActor
final class ClaudeCodeAdapter: AgentAdapter {
    let harnessKind: AgentHarnessKind = .claude
    let connectionMode: AgentConnectionMode
    var capabilities: AgentAdapterCapabilities {
        connectionMode == .nativeProtocol ? .fullNative : .companionLive
    }

    let events: AsyncStream<AgentNormalizedEvent>

    private let continuation: AsyncStream<AgentNormalizedEvent>.Continuation
    private let processTransport: any ProcessTransport
    private let fileTransport: any FileTailTransport
    private weak var ptyBridge: (any PTYBridgeTransport)?
    private let claudeHome: String

    private var readerTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var companionTailTask: Task<Void, Never>?
    private var subagentWatchTask: Task<Void, Never>?
    private var pendingControlRequests: [String: (requestID: String, input: JSONValue)] = [:]
    private var activeSessionJSONLPath: String?

    init(
        mode: AgentConnectionMode = .nativeProtocol,
        processTransport: any ProcessTransport = LocalProcessTransport(),
        fileTransport: any FileTailTransport = LocalFileTailTransport(),
        ptyBridge: (any PTYBridgeTransport)? = nil,
        claudeHome: String = "\(NSHomeDirectory())/.claude"
    ) {
        connectionMode = mode
        self.processTransport = processTransport
        self.fileTransport = fileTransport
        self.ptyBridge = ptyBridge
        self.claudeHome = claudeHome
        let pair = AsyncStream<AgentNormalizedEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: AgentAdapterStartConfig) async throws {
        if connectionMode == .nativeProtocol {
            try await startNative(configuration: configuration)
        } else {
            try await startCompanion(configuration: configuration)
        }
    }

    func sendPrompt(_ text: String, attachments: [AgentAttachment]) async throws {
        if connectionMode == .nativeProtocol {
            var contentBlocks: [JSONValue] = []
            if !text.isEmpty {
                contentBlocks.append(.object([
                    "type": .string("text"),
                    "text": .string(text),
                ]))
            }
            for attachment in attachments {
                if attachment.kind == .image,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: attachment.path))
                {
                    let mime = attachment.mimeType ?? Self.mimeTypeForImage(path: attachment.path)
                    contentBlocks.append(.object([
                        "type": .string("image"),
                        "source": .object([
                            "type": .string("base64"),
                            "media_type": .string(mime),
                            "data": .string(data.base64EncodedString()),
                        ]),
                    ]))
                } else {
                    contentBlocks.append(.object([
                        "type": .string("text"),
                        "text": .string("Attached file: \(attachment.path)"),
                    ]))
                }
            }
            let payload: JSONValue = .object([
                "type": .string("user"),
                "message": .object([
                    "role": .string("user"),
                    "content": .array(contentBlocks),
                ]),
            ])
            try processTransport.writeLine(payload.encodeCompactString())
            continuation.yield(.turnStarted(AgentTurnStartPayload(userText: text, attachments: attachments)))
        } else {
            guard let bridge = ptyBridge else {
                throw AgentAdapterError.unsupportedOperation("sendPrompt without PTY bridge")
            }
            bridge.sendInput(text.hasSuffix("\n") ? text : "\(text)\r")
            continuation.yield(.runStateChanged(.running))
        }
    }

    func interrupt() async throws {
        if connectionMode == .nativeProtocol {
            let control: JSONValue = .object([
                "type": .string("control_request"),
                "request_id": .string(UUID().uuidString),
                "request": .object(["subtype": .string("interrupt")]),
            ])
            try? processTransport.writeLine(try control.encodeCompactString())
        } else {
            ptyBridge?.sendInterrupt()
        }
    }

    func respond(to response: AgentPromptResponse) async throws {
        guard let pending = pendingControlRequests.removeValue(forKey: response.promptID) else {
            continuation.yield(.pendingPromptChanged(nil))
            return
        }
        let reply = ClaudeEventParser.encodeControlResponse(
            requestID: pending.requestID,
            originalInput: pending.input,
            response: response
        )
        try processTransport.writeLine(reply.encodeCompactString())
        continuation.yield(.pendingPromptChanged(nil))
    }

    func setModel(_ modelID: String) async throws {
        if connectionMode == .nativeProtocol {
            let control: JSONValue = .object([
                "type": .string("control_request"),
                "request_id": .string(UUID().uuidString),
                "request": .object([
                    "subtype": .string("set_model"),
                    "model": .string(modelID),
                ]),
            ])
            try processTransport.writeLine(control.encodeCompactString())
        }
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(modelName: modelID)))
    }

    func setApprovalPolicy(_ policy: AgentApprovalPolicy) async throws {
        if connectionMode == .nativeProtocol {
            let control: JSONValue = .object([
                "type": .string("control_request"),
                "request_id": .string(UUID().uuidString),
                "request": .object([
                    "subtype": .string("set_permission_mode"),
                    "mode": .string(policy.claudePermissionMode),
                ]),
            ])
            try processTransport.writeLine(control.encodeCompactString())
        }
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(approvalPolicy: policy)))
    }

    func stop() async {
        readerTask?.cancel()
        stderrTask?.cancel()
        companionTailTask?.cancel()
        subagentWatchTask?.cancel()
        readerTask = nil
        stderrTask = nil
        companionTailTask = nil
        subagentWatchTask = nil
        pendingControlRequests.removeAll()
        processTransport.terminate()
        continuation.finish()
    }

    // MARK: - Native startup

    private func startNative(configuration: AgentAdapterStartConfig) async throws {
        let binaryName = configuration.customBinaryPath ?? "claude"
        guard let executablePath = CLIPathResolver.resolve(binaryName) else {
            throw AgentAdapterError.binaryNotFound(binaryName)
        }

        var args: [String]
        if !configuration.customArguments.isEmpty {
            args = configuration.customArguments
        } else {
            args = [
                "--print",
                "--output-format", "stream-json",
                "--input-format", "stream-json",
                "--verbose",
                "--include-partial-messages",
                "--forward-subagent-text",
                "--permission-prompts", "host",
                "--permission-mode", configuration.approvalPolicy.claudePermissionMode,
            ]
            if let resumeID = configuration.externalSessionID, !resumeID.isEmpty {
                args.append(contentsOf: ["--resume", resumeID])
            }
            if let model = configuration.modelName, !model.isEmpty {
                args.append(contentsOf: ["--model", model])
            }
            if let effort = configuration.reasoningEffort {
                args.append(contentsOf: ["--effort", effort.rawValue])
            }
        }

        let env = CLIPathResolver.childEnvironment(overrides: configuration.environmentOverrides)
        try processTransport.start(
            executablePath: executablePath,
            arguments: args,
            workingDirectory: configuration.workingDirectory,
            environment: env
        )

        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: configuration.externalSessionID,
            modelName: configuration.modelName,
            availableModels: Self.defaultClaudeModels,
            reasoningEffort: configuration.reasoningEffort,
            approvalPolicy: configuration.approvalPolicy,
            connectionMode: .nativeProtocol
        )))
        continuation.yield(.runStateChanged(.idle))

        readerTask?.cancel()
        readerTask = Task { [weak self, processTransport] in
            var parser = ClaudeEventParser()
            for await line in processTransport.stdoutLines {
                guard !Task.isCancelled, let self else { break }
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                if let root = JSONValue.parse(trimmed),
                   let control = ClaudeEventParser.parseControlRequest(root)
                {
                    pendingControlRequests[control.prompt.id] = (control.requestID, control.rawInput)
                    continuation.yield(.pendingPromptChanged(control.prompt))
                    continue
                }

                for event in parser.parseLine(trimmed) {
                    continuation.yield(event)
                }
            }
            self?.continuation.yield(.runStateChanged(.idle))
        }

        stderrTask?.cancel()
        stderrTask = Task.detached(priority: .utility) { [processTransport] in
            for await line in processTransport.stderrLines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    logger.debug("claude stderr: \(trimmed, privacy: .public)")
                }
            }
        }
    }

    // MARK: - Companion JSONL startup

    private func startCompanion(configuration: AgentAdapterStartConfig) async throws {
        let jsonlPath: String
        let sessionID: String
        if let explicitPath = configuration.transcriptPath, fileTransport.fileExists(at: explicitPath) {
            jsonlPath = explicitPath
            sessionID = configuration.externalSessionID ?? ((explicitPath as NSString).lastPathComponent as NSString).deletingPathExtension
        } else if let discovered = ClaudeSessionDiscovery.findActiveSessionJSONL(
            workingDirectory: configuration.workingDirectory,
            claudeHome: claudeHome,
            createdAfter: configuration.processStartDate
        ) {
            jsonlPath = discovered.jsonlPath
            sessionID = discovered.sessionID
        } else {
            throw AgentAdapterError.sessionNotStarted
        }

        activeSessionJSONLPath = jsonlPath
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: sessionID,
            transcriptPath: jsonlPath,
            connectionMode: .companionJSONL
        )))

        startCompanionTail(jsonlPath: jsonlPath)
        startSubagentWatcher(jsonlPath: jsonlPath)
    }

    private func startCompanionTail(jsonlPath: String) {
        companionTailTask?.cancel()
        companionTailTask = Task { [weak self, fileTransport] in
            var parser = ClaudeEventParser()
            for await batch in fileTransport.tailLineBatches(at: jsonlPath, pollInterval: .milliseconds(150)) {
                guard !Task.isCancelled, let self else { break }
                var batchEvents: [AgentNormalizedEvent] = []
                batchEvents.reserveCapacity(batch.count)
                for line in batch {
                    batchEvents.append(contentsOf: parser.parseLine(line))
                }
                if !batchEvents.isEmpty {
                    continuation.yield(.batch(batchEvents))
                }
                if let nextSessionID = parser.continuedInSessionID {
                    let parentDir = (jsonlPath as NSString).deletingLastPathComponent
                    let nextPath = (parentDir as NSString).appendingPathComponent("\(nextSessionID).jsonl")
                    if nextPath != activeSessionJSONLPath, fileTransport.fileExists(at: nextPath) {
                        activeSessionJSONLPath = nextPath
                        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
                            externalSessionID: nextSessionID,
                            transcriptPath: nextPath
                        )))
                        startSubagentWatcher(jsonlPath: nextPath)
                        startCompanionTail(jsonlPath: nextPath)
                        return
                    }
                }
            }
        }
    }

    private func startSubagentWatcher(jsonlPath: String) {
        subagentWatchTask?.cancel()
        subagentWatchTask = Task { [weak self] in
            var lastEmitted: [String: AgentSubagentSummary] = [:]
            while !Task.isCancelled {
                if let self {
                    let found = ClaudeSessionDiscovery.discoverSubagents(sessionJSONLPath: jsonlPath)
                    for item in found {
                        let summary = AgentSubagentSummary(
                            id: item.id,
                            name: item.name,
                            role: item.role,
                            modelName: item.modelName,
                            harnessKind: .claude,
                            status: item.status,
                            currentActivity: item.workflowID.map { "Workflow \($0)" },
                            stepCount: 0,
                            transcriptPath: item.transcriptPath,
                            conversationID: item.agentID
                        )
                        if lastEmitted[summary.id] != summary {
                            lastEmitted[summary.id] = summary
                            continuation.yield(.subagentUpdated(AgentSubagentUpdatePayload(
                                summary: summary,
                                addTimelineCard: false
                            )))
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private static let defaultClaudeModels: [AgentModelOption] = [
        AgentModelOption(
            id: "claude-opus-4-6",
            displayName: "Claude Opus 4.6",
            provider: "Anthropic",
            supportedEfforts: [.low, .medium, .high, .xhigh, .max],
            isDefault: true
        ),
        AgentModelOption(
            id: "claude-sonnet-4-6",
            displayName: "Claude Sonnet 4.6",
            provider: "Anthropic",
            supportedEfforts: [.low, .medium, .high, .max],
            isDefault: false
        ),
        AgentModelOption(
            id: "claude-haiku-4-5",
            displayName: "Claude Haiku 4.5",
            provider: "Anthropic",
            supportsReasoningEffort: false,
            supportedEfforts: [],
            isDefault: false
        ),
    ]

    private static func mimeTypeForImage(path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "jpg",
             "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        default: "image/png"
        }
    }
}
