import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "CodexAdapter")

/// Pure codec for Codex v2 JSON-RPC (`codex app-server --stdio`) requests, notifications,
/// and server-initiated approval/user-input requests.
enum CodexProtocolCodec {
    /// Builds `initialize` params per Codex v2 schema.
    static func initializeParams() -> JSONValue {
        .object([
            "clientInfo": .object([
                "name": .string("hermit"),
                "title": .string("Hermit"),
                "version": .string("1.0.0"),
            ]),
            "capabilities": .object([
                "experimentalApi": .bool(true),
                "requiredHumanApproval": .bool(false),
            ]),
        ])
    }

    /// Builds `thread/start` params.
    static func threadStartParams(config: AgentAdapterStartConfig) -> JSONValue {
        var dict: [String: JSONValue] = [
            "cwd": .string(config.workingDirectory),
            "approvalPolicy": .string(config.approvalPolicy.codexWireValue),
        ]
        if let model = config.modelName, !model.isEmpty {
            dict["model"] = .string(model)
        }
        return .object(dict)
    }

    /// Builds `thread/resume` params.
    static func threadResumeParams(threadID: String, config: AgentAdapterStartConfig) -> JSONValue {
        var dict: [String: JSONValue] = [
            "threadId": .string(threadID),
            "cwd": .string(config.workingDirectory),
            "approvalPolicy": .string(config.approvalPolicy.codexWireValue),
        ]
        if let model = config.modelName, !model.isEmpty {
            dict["model"] = .string(model)
        }
        return .object(dict)
    }

    /// Per-turn override options for `turn/start`.
    struct TurnStartOptions {
        var model: String?
        var effort: AgentReasoningEffort?
        var approvalPolicy: AgentApprovalPolicy?

        init(
            model: String? = nil,
            effort: AgentReasoningEffort? = nil,
            approvalPolicy: AgentApprovalPolicy? = nil
        ) {
            self.model = model
            self.effort = effort
            self.approvalPolicy = approvalPolicy
        }
    }

    /// Builds `turn/start` params with text and local image/audio attachments.
    static func turnStartParams(
        threadID: String,
        text: String,
        attachments: [AgentAttachment],
        options: TurnStartOptions = TurnStartOptions()
    ) -> JSONValue {
        var inputs: [JSONValue] = []
        if !text.isEmpty {
            inputs.append(.object([
                "type": .string("text"),
                "text": .string(text),
            ]))
        }
        for attachment in attachments {
            switch attachment.kind {
            case .image:
                inputs.append(.object([
                    "type": .string("localImage"),
                    "path": .string(attachment.path),
                ]))
            case .media:
                let ext = (attachment.path as NSString).pathExtension.lowercased()
                if ["mp3", "wav", "m4a", "aac", "ogg", "flac"].contains(ext) {
                    inputs.append(.object([
                        "type": .string("localAudio"),
                        "path": .string(attachment.path),
                    ]))
                } else {
                    inputs.append(.object([
                        "type": .string("mention"),
                        "name": .string(attachment.displayName),
                        "path": .string(attachment.path),
                    ]))
                }
            case .file:
                inputs.append(.object([
                    "type": .string("mention"),
                    "name": .string(attachment.displayName),
                    "path": .string(attachment.path),
                ]))
            }
        }
        var dict: [String: JSONValue] = [
            "threadId": .string(threadID),
            "input": .array(inputs),
        ]
        if let model = options.model, !model.isEmpty {
            dict["model"] = .string(model)
        }
        if let effort = options.effort {
            dict["effort"] = .string(effort.rawValue)
        }
        if let approvalPolicy = options.approvalPolicy {
            dict["approvalPolicy"] = .string(approvalPolicy.codexWireValue)
        }
        return .object(dict)
    }

    /// Parses `model/list` response into canonical `AgentModelOption` entries.
    static func parseModelList(_ result: JSONValue) -> [AgentModelOption] {
        let items = result["data"]?.arrayValue ?? []
        return items.compactMap { entry in
            if entry["hidden"]?.boolValue == true {
                return nil
            }
            guard let id = entry["model"]?.stringValue ?? entry["id"]?.stringValue else { return nil }
            let display = entry["displayName"]?.stringValue ?? id
            let isDefault = entry["isDefault"]?.boolValue ?? false
            let efforts = (entry["supportedReasoningEfforts"]?.arrayValue ?? []).compactMap { opt -> AgentReasoningEffort? in
                guard let raw = opt["reasoningEffort"]?.stringValue else { return nil }
                return AgentReasoningEffort(harnessValue: raw)
            }
            return AgentModelOption(
                id: id,
                displayName: display,
                provider: "OpenAI",
                supportsReasoningEffort: !efforts.isEmpty,
                supportedEfforts: efforts.isEmpty ? [.low, .medium, .high] : efforts,
                isDefault: isDefault
            )
        }
    }

    /// Parses a Codex v2 server notification into normalized events.
    static func parseNotification(
        method: String,
        params: JSONValue?,
        fallbackTurnID: String?,
        timestamp: Date = Date()
    ) -> [AgentNormalizedEvent] {
        guard let params else { return [] }
        let turnID = params["turnId"]?.stringValue ?? params["turn"]?["id"]?.stringValue ?? fallbackTurnID

        switch method {
        case "thread/started":
            let thread = params["thread"]
            return [.sessionMetadata(AgentSessionMetadataUpdate(
                externalSessionID: thread?["id"]?.stringValue,
                transcriptPath: thread?["path"]?.stringValue,
                title: thread?["name"]?.stringValue ?? thread?["preview"]?.stringValue
            ))]

        case "thread/name/updated":
            return [.sessionMetadata(AgentSessionMetadataUpdate(title: params["threadName"]?.stringValue))]

        case "thread/settings/updated":
            let settings = params["threadSettings"]
            let effort = settings?["effort"]?.stringValue.flatMap(AgentReasoningEffort.init(harnessValue:))
            return [.sessionMetadata(AgentSessionMetadataUpdate(
                modelName: settings?["model"]?.stringValue,
                reasoningEffort: effort
            ))]

        case "thread/status/changed":
            let statusType = params["status"]?["type"]?.stringValue ?? ""
            switch statusType {
            case "active":
                return [.runStateChanged(.running)]
            case "idle":
                return [.runStateChanged(.idle)]
            case "systemError":
                return [.runStateChanged(.error("Codex thread entered systemError state"))]
            default:
                return []
            }

        case "thread/tokenUsage/updated":
            let totalBreakdown = params["tokenUsage"]?["total"]
            let lastBreakdown = params["tokenUsage"]?["last"]
            let totalUsage = totalBreakdown.map { breakdown in
                AgentTokenUsage(
                    inputTokens: breakdown["inputTokens"]?.intValue ?? 0,
                    outputTokens: breakdown["outputTokens"]?.intValue ?? 0,
                    cachedInputTokens: breakdown["cachedInputTokens"]?.intValue ?? 0,
                    reasoningTokens: breakdown["reasoningOutputTokens"]?.intValue ?? 0
                )
            }
            let lastUsage = lastBreakdown.map { breakdown in
                AgentTokenUsage(
                    inputTokens: breakdown["inputTokens"]?.intValue ?? 0,
                    outputTokens: breakdown["outputTokens"]?.intValue ?? 0,
                    cachedInputTokens: breakdown["cachedInputTokens"]?.intValue ?? 0,
                    reasoningTokens: breakdown["reasoningOutputTokens"]?.intValue ?? 0
                )
            }
            if let totalUsage, !totalUsage.isEmpty {
                let validLast = (lastUsage?.isEmpty == false) ? lastUsage : nil
                return [.totalTokenUsageUpdated(turnID: turnID, turnUsage: validLast, sessionTotal: totalUsage)]
            }
            if let lastUsage, !lastUsage.isEmpty {
                return [.tokenUsageRecorded(turnID: turnID, usage: lastUsage)]
            }
            return []

        case "turn/started":
            let id = params["turn"]?["id"]?.stringValue ?? turnID ?? UUID().uuidString
            return [.turnStarted(AgentTurnStartPayload(turnID: id, userText: "", timestamp: timestamp))]

        case "turn/completed":
            let status = params["turn"]?["status"]?.stringValue ?? "completed"
            let errorText = params["turn"]?["error"]?["message"]?.stringValue
            let finalError: String? = (status == "failed") ? (errorText ?? "Turn failed") : nil
            return [.turnCompleted(AgentTurnCompletionPayload(
                turnID: turnID,
                errorMessage: finalError,
                timestamp: timestamp
            ))]

        case "turn/diff/updated":
            guard let diffText = params["diff"]?.stringValue, !diffText.isEmpty else { return [] }
            return parseUnifiedDiffBundle(diffText, turnID: turnID, prefix: "turn-diff", timestamp: timestamp)

        case "turn/plan/updated":
            let steps = params["plan"]?.arrayValue ?? []
            let items: [AgentPlanItem] = steps.enumerated().map { idx, item in
                let step = item["step"]?.stringValue ?? "Step \(idx + 1)"
                let rawStatus = item["status"]?.stringValue ?? "pending"
                let status: AgentPlanItem.Status = switch rawStatus {
                case "inProgress": .inProgress
                case "completed": .done
                default: .pending
                }
                return AgentPlanItem(id: "codex-plan-\(idx)", title: step, status: status)
            }
            let title = params["explanation"]?.stringValue ?? "Plan"
            return [.planUpdated(turnID: turnID, checklist: AgentPlanChecklist(title: title, items: items), timestamp: timestamp)]

        case "item/agentMessage/delta":
            guard let delta = params["delta"]?.stringValue, !delta.isEmpty else { return [] }
            let itemID = params["itemId"]?.stringValue
            return [.markdownDelta(AgentTextDeltaPayload(turnID: turnID, blockID: itemID, delta: delta, timestamp: timestamp))]

        case "item/reasoning/summaryTextDelta",
             "item/reasoning/textDelta":
            guard let delta = params["delta"]?.stringValue, !delta.isEmpty else { return [] }
            let itemID = params["itemId"]?.stringValue
            return [.thinkingDelta(AgentThinkingDeltaPayload(turnID: turnID, blockID: itemID, delta: delta, timestamp: timestamp))]

        case "item/reasoning/summaryPartAdded":
            let itemID = params["itemId"]?.stringValue
            return [.thinkingDelta(AgentThinkingDeltaPayload(turnID: turnID, blockID: itemID, delta: "\n", timestamp: timestamp))]

        case "item/plan/delta":
            guard let delta = params["delta"]?.stringValue, !delta.isEmpty else { return [] }
            let itemID = params["itemId"]?.stringValue
            return [.markdownDelta(AgentTextDeltaPayload(turnID: turnID, blockID: itemID, delta: delta, timestamp: timestamp))]

        case "item/commandExecution/outputDelta":
            guard let itemID = params["itemId"]?.stringValue,
                  let delta = params["delta"]?.stringValue,
                  !delta.isEmpty
            else { return [] }
            let call = AgentToolCall(
                id: itemID,
                name: "commandExecution",
                category: .command,
                summary: "Running command…",
                outputPreview: delta,
                status: .running
            )
            return [.toolCallUpdated(turnID: turnID, toolCall: call, timestamp: timestamp)]

        case "item/fileChange/patchUpdated":
            let changes = params["changes"]?.arrayValue ?? []
            return parseFileUpdateChanges(
                changes,
                itemID: params["itemId"]?.stringValue ?? UUID().uuidString,
                turnID: turnID,
                timestamp: timestamp
            )

        case "item/started":
            return parseThreadItem(params["item"], turnID: turnID, isCompleted: false, timestamp: timestamp)

        case "item/completed":
            return parseThreadItem(params["item"], turnID: turnID, isCompleted: true, timestamp: timestamp)

        case "serverRequest/resolved":
            return [.pendingPromptChanged(nil)]

        case "error":
            let message = params["error"]?["message"]?.stringValue ?? "Codex error"
            let willRetry = params["willRetry"]?.boolValue ?? false
            if willRetry {
                return [.systemNotice(
                    turnID: turnID,
                    notice: AgentSystemNotice(level: .warning, title: "Retrying", message: message),
                    timestamp: timestamp
                )]
            }
            return [.runStateChanged(.error(message))]

        case "warning",
             "configWarning",
             "deprecationNotice":
            let message = params["message"]?.stringValue ?? params["summary"]?.stringValue ?? method
            logger.info("codex notice (\(method, privacy: .public)): \(message, privacy: .public)")
            return []

        default:
            return []
        }
    }

    /// Parses a Codex v2 `ThreadItem` (camelCase `type`).
    static func parseThreadItem(
        _ item: JSONValue?,
        turnID: String?,
        isCompleted: Bool,
        timestamp: Date = Date()
    ) -> [AgentNormalizedEvent] {
        guard let item, let type = item["type"]?.stringValue else { return [] }
        let id = item["id"]?.stringValue ?? UUID().uuidString

        switch type {
        case "userMessage":
            let content = item["content"]?.arrayValue ?? []
            let text = content.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            guard !text.isEmpty else { return [] }
            return [.turnStarted(AgentTurnStartPayload(turnID: turnID ?? id, userText: text, timestamp: timestamp))]

        case "agentMessage":
            let text = item["text"]?.stringValue ?? ""
            guard !text.isEmpty else { return [] }
            return [.markdownCompleted(AgentTextBlockPayload(turnID: turnID, blockID: id, text: text, timestamp: timestamp))]

        case "plan":
            let text = item["text"]?.stringValue ?? ""
            guard !text.isEmpty else { return [] }
            return [.markdownCompleted(AgentTextBlockPayload(turnID: turnID, blockID: id, text: text, timestamp: timestamp))]

        case "reasoning":
            let summaryParts = item["summary"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let contentParts = item["content"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let text = (contentParts.isEmpty ? summaryParts : contentParts).joined(separator: "\n\n")
            let summary = summaryParts.first
            if isCompleted {
                return [.thinkingCompleted(AgentThinkingCompletedPayload(
                    turnID: turnID,
                    blockID: id,
                    text: text.isEmpty ? nil : text,
                    summary: summary,
                    timestamp: timestamp
                ))]
            }
            guard !text.isEmpty else { return [] }
            return [.thinkingDelta(AgentThinkingDeltaPayload(
                turnID: turnID,
                blockID: id,
                delta: text,
                summary: summary,
                timestamp: timestamp
            ))]

        case "commandExecution":
            let command = item["command"]?.stringValue ?? "command"
            let actions = item["commandActions"]?.arrayValue ?? []
            let category = inferCommandCategory(actions: actions, command: command)
            let summary = summarizeCommand(actions: actions, command: command)
            let rawStatus = item["status"]?.stringValue?.lowercased() ?? (isCompleted ? "completed" : "inprogress")
            let status: AgentWorkStatus = switch rawStatus {
            case "completed": .succeeded
            case "failed",
                 "declined": .failed
            default: isCompleted ? .succeeded : .running
            }
            let duration = item["durationMs"]?.doubleValue.map { $0 / 1000.0 }
            let paths = actions.compactMap { $0["path"]?.stringValue }
            let toolCall = AgentToolCall(
                id: id,
                name: "commandExecution",
                category: category,
                summary: summary,
                inputPreview: command,
                outputPreview: item["aggregatedOutput"]?.stringValue,
                status: status,
                durationSeconds: duration,
                exitCode: item["exitCode"]?.intValue,
                filePaths: paths
            )
            return [.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp)]

        case "fileChange":
            let changes = item["changes"]?.arrayValue ?? []
            let statusStr = item["status"]?.stringValue?.lowercased() ?? ""
            let status: AgentWorkStatus = (statusStr == "failed" || statusStr == "declined")
                ? .failed
                : (isCompleted ? .succeeded : .running)
            let paths = changes.compactMap { $0["path"]?.stringValue }
            var events = parseFileUpdateChanges(changes, itemID: id, turnID: turnID, timestamp: timestamp)
            let toolCall = AgentToolCall(
                id: id,
                name: "fileChange",
                category: .edit,
                summary: paths
                    .isEmpty ? "Edit files" : "Edited \(paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))",
                status: status,
                filePaths: paths
            )
            events.insert(.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp), at: 0)
            return events

        case "mcpToolCall":
            let server = item["server"]?.stringValue ?? "mcp"
            let tool = item["tool"]?.stringValue ?? "tool"
            let statusStr = item["status"]?.stringValue?.lowercased() ?? ""
            let status: AgentWorkStatus = (statusStr == "failed" || item["error"] != nil && item["error"] != .null)
                ? .failed
                : (isCompleted ? .succeeded : .running)
            let toolCall = AgentToolCall(
                id: id,
                name: "\(server).\(tool)",
                category: .mcp,
                summary: "\(server): \(tool)",
                inputPreview: item["arguments"]?.displayPreview,
                outputPreview: item["result"]?.displayPreview ?? item["error"]?.displayPreview,
                status: status,
                durationSeconds: item["durationMs"]?.doubleValue.map { $0 / 1000.0 }
            )
            return [.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp)]

        case "dynamicToolCall":
            let tool = item["tool"]?.stringValue ?? "tool"
            let ok = item["success"]?.boolValue ?? true
            let toolCall = AgentToolCall(
                id: id,
                name: tool,
                category: AgentToolCategory.infer(fromToolName: tool),
                summary: tool,
                inputPreview: item["arguments"]?.displayPreview,
                status: isCompleted ? (ok ? .succeeded : .failed) : .running,
                durationSeconds: item["durationMs"]?.doubleValue.map { $0 / 1000.0 }
            )
            return [.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp)]

        case "collabAgentToolCall":
            var events: [AgentNormalizedEvent] = []
            let states = item["agentsStates"]?.objectValue ?? [:]
            let receivers = item["receiverThreadIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let toolName = item["tool"]?.stringValue ?? "spawnAgent"
            let prompt = item["prompt"]?.stringValue
            let model = item["model"]?.stringValue
            for threadID in receivers {
                let agentState = states[threadID]
                let rawStatus = agentState?["status"]?.stringValue ?? "running"
                let mappedStatus = mapCollabStatus(rawStatus)
                let summary = AgentSubagentSummary(
                    id: threadID,
                    parentID: item["senderThreadId"]?.stringValue,
                    name: "Codex Agent \(threadID.prefix(6))",
                    role: toolName,
                    modelName: model,
                    harnessKind: .codex,
                    status: mappedStatus,
                    currentActivity: agentState?["message"]?.stringValue ?? prompt,
                    stepCount: 0,
                    conversationID: threadID
                )
                events.append(.subagentUpdated(AgentSubagentUpdatePayload(
                    turnID: turnID,
                    summary: summary,
                    addTimelineCard: true,
                    timestamp: timestamp
                )))
            }
            return events

        case "subAgentActivity":
            let agentThreadID = item["agentThreadId"]?.stringValue ?? id
            let agentPath = item["agentPath"]?.stringValue ?? "Subagent"
            let kindStr = item["kind"]?.stringValue ?? item["kind"]?["type"]?.stringValue ?? "running"
            let summary = AgentSubagentSummary(
                id: agentThreadID,
                name: (agentPath as NSString).lastPathComponent,
                role: kindStr,
                modelName: item["model"]?.stringValue,
                harnessKind: .codex,
                status: AgentSubagentStatus(harnessStatus: kindStr),
                currentActivity: kindStr,
                stepCount: 1,
                conversationID: agentThreadID
            )
            return [.subagentUpdated(AgentSubagentUpdatePayload(
                turnID: turnID,
                summary: summary,
                addTimelineCard: true,
                timestamp: timestamp
            ))]

        case "webSearch":
            let query = item["query"]?.stringValue ?? "Web search"
            let toolCall = AgentToolCall(
                id: id,
                name: "webSearch",
                category: .web,
                summary: "Searched: \(query)",
                inputPreview: query,
                status: isCompleted ? .succeeded : .running
            )
            return [.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp)]

        case "imageView":
            guard let path = item["path"]?.stringValue else { return [] }
            let artifact = AgentMediaArtifact(
                id: id,
                title: (path as NSString).lastPathComponent,
                kind: .image,
                path: path
            )
            return [.mediaArtifactAdded(turnID: turnID, artifact: artifact, timestamp: timestamp)]

        case "imageGeneration":
            if let path = item["savedPath"]?.stringValue {
                let artifact = AgentMediaArtifact(
                    id: id,
                    title: item["revisedPrompt"]?.stringValue ?? (path as NSString).lastPathComponent,
                    kind: .image,
                    path: path
                )
                return [.mediaArtifactAdded(turnID: turnID, artifact: artifact, timestamp: timestamp)]
            }
            return []

        case "contextCompaction":
            return [.systemNotice(
                turnID: turnID,
                notice: AgentSystemNotice(level: .info, title: "Context Compacted", message: "Conversation history was compacted."),
                timestamp: timestamp
            )]

        default:
            return []
        }
    }

    /// Parses a Codex v2 server-initiated approval or user-input request into an `AgentPendingPrompt`.
    static func parseServerRequest(
        id: JSONRPCRequestID,
        method: String,
        params: JSONValue?
    ) -> AgentPendingPrompt? {
        switch method {
        case "item/commandExecution/requestApproval",
             "execCommandApproval":
            let command: String = if let cmdStr = params?["command"]?.stringValue {
                cmdStr
            } else if let cmdArray = params?["command"]?.arrayValue {
                cmdArray.compactMap(\.stringValue).joined(separator: " ")
            } else {
                "Run shell command"
            }
            let reason = params?["reason"]?.stringValue
            let options = [
                AgentPromptOption(id: "accept", label: "Allow Once", kind: .approveOnce),
                AgentPromptOption(id: "acceptForSession", label: "Allow for Session", kind: .approveSession),
                AgentPromptOption(id: "decline", label: "Deny", kind: .deny),
                AgentPromptOption(id: "cancel", label: "Deny & Stop", kind: .deny),
            ]
            return .permissionApproval(AgentPermissionRequest(
                id: "codex-cmd-\(id.stringKey)",
                title: "Approve Command Execution",
                detail: reason,
                commandOrPatch: command,
                riskLevel: .high,
                options: options,
                harnessRequestID: id.stringKey
            ))

        case "item/fileChange/requestApproval",
             "applyPatchApproval":
            let reason = params?["reason"]?.stringValue ?? params?["grantRoot"]?.stringValue
            var patchSummary = "Apply workspace file changes"
            if let fileChanges = params?["fileChanges"]?.objectValue, !fileChanges.isEmpty {
                patchSummary = fileChanges.keys.sorted().joined(separator: "\n")
            }
            let options = [
                AgentPromptOption(id: "accept", label: "Allow Once", kind: .approveOnce),
                AgentPromptOption(id: "acceptForSession", label: "Allow for Session", kind: .approveSession),
                AgentPromptOption(id: "decline", label: "Deny", kind: .deny),
                AgentPromptOption(id: "cancel", label: "Deny & Stop", kind: .deny),
            ]
            return .permissionApproval(AgentPermissionRequest(
                id: "codex-file-\(id.stringKey)",
                title: "Approve File Changes",
                detail: reason,
                commandOrPatch: patchSummary,
                riskLevel: .medium,
                options: options,
                harnessRequestID: id.stringKey
            ))

        case "item/permissions/requestApproval":
            let reason = params?["reason"]?.stringValue ?? "Additional permissions requested"
            let options = [
                AgentPromptOption(id: "accept", label: "Allow", kind: .approveOnce),
                AgentPromptOption(id: "decline", label: "Deny", kind: .deny),
            ]
            return .permissionApproval(AgentPermissionRequest(
                id: "codex-perm-\(id.stringKey)",
                title: "Approve Permissions",
                detail: reason,
                commandOrPatch: params?["permissions"]?.displayPreview ?? reason,
                riskLevel: .high,
                options: options,
                harnessRequestID: id.stringKey
            ))

        case "item/tool/requestUserInput":
            let rawQuestions = params?["questions"]?.arrayValue ?? []
            let questions: [AgentPromptQuestion] = rawQuestions.compactMap { q in
                guard let qID = q["id"]?.stringValue,
                      let prompt = q["question"]?.stringValue
                else { return nil }
                let options: [AgentPromptOption] = (q["options"]?.arrayValue ?? []).enumerated().map { idx, opt in
                    let label = opt["label"]?.stringValue ?? "Option \(idx + 1)"
                    return AgentPromptOption(
                        id: label,
                        label: label,
                        description: opt["description"]?.stringValue,
                        kind: .choice
                    )
                }
                return AgentPromptQuestion(
                    id: qID,
                    header: q["header"]?.stringValue,
                    prompt: prompt,
                    options: options,
                    allowsMultipleSelection: false,
                    allowsFreeform: q["isOther"]?.boolValue ?? true,
                    isSecret: q["isSecret"]?.boolValue ?? false
                )
            }
            guard !questions.isEmpty else { return nil }
            return .userQuestion(AgentUserQuestionRequest(
                id: "codex-input-\(id.stringKey)",
                title: "Codex Needs Input",
                questions: questions,
                harnessRequestID: id.stringKey
            ))

        default:
            return nil
        }
    }

    /// Encodes the JSON-RPC response payload for a Codex server-initiated request.
    static func encodeServerResponse(method: String, response: AgentPromptResponse) -> JSONValue {
        switch method {
        case "item/commandExecution/requestApproval",
             "item/fileChange/requestApproval",
             "execCommandApproval",
             "applyPatchApproval":
            let decision = switch response {
            case let .permissionDecision(_, optionID):
                switch optionID {
                case "accept",
                     "allow_once": "accept"
                case "acceptForSession",
                     "allow_session": "acceptForSession"
                case "cancel": "cancel"
                default: "decline"
                }
            case .dismissed,
                 .questionAnswers:
                "decline"
            }
            return .object(["decision": .string(decision)])

        case "item/tool/requestUserInput":
            var answerDict: [String: JSONValue] = [:]
            if case let .questionAnswers(_, answers) = response {
                for (qID, values) in answers {
                    answerDict[qID] = .object(["answers": .array(values.map(JSONValue.string))])
                }
            }
            return .object(["answers": .object(answerDict)])

        case "item/permissions/requestApproval":
            if case let .permissionDecision(_, optionID) = response, optionID == "accept" || optionID == "allow_once" {
                return .object(["permissions": .object([:])])
            }
            return .object(["permissions": .object([:])])

        default:
            return .object([:])
        }
    }

    // MARK: - Private helpers

    private static func inferCommandCategory(actions: [JSONValue], command: String) -> AgentToolCategory {
        guard let firstType = actions.first?["type"]?.stringValue else {
            return AgentToolCategory.infer(fromToolName: command)
        }
        switch firstType {
        case "read",
             "listFiles",
             "list_files":
            return .read
        case "search":
            return .search
        default:
            return .command
        }
    }

    private static func summarizeCommand(actions: [JSONValue], command: String) -> String {
        if let first = actions.first, let type = first["type"]?.stringValue {
            switch type {
            case "read":
                if let path = first["path"]?.stringValue {
                    return "Read \((path as NSString).lastPathComponent)"
                }
            case "listFiles",
                 "list_files":
                return "Listed \(first["path"]?.stringValue ?? "files")"
            case "search":
                return "Searched \(first["query"]?.stringValue ?? "workspace")"
            default:
                break
            }
        }
        let compact = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return compact.count > 72 ? String(compact.prefix(71)) + "…" : compact
    }

    private static func mapCollabStatus(_ raw: String) -> AgentSubagentStatus {
        switch raw {
        case "pendingInit",
             "running": .running
        case "completed",
             "shutdown": .done
        case "errored",
             "interrupted",
             "notFound": .failed
        default: .running
        }
    }

    private static func parseFileUpdateChanges(
        _ changes: [JSONValue],
        itemID: String,
        turnID: String?,
        timestamp: Date
    ) -> [AgentNormalizedEvent] {
        changes.compactMap { change -> AgentNormalizedEvent? in
            guard let path = change["path"]?.stringValue else { return nil }
            let diff = change["diff"]?.stringValue ?? ""
            let rawKind = change["kind"]?["type"]?.stringValue ?? "update"
            let changeKind: AgentFileChangeKind = switch rawKind {
            case "add": .added
            case "delete": .deleted
            default: (change["kind"]?["move_path"]?.stringValue != nil) ? .renamed : .modified
            }
            return .diffRecorded(
                turnID: turnID,
                diff: AgentFileDiff(id: "\(itemID):\(path)", path: path, changeKind: changeKind, unifiedDiff: diff),
                timestamp: timestamp
            )
        }
    }

    private static func parseUnifiedDiffBundle(
        _ diffText: String,
        turnID: String?,
        prefix: String,
        timestamp: Date
    ) -> [AgentNormalizedEvent] {
        let sections = diffText.components(separatedBy: "\ndiff --git ")
        if sections.count <= 1 {
            let path = extractDiffPath(from: diffText) ?? "changes.diff"
            return [.diffRecorded(
                turnID: turnID,
                diff: AgentFileDiff(id: "\(prefix):\(path)", path: path, unifiedDiff: diffText),
                timestamp: timestamp
            )]
        }
        var events: [AgentNormalizedEvent] = []
        for (idx, chunk) in sections.enumerated() {
            let text = idx == 0 ? chunk : "diff --git \(chunk)"
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let path = extractDiffPath(from: trimmed) ?? "file-\(idx).diff"
            events.append(.diffRecorded(
                turnID: turnID,
                diff: AgentFileDiff(id: "\(prefix):\(path)", path: path, unifiedDiff: trimmed),
                timestamp: timestamp
            ))
        }
        return events
    }

    private static func extractDiffPath(from diff: String) -> String? {
        for line in diff.split(separator: "\n") {
            if line.hasPrefix("+++ b/") {
                return String(line.dropFirst(6))
            }
            if line.hasPrefix("diff --git a/"), let range = line.range(of: " b/") {
                return String(line[range.upperBound...])
            }
        }
        return nil
    }
}

/// Pure parser for Codex Companion Mode rollout JSONL files (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`).
/// Prefers `event_msg.item_completed` (PascalCase item types) to prevent duplicating `response_item`
/// and leaking internal `role: "developer"` prompts.
struct CodexRolloutParser {
    private var activeTurnID: String?
    private var hasSeenAuthoritativeTotal = false

    /// Parses one rollout JSONL line into canonical events.
    mutating func parseLine(_ line: String) -> [AgentNormalizedEvent] {
        guard let root = JSONValue.parse(line),
              let topType = root["type"]?.stringValue,
              let payload = root["payload"]
        else { return [] }

        let timestamp = parseISO8601(root["timestamp"]?.stringValue) ?? Date()

        switch topType {
        case "session_meta":
            let threadID = payload["id"]?.stringValue ?? payload["session_id"]?.stringValue
            return [.sessionMetadata(AgentSessionMetadataUpdate(
                externalSessionID: threadID,
                connectionMode: .companionJSONL
            ))]

        case "turn_context":
            let effort = payload["effort"]?.stringValue.flatMap(AgentReasoningEffort.init(harnessValue:))
            if let turnID = payload["turn_id"]?.stringValue {
                activeTurnID = turnID
            }
            return [.sessionMetadata(AgentSessionMetadataUpdate(
                modelName: payload["model"]?.stringValue,
                reasoningEffort: effort
            ))]

        case "event_msg":
            return parseEventMessage(payload, timestamp: timestamp)

        case "token_usage_record":
            let threadUsage = payload["thread_token_usage"].map(parseRolloutTokenUsage)
            let turnUsage = (payload["turn_token_usage"] ?? payload["usage"]).map(parseRolloutTokenUsage)
            let turnID = payload["turn_id"]?.stringValue ?? activeTurnID
            if let threadUsage, !threadUsage.isEmpty {
                hasSeenAuthoritativeTotal = true
                let validTurn = (turnUsage?.isEmpty == false) ? turnUsage : nil
                return [.totalTokenUsageUpdated(turnID: turnID, turnUsage: validTurn, sessionTotal: threadUsage)]
            }
            if !hasSeenAuthoritativeTotal, let turnUsage, !turnUsage.isEmpty {
                return [.tokenUsageRecorded(turnID: turnID, usage: turnUsage)]
            }
            return []

        case "compacted":
            return [.systemNotice(
                turnID: activeTurnID,
                notice: AgentSystemNotice(level: .info, title: "Context Compacted", message: "Session context was compacted."),
                timestamp: timestamp
            )]

        case "response_item":
            // Only extract live in-flight subagent spawn tool calls before item_completed arrives;
            // ignore raw messages/developer prompts to avoid duplicate rendering.
            if payload["type"]?.stringValue == "function_call",
               let name = payload["name"]?.stringValue,
               name == "spawn_agent" || name == "wait"
            {
                let callID = payload["call_id"]?.stringValue ?? UUID().uuidString
                let call = AgentToolCall(
                    id: callID,
                    name: name,
                    category: .subagent,
                    summary: name == "spawn_agent" ? "Spawning Codex subagent…" : "Waiting on subagent…",
                    inputPreview: payload["arguments"]?.displayPreview,
                    status: .running
                )
                return [.toolCallUpdated(turnID: activeTurnID, toolCall: call, timestamp: timestamp)]
            }
            return []

        default:
            return []
        }
    }

    private mutating func parseEventMessage(_ payload: JSONValue, timestamp: Date) -> [AgentNormalizedEvent] {
        let msgType = payload["type"]?.stringValue ?? ""
        switch msgType {
        case "task_started":
            let turnID = payload["turn_id"]?.stringValue ?? UUID().uuidString
            activeTurnID = turnID
            return [.runStateChanged(.running)]

        case "task_complete":
            let turnID = payload["turn_id"]?.stringValue ?? activeTurnID
            return [.turnCompleted(AgentTurnCompletionPayload(turnID: turnID, timestamp: timestamp))]

        case "turn_aborted":
            let turnID = payload["turn_id"]?.stringValue ?? activeTurnID
            return [.turnCompleted(AgentTurnCompletionPayload(turnID: turnID, timestamp: timestamp))]

        case "thread_settings_applied":
            let settings = payload["thread_settings"]
            let effort = settings?["reasoning_effort"]?.stringValue.flatMap(AgentReasoningEffort.init(harnessValue:))
            return [.sessionMetadata(AgentSessionMetadataUpdate(
                modelName: settings?["model"]?.stringValue,
                reasoningEffort: effort
            ))]

        case "token_count":
            let info = payload["info"]
            let totalUsage = info?["total_token_usage"].map(parseRolloutTokenUsage)
            let lastUsage = info?["last_token_usage"].map(parseRolloutTokenUsage)
            if let totalUsage, !totalUsage.isEmpty {
                hasSeenAuthoritativeTotal = true
                let validLast = (lastUsage?.isEmpty == false) ? lastUsage : nil
                return [.totalTokenUsageUpdated(turnID: activeTurnID, turnUsage: validLast, sessionTotal: totalUsage)]
            }
            if !hasSeenAuthoritativeTotal, let lastUsage, !lastUsage.isEmpty {
                return [.tokenUsageRecorded(turnID: activeTurnID, usage: lastUsage)]
            }
            return []

        case "item_completed":
            let turnID = payload["turn_id"]?.stringValue ?? activeTurnID
            return parseCompletedRolloutItem(payload["item"], turnID: turnID, timestamp: timestamp)

        case "user_message":
            guard let text = payload["message"]?.stringValue, !text.isEmpty else { return [] }
            let turnID = activeTurnID ?? UUID().uuidString
            return [.turnStarted(AgentTurnStartPayload(turnID: turnID, userText: text, timestamp: timestamp))]

        case "agent_message":
            guard let text = payload["message"]?.stringValue, !text.isEmpty else { return [] }
            return [.markdownCompleted(AgentTextBlockPayload(
                turnID: activeTurnID,
                blockID: UUID().uuidString,
                text: text,
                timestamp: timestamp
            ))]

        default:
            return []
        }
    }

    private mutating func parseCompletedRolloutItem(
        _ item: JSONValue?,
        turnID: String?,
        timestamp: Date
    ) -> [AgentNormalizedEvent] {
        guard let item, let type = item["type"]?.stringValue else { return [] }
        let id = item["id"]?.stringValue ?? UUID().uuidString

        switch type {
        case "UserMessage":
            let parts = item["content"]?.arrayValue ?? []
            let text = parts.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            guard !text.isEmpty else { return [] }
            let resolvedTurnID = turnID ?? id
            activeTurnID = resolvedTurnID
            return [.turnStarted(AgentTurnStartPayload(turnID: resolvedTurnID, userText: text, timestamp: timestamp))]

        case "AgentMessage":
            let parts = item["content"]?.arrayValue ?? []
            let text = parts.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            guard !text.isEmpty else { return [] }
            return [.markdownCompleted(AgentTextBlockPayload(turnID: turnID, blockID: id, text: text, timestamp: timestamp))]

        case "Reasoning":
            let summaryParts = item["summary_text"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let rawParts = item["raw_content"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let text = (rawParts.isEmpty ? summaryParts : rawParts).joined(separator: "\n\n")
            guard !text.isEmpty else { return [] }
            return [.thinkingCompleted(AgentThinkingCompletedPayload(
                turnID: turnID,
                blockID: id,
                text: text,
                summary: summaryParts.first,
                timestamp: timestamp
            ))]

        case "CommandExecution":
            let cmdParts = item["command"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let fullCmd = cmdParts.isEmpty ? (item["command"]?.stringValue ?? "command") : cmdParts.joined(separator: " ")
            let unwrappedCmd = Self.unwrapShellCommand(parts: cmdParts, fallback: fullCmd)
            let exitCode = item["exit_code"]?.intValue
            let statusStr = item["status"]?.stringValue?.lowercased() ?? "completed"
            let status: AgentWorkStatus = (statusStr == "failed" || (exitCode ?? 0) != 0) ? .failed : .succeeded
            let secs = item["duration"]?["secs"]?.doubleValue ?? 0
            let nanos = item["duration"]?["nanos"]?.doubleValue ?? 0
            let duration = (secs > 0 || nanos > 0) ? secs + nanos / 1_000_000_000.0 : nil
            let parsedCmds = item["parsed_cmd"]?.arrayValue ?? []
            let category: AgentToolCategory = if let firstType = parsedCmds.first?["type"]?.stringValue {
                switch firstType {
                case "read",
                     "list_files": .read
                case "search": .search
                default: .command
                }
            } else {
                .command
            }
            let summary = Self.summarizeRolloutCommand(parsedCmds: parsedCmds, command: unwrappedCmd)
            let paths = parsedCmds.compactMap { $0["path"]?.stringValue }
            let toolCall = AgentToolCall(
                id: id,
                name: "commandExecution",
                category: category,
                summary: summary,
                inputPreview: fullCmd,
                outputPreview: item["aggregated_output"]?.stringValue,
                status: status,
                durationSeconds: duration,
                exitCode: exitCode,
                filePaths: paths
            )
            return [.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp)]

        case "FileChange":
            let changesMap = item["changes"]?.objectValue ?? [:]
            var events: [AgentNormalizedEvent] = []
            var paths: [String] = []
            for (path, changeVal) in changesMap.sorted(by: { $0.key < $1.key }) {
                paths.append(path)
                let rawKind = changeVal["type"]?.stringValue ?? "update"
                let kind: AgentFileChangeKind = switch rawKind {
                case "add": .added
                case "delete": .deleted
                default: .modified
                }
                let diffText = changeVal["diff"]?.stringValue
                    ?? changeVal["unified_diff"]?.stringValue
                    ?? changeVal["content"]?.stringValue
                    ?? ""
                events.append(.diffRecorded(
                    turnID: turnID,
                    diff: AgentFileDiff(id: "\(id):\(path)", path: path, changeKind: kind, unifiedDiff: diffText),
                    timestamp: timestamp
                ))
            }
            let status: AgentWorkStatus = item["status"]?.stringValue?.lowercased() == "failed" ? .failed : .succeeded
            let toolCall = AgentToolCall(
                id: id,
                name: "fileChange",
                category: .edit,
                summary: paths
                    .isEmpty ? "File changes" : "Edited \(paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))",
                outputPreview: item["stdout"]?.stringValue ?? item["stderr"]?.stringValue,
                status: status,
                filePaths: paths
            )
            events.insert(.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp), at: 0)
            return events

        case "McpToolCall":
            let server = item["server"]?.stringValue ?? "mcp"
            let tool = item["tool"]?.stringValue ?? "tool"
            let isError = item["result"]?["isError"]?.boolValue ?? false
            let toolCall = AgentToolCall(
                id: id,
                name: "\(server).\(tool)",
                category: .mcp,
                summary: "\(server): \(tool)",
                inputPreview: item["arguments"]?.displayPreview,
                outputPreview: item["result"]?.displayPreview,
                status: isError ? .failed : .succeeded
            )
            return [.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp)]

        case "ImageView":
            guard let path = item["path"]?.stringValue else { return [] }
            let artifact = AgentMediaArtifact(id: id, title: (path as NSString).lastPathComponent, kind: .image, path: path)
            return [.mediaArtifactAdded(turnID: turnID, artifact: artifact, timestamp: timestamp)]

        case "SubAgentActivity":
            let agentThreadID = item["agent_thread_id"]?.stringValue ?? id
            let agentPath = item["agent_path"]?.stringValue ?? "Subagent"
            let kindStr = item["kind"]?.stringValue ?? "running"
            let summary = AgentSubagentSummary(
                id: agentThreadID,
                name: (agentPath as NSString).lastPathComponent,
                role: kindStr,
                modelName: item["model"]?.stringValue,
                harnessKind: .codex,
                status: AgentSubagentStatus(harnessStatus: kindStr),
                currentActivity: kindStr,
                stepCount: 1,
                conversationID: agentThreadID
            )
            return [.subagentUpdated(AgentSubagentUpdatePayload(
                turnID: turnID,
                summary: summary,
                addTimelineCard: true,
                timestamp: timestamp
            ))]

        case "ContextCompaction":
            return [.systemNotice(
                turnID: turnID,
                notice: AgentSystemNotice(level: .info, title: "Context Compacted", message: "Conversation history was compacted."),
                timestamp: timestamp
            )]

        default:
            return []
        }
    }

    private static func unwrapShellCommand(parts: [String], fallback: String) -> String {
        if parts.count == 3 {
            let shellName = (parts[0] as NSString).lastPathComponent
            if ["zsh", "bash", "sh", "fish"].contains(shellName), ["-lc", "-c", "-l"].contains(parts[1]) {
                return parts[2]
            }
        }
        return fallback
    }

    private static func summarizeRolloutCommand(parsedCmds: [JSONValue], command: String) -> String {
        if let first = parsedCmds.first, let type = first["type"]?.stringValue {
            switch type {
            case "read":
                if let path = first["path"]?.stringValue, !path.isEmpty {
                    return "Read \((path as NSString).lastPathComponent)"
                }
            case "list_files":
                return "Listed \(first["path"]?.stringValue ?? "files")"
            case "search":
                return "Searched \(first["query"]?.stringValue ?? "workspace")"
            default:
                break
            }
        }
        let firstLine = command
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? command
        return firstLine.count > 72 ? String(firstLine.prefix(71)) + "…" : firstLine
    }

    private func parseRolloutTokenUsage(_ obj: JSONValue) -> AgentTokenUsage {
        AgentTokenUsage(
            inputTokens: obj["input_tokens"]?.intValue ?? 0,
            outputTokens: obj["output_tokens"]?.intValue ?? 0,
            cachedInputTokens: obj["cached_input_tokens"]?.intValue ?? 0,
            reasoningTokens: obj["reasoning_output_tokens"]?.intValue ?? 0
        )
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

/// Discovers local Codex sessions and child subagent rollouts from `~/.codex/state_5.sqlite`
/// with a filesystem fallback under `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`.
enum CodexSessionDiscovery {
    struct DiscoveredThread: Hashable {
        var threadID: String
        var rolloutPath: String
        var title: String?
        var model: String?
        var parentThreadID: String?
        var agentRole: String?
        var agentNickname: String?
    }

    /// Finds the most recently active root Codex rollout for `workingDirectory`.
    /// When `externalSessionID` is provided, matches that exact thread first.
    /// When `createdAfter` is provided (live Companion CLI launch time), only matches
    /// threads created at or after `createdAfter - 15s` so a fresh CLI pane never hijacks
    /// an unrelated session running in another window.
    static func findActiveThread(
        workingDirectory: String,
        codexHome: String = "\(NSHomeDirectory())/.codex",
        externalSessionID: String? = nil,
        createdAfter: Date? = nil
    ) -> DiscoveredThread? {
        let normalizedCWD = (workingDirectory as NSString).standardizingPath
        let dbPath = (codexHome as NSString).appendingPathComponent("state_5.sqlite")

        if let externalSessionID, !externalSessionID.isEmpty {
            let exactSQL = """
            SELECT id, rollout_path, title, preview, model, attached_thread_parent_id, agent_nickname, agent_role
            FROM threads
            WHERE id = ?
            LIMIT 1
            """
            let rows = SQLiteReadOnlyStore.query(databasePath: dbPath, sql: exactSQL, bindings: [externalSessionID])
            if let row = rows.first, let id = row["id"], let path = row["rollout_path"], !path.isEmpty {
                return DiscoveredThread(
                    threadID: id,
                    rolloutPath: path,
                    title: row["title"]?.isEmpty == false ? row["title"] : row["preview"],
                    model: row["model"],
                    parentThreadID: nil,
                    agentRole: row["agent_role"],
                    agentNickname: row["agent_nickname"]
                )
            }
        }

        let minCreatedEpoch: Int? = createdAfter.map { Int($0.timeIntervalSince1970) - 15 }
        let sql: String
        let bindings: [String]
        if let minCreatedEpoch {
            sql = """
            SELECT id, rollout_path, title, preview, model, attached_thread_parent_id, agent_nickname, agent_role
            FROM threads
            WHERE cwd = ? AND archived = 0
              AND (attached_thread_parent_id IS NULL OR attached_thread_parent_id = '')
              AND created_at >= CAST(? AS INTEGER)
            ORDER BY recency_at_ms DESC
            LIMIT 1
            """
            bindings = [normalizedCWD, String(minCreatedEpoch)]
        } else {
            sql = """
            SELECT id, rollout_path, title, preview, model, attached_thread_parent_id, agent_nickname, agent_role
            FROM threads
            WHERE cwd = ? AND archived = 0 AND (attached_thread_parent_id IS NULL OR attached_thread_parent_id = '')
            ORDER BY recency_at_ms DESC
            LIMIT 1
            """
            bindings = [normalizedCWD]
        }
        let rows = SQLiteReadOnlyStore.query(databasePath: dbPath, sql: sql, bindings: bindings)
        if let row = rows.first, let id = row["id"], let path = row["rollout_path"], !path.isEmpty {
            return DiscoveredThread(
                threadID: id,
                rolloutPath: path,
                title: row["title"]?.isEmpty == false ? row["title"] : row["preview"],
                model: row["model"],
                parentThreadID: nil,
                agentRole: row["agent_role"],
                agentNickname: row["agent_nickname"]
            )
        }

        // Fallback: scan recent rollout-*.jsonl files by mtime and inspect line 1 session_meta.
        return scanSessionsDirectory(
            workingDirectory: normalizedCWD,
            codexHome: codexHome,
            externalSessionID: externalSessionID,
            createdAfter: createdAfter
        )
    }

    /// Finds child subagent threads spawned by `parentThreadID`.
    static func findChildThreads(
        parentThreadID: String,
        codexHome: String = "\(NSHomeDirectory())/.codex"
    ) -> [DiscoveredThread] {
        let dbPath = (codexHome as NSString).appendingPathComponent("state_5.sqlite")
        let sql = """
        SELECT id, rollout_path, title, preview, model, attached_thread_parent_id, agent_nickname, agent_role
        FROM threads
        WHERE attached_thread_parent_id = ? OR source LIKE ?
        ORDER BY created_at_ms ASC
        """
        let rows = SQLiteReadOnlyStore.query(
            databasePath: dbPath,
            sql: sql,
            bindings: [parentThreadID, "%\(parentThreadID)%"]
        )
        return rows.compactMap { row in
            guard let id = row["id"], id != parentThreadID,
                  let path = row["rollout_path"], !path.isEmpty
            else { return nil }
            return DiscoveredThread(
                threadID: id,
                rolloutPath: path,
                title: row["title"]?.isEmpty == false ? row["title"] : row["preview"],
                model: row["model"],
                parentThreadID: parentThreadID,
                agentRole: row["agent_role"],
                agentNickname: row["agent_nickname"]
            )
        }
    }

    private static func scanSessionsDirectory(
        workingDirectory: String,
        codexHome: String,
        externalSessionID: String? = nil,
        createdAfter: Date? = nil
    ) -> DiscoveredThread? {
        let sessionsRoot = (codexHome as NSString).appendingPathComponent("sessions")
        let fileManager = FileManager.default
        let cutoff = createdAfter?.addingTimeInterval(-15)
        var candidates: [(path: String, mtime: Date)] = []

        if let cutoff {
            // Fast path: inspect only recent YYYY/MM/DD buckets around the launch time.
            var searchDirs: [String] = []
            let calendar = Calendar(identifier: .gregorian)
            for offsetDays in -1 ... 1 {
                if let day = calendar.date(byAdding: .day, value: offsetDays, to: Date()) {
                    let comps = calendar.dateComponents([.year, .month, .day], from: day)
                    if let y = comps.year, let m = comps.month, let d = comps.day {
                        let bucket = String(format: "%@/%04d/%02d/%02d", sessionsRoot, y, m, d)
                        if fileManager.fileExists(atPath: bucket), !searchDirs.contains(bucket) {
                            searchDirs.append(bucket)
                        }
                    }
                }
            }
            for dir in searchDirs {
                guard let names = try? fileManager.contentsOfDirectory(atPath: dir) else { continue }
                for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                    let fullPath = (dir as NSString).appendingPathComponent(name)
                    if let attrs = try? fileManager.attributesOfItem(atPath: fullPath),
                       let mtime = attrs[.modificationDate] as? Date
                    {
                        let created = (attrs[.creationDate] as? Date) ?? mtime
                        if created >= cutoff {
                            candidates.append((fullPath, mtime))
                        }
                    }
                }
            }
        } else if let enumerator = fileManager.enumerator(atPath: sessionsRoot) {
            while let relative = enumerator.nextObject() as? String {
                guard relative.hasSuffix(".jsonl"), (relative as NSString).lastPathComponent.hasPrefix("rollout-") else { continue }
                let fullPath = (sessionsRoot as NSString).appendingPathComponent(relative)
                if let attrs = try? fileManager.attributesOfItem(atPath: fullPath),
                   let mtime = attrs[.modificationDate] as? Date
                {
                    candidates.append((fullPath, mtime))
                }
            }
        }
        candidates.sort { $0.mtime > $1.mtime }

        for candidate in candidates.prefix(25) {
            guard let firstLine = readFirstLine(at: candidate.path),
                  let json = JSONValue.parse(firstLine),
                  json["type"]?.stringValue == "session_meta",
                  let cwd = json["payload"]?["cwd"]?.stringValue
            else { continue }
            let id = json["payload"]?["id"]?.stringValue ?? UUID().uuidString
            if let externalSessionID, !externalSessionID.isEmpty {
                if id == externalSessionID {
                    return DiscoveredThread(threadID: id, rolloutPath: candidate.path)
                }
                continue
            }
            if (cwd as NSString).standardizingPath == workingDirectory {
                return DiscoveredThread(threadID: id, rolloutPath: candidate.path)
            }
        }
        return nil
    }

    private static func readFirstLine(at path: String) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 8192)) ?? Data()
        guard !data.isEmpty else { return nil }
        let chunk = String(decoding: data, as: UTF8.self)
        return chunk.split(separator: "\n", maxSplits: 1).first.map(String.init)
    }
}

/// Unified Codex adapter supporting both Native (`codex app-server --stdio`) and Companion JSONL modes.
@MainActor
final class CodexAdapter: AgentAdapter {
    let harnessKind: AgentHarnessKind = .codex
    let connectionMode: AgentConnectionMode
    var capabilities: AgentAdapterCapabilities {
        connectionMode == .nativeProtocol ? .fullNative : .companionLive
    }

    let events: AsyncStream<AgentNormalizedEvent>

    private let continuation: AsyncStream<AgentNormalizedEvent>.Continuation
    private let client: JSONRPCStdioClient
    private let fileTransport: any FileTailTransport
    private weak var ptyBridge: (any PTYBridgeTransport)?
    private let codexHome: String

    private var incomingTask: Task<Void, Never>?
    private var companionTailTask: Task<Void, Never>?
    private var subagentPollTask: Task<Void, Never>?
    private var activeThreadID: String?
    private var activeTurnID: String?
    private var activeModel: String?
    private var activeEffort: AgentReasoningEffort?
    private var activeApprovalPolicy: AgentApprovalPolicy = .onRequest
    private var pendingRequests: [String: (id: JSONRPCRequestID, method: String)] = [:]

    init(
        mode: AgentConnectionMode = .nativeProtocol,
        processTransport: any ProcessTransport = LocalProcessTransport(),
        fileTransport: any FileTailTransport = LocalFileTailTransport(),
        ptyBridge: (any PTYBridgeTransport)? = nil,
        codexHome: String = "\(NSHomeDirectory())/.codex"
    ) {
        connectionMode = mode
        // Codex v2 JSONRPCMessage omits `"jsonrpc": "2.0"`.
        client = JSONRPCStdioClient(transport: processTransport, includeJSONRPCField: false)
        self.fileTransport = fileTransport
        self.ptyBridge = ptyBridge
        self.codexHome = codexHome
        let pair = AsyncStream<AgentNormalizedEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: AgentAdapterStartConfig) async throws {
        activeModel = configuration.modelName
        activeEffort = configuration.reasoningEffort
        activeApprovalPolicy = configuration.approvalPolicy

        if connectionMode == .nativeProtocol {
            try await startNative(configuration: configuration)
        } else {
            try await startCompanion(configuration: configuration)
        }
    }

    func sendPrompt(_ text: String, attachments: [AgentAttachment]) async throws {
        if connectionMode == .nativeProtocol {
            guard let threadID = activeThreadID else {
                throw AgentAdapterError.sessionNotStarted
            }
            let params = CodexProtocolCodec.turnStartParams(
                threadID: threadID,
                text: text,
                attachments: attachments,
                options: CodexProtocolCodec.TurnStartOptions(
                    model: activeModel,
                    effort: activeEffort,
                    approvalPolicy: activeApprovalPolicy
                )
            )
            let provisionalID = UUID().uuidString
            activeTurnID = provisionalID
            continuation.yield(.turnStarted(AgentTurnStartPayload(
                turnID: provisionalID,
                userText: text,
                attachments: attachments
            )))

            let result = try await client.sendRequest(method: "turn/start", params: params)
            if let serverTurnID = result["turn"]?["id"]?.stringValue {
                activeTurnID = serverTurnID
            }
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
            guard let threadID = activeThreadID, let turnID = activeTurnID else {
                client.sendInterrupt()
                return
            }
            _ = try? await client.sendRequest(
                method: "turn/interrupt",
                params: .object([
                    "threadId": .string(threadID),
                    "turnId": .string(turnID),
                ])
            )
        } else {
            ptyBridge?.sendInterrupt()
        }
    }

    func respond(to response: AgentPromptResponse) async throws {
        guard let entry = pendingRequests.removeValue(forKey: response.promptID) else {
            continuation.yield(.pendingPromptChanged(nil))
            return
        }
        let result = CodexProtocolCodec.encodeServerResponse(method: entry.method, response: response)
        try client.sendResponse(id: entry.id, result: result)
        continuation.yield(.pendingPromptChanged(nil))
    }

    func setModel(_ modelID: String) async throws {
        activeModel = modelID
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(modelName: modelID)))
    }

    func setReasoningEffort(_ effort: AgentReasoningEffort) async throws {
        activeEffort = effort
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(reasoningEffort: effort)))
    }

    func setApprovalPolicy(_ policy: AgentApprovalPolicy) async throws {
        activeApprovalPolicy = policy
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(approvalPolicy: policy)))
    }

    func stop() async {
        incomingTask?.cancel()
        companionTailTask?.cancel()
        subagentPollTask?.cancel()
        incomingTask = nil
        companionTailTask = nil
        subagentPollTask = nil
        pendingRequests.removeAll()
        client.stop()
        continuation.finish()
    }

    // MARK: - Native startup

    private func startNative(configuration: AgentAdapterStartConfig) async throws {
        let binaryName = configuration.customBinaryPath ?? "codex"
        guard let executablePath = CLIPathResolver.resolve(binaryName) else {
            throw AgentAdapterError.binaryNotFound(binaryName)
        }
        let args = configuration.customArguments.isEmpty ? ["app-server", "--stdio"] : configuration.customArguments
        let env = CLIPathResolver.childEnvironment(overrides: configuration.environmentOverrides)
        try client.start(
            executablePath: executablePath,
            arguments: args,
            workingDirectory: configuration.workingDirectory,
            environment: env
        )

        startIncomingRPCLoop()

        // Required Codex handshake: initialize -> initialized (notification, no params).
        _ = try await client.sendRequest(method: "initialize", params: CodexProtocolCodec.initializeParams())
        try client.sendNotification(method: "initialized")

        // Populate models asynchronously without blocking thread start if model/list fails.
        if let modelsResult = try? await client.sendRequest(method: "model/list", params: .object([:])) {
            let options = CodexProtocolCodec.parseModelList(modelsResult)
            if !options.isEmpty {
                continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(availableModels: options)))
            }
        }

        let threadResult: JSONValue
        if let resumeID = configuration.externalSessionID, !resumeID.isEmpty {
            do {
                threadResult = try await client.sendRequest(
                    method: "thread/resume",
                    params: CodexProtocolCodec.threadResumeParams(threadID: resumeID, config: configuration)
                )
            } catch {
                logger.warning("codex thread/resume failed, starting fresh thread: \(EnglishErrorText.describe(error), privacy: .public)")
                threadResult = try await client.sendRequest(
                    method: "thread/start",
                    params: CodexProtocolCodec.threadStartParams(config: configuration)
                )
            }
        } else {
            threadResult = try await client.sendRequest(
                method: "thread/start",
                params: CodexProtocolCodec.threadStartParams(config: configuration)
            )
        }

        let threadObj = threadResult["thread"]
        activeThreadID = threadObj?["id"]?.stringValue ?? configuration.externalSessionID
        let model = threadResult["model"]?.stringValue ?? activeModel
        let effort = threadResult["reasoningEffort"]?.stringValue.flatMap(AgentReasoningEffort.init(harnessValue:)) ?? activeEffort
        activeModel = model
        activeEffort = effort

        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: activeThreadID,
            transcriptPath: threadObj?["path"]?.stringValue,
            title: threadObj?["name"]?.stringValue,
            modelName: model,
            reasoningEffort: effort,
            approvalPolicy: activeApprovalPolicy,
            connectionMode: .nativeProtocol
        )))
        continuation.yield(.runStateChanged(.idle))

        // Replay persisted turns when resuming a thread.
        if let turns = threadObj?["turns"]?.arrayValue {
            for turn in turns {
                let turnID = turn["id"]?.stringValue
                for item in turn["items"]?.arrayValue ?? [] {
                    for event in CodexProtocolCodec.parseThreadItem(item, turnID: turnID, isCompleted: true) {
                        continuation.yield(event)
                    }
                }
                continuation.yield(.turnCompleted(AgentTurnCompletionPayload(turnID: turnID)))
            }
        }
    }

    private func startIncomingRPCLoop() {
        incomingTask?.cancel()
        incomingTask = Task { [weak self] in
            guard let self else { return }
            for await message in client.incomingMessages {
                handleRPCMessage(message)
            }
        }
    }

    private func handleRPCMessage(_ message: JSONRPCIncomingMessage) {
        switch message {
        case let .notification(method, params):
            let events = CodexProtocolCodec.parseNotification(
                method: method,
                params: params,
                fallbackTurnID: activeTurnID
            )
            for event in events {
                if case let .turnStarted(payload) = event {
                    activeTurnID = payload.turnID
                }
                if case let .turnCompleted(payload) = event, payload.turnID == activeTurnID {
                    activeTurnID = nil
                }
                continuation.yield(event)
            }

        case let .request(id, method, params):
            if let prompt = CodexProtocolCodec.parseServerRequest(id: id, method: method, params: params) {
                pendingRequests[prompt.id] = (id, method)
                continuation.yield(.pendingPromptChanged(prompt))
            } else {
                logger.debug("unhandled codex server request: \(method, privacy: .public)")
                try? client.sendResponse(id: id, result: .object([:]))
            }

        case .transportEnded:
            if let turnID = activeTurnID {
                continuation.yield(.turnCompleted(AgentTurnCompletionPayload(
                    turnID: turnID,
                    errorMessage: "Codex app-server exited"
                )))
                activeTurnID = nil
            }
            continuation.yield(.runStateChanged(.idle))
        }
    }

    // MARK: - Companion JSONL startup

    private func startCompanion(configuration: AgentAdapterStartConfig) async throws {
        let rolloutPath: String
        if let explicitPath = configuration.transcriptPath, fileTransport.fileExists(at: explicitPath) {
            rolloutPath = explicitPath
            activeThreadID = configuration.externalSessionID
        } else if let discovered = CodexSessionDiscovery.findActiveThread(
            workingDirectory: configuration.workingDirectory,
            codexHome: codexHome,
            externalSessionID: configuration.externalSessionID,
            createdAfter: configuration.processStartDate
        ) {
            rolloutPath = discovered.rolloutPath
            activeThreadID = discovered.threadID
            continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
                externalSessionID: discovered.threadID,
                transcriptPath: discovered.rolloutPath,
                title: discovered.title,
                modelName: discovered.model,
                connectionMode: .companionJSONL
            )))
        } else {
            throw AgentAdapterError.sessionNotStarted
        }

        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: activeThreadID,
            transcriptPath: rolloutPath,
            connectionMode: .companionJSONL
        )))

        companionTailTask?.cancel()
        companionTailTask = Task { [weak self, fileTransport] in
            var parser = CodexRolloutParser()
            for await batch in fileTransport.tailLineBatches(at: rolloutPath, pollInterval: .milliseconds(150)) {
                guard !Task.isCancelled, let self else { break }
                var batchEvents: [AgentNormalizedEvent] = []
                batchEvents.reserveCapacity(batch.count)
                for line in batch {
                    let parsed = parser.parseLine(line)
                    for event in parsed {
                        if case let .sessionMetadata(meta) = event, let extID = meta.externalSessionID {
                            activeThreadID = extID
                        }
                        batchEvents.append(event)
                    }
                }
                if !batchEvents.isEmpty {
                    continuation.yield(.batch(batchEvents))
                }
            }
        }

        subagentPollTask?.cancel()
        subagentPollTask = Task { [weak self, codexHome] in
            var lastEmitted: [String: AgentSubagentSummary] = [:]
            while !Task.isCancelled {
                if let self, let parentID = activeThreadID {
                    let children = CodexSessionDiscovery.findChildThreads(parentThreadID: parentID, codexHome: codexHome)
                    for child in children {
                        let summary = AgentSubagentSummary(
                            id: child.threadID,
                            parentID: parentID,
                            name: child.agentNickname ?? child.title ?? "Codex Subagent",
                            role: child.agentRole,
                            modelName: child.model,
                            harnessKind: .codex,
                            status: .running,
                            currentActivity: child.title,
                            stepCount: 0,
                            transcriptPath: child.rolloutPath,
                            conversationID: child.threadID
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
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
