import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "GenericACPAdapter")

/// Pure codec translating Agent Client Protocol (ACP) JSON-RPC payloads to canonical Hermit events.
enum ACPProtocolCodec {
    /// Builds the `initialize` params payload per ACP v1 specification.
    /// Self-contained CLIs (such as `agy acp` and `opencode acp`) keep their own built-in tools
    /// when `fs` and `terminal` client capabilities are false.
    static func initializeParams(advertiseFileSystem: Bool = false) -> JSONValue {
        .object([
            "protocolVersion": .int(1),
            "clientCapabilities": .object([
                "fs": .object([
                    "readTextFile": .bool(advertiseFileSystem),
                    "writeTextFile": .bool(advertiseFileSystem),
                ]),
                "terminal": .bool(false),
            ]),
            "clientInfo": .object([
                "name": .string("Hermit"),
                "title": .string("Hermit"),
                "version": .string("1.0.0"),
            ]),
        ])
    }

    /// Builds `session/new` params.
    static func newSessionParams(workingDirectory: String) -> JSONValue {
        .object([
            "cwd": .string(workingDirectory),
            "mcpServers": .array([]),
        ])
    }

    /// Builds `session/load` params for resuming an existing ACP session.
    static func loadSessionParams(sessionID: String, workingDirectory: String) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "cwd": .string(workingDirectory),
            "mcpServers": .array([]),
        ])
    }

    /// Builds `session/prompt` params from user text and attachments.
    static func promptParams(sessionID: String, text: String, attachments: [AgentAttachment]) -> JSONValue {
        var blocks: [JSONValue] = []
        if !text.isEmpty {
            blocks.append(.object([
                "type": .string("text"),
                "text": .string(text),
            ]))
        }
        for attachment in attachments {
            blocks.append(.object([
                "type": .string("resource_link"),
                "uri": .string(URL(fileURLWithPath: attachment.path).absoluteString),
                "name": .string(attachment.displayName),
            ]))
        }
        return .object([
            "sessionId": .string(sessionID),
            "prompt": .array(blocks),
        ])
    }

    /// Builds the response result for `session/request_permission`.
    static func permissionOutcome(optionID: String?) -> JSONValue {
        if let optionID {
            return .object([
                "outcome": .object([
                    "outcome": .string("selected"),
                    "optionId": .string(optionID),
                ]),
            ])
        }
        return .object([
            "outcome": .object([
                "outcome": .string("cancelled"),
            ]),
        ])
    }

    /// Parses an ACP `session/update` notification into zero or more normalized events.
    static func parseSessionUpdate(
        params: JSONValue?,
        turnID: String?,
        harnessKind: AgentHarnessKind,
        timestamp: Date = Date()
    ) -> [AgentNormalizedEvent] {
        guard let params else { return [] }
        let update = params["update"] ?? params
        let updateType = update["sessionUpdate"]?.stringValue
            ?? update["type"]?.stringValue
            ?? ""

        switch updateType {
        case "user_message_chunk":
            let text = extractTextContent(update["content"]) ?? update["text"]?.stringValue ?? ""
            guard !text.isEmpty else { return [] }
            return [.turnStarted(AgentTurnStartPayload(userText: text, timestamp: timestamp))]

        case "agent_message_chunk":
            let text = extractTextContent(update["content"]) ?? update["text"]?.stringValue ?? ""
            guard !text.isEmpty else { return [] }
            return [.markdownDelta(AgentTextDeltaPayload(turnID: turnID, delta: text, timestamp: timestamp))]

        case "agent_thought_chunk":
            let text = extractTextContent(update["content"]) ?? update["text"]?.stringValue ?? ""
            guard !text.isEmpty else { return [] }
            return [.thinkingDelta(AgentThinkingDeltaPayload(turnID: turnID, delta: text, timestamp: timestamp))]

        case "tool_call",
             "tool_call_update":
            return parseToolCallUpdate(update, turnID: turnID, timestamp: timestamp)

        case "plan":
            let entries = update["entries"]?.arrayValue ?? []
            let items: [AgentPlanItem] = entries.enumerated().map { idx, entry in
                let title = entry["content"]?.stringValue ?? entry["title"]?.stringValue ?? "Step \(idx + 1)"
                let rawStatus = entry["status"]?.stringValue?.lowercased() ?? "pending"
                let status: AgentPlanItem.Status = switch rawStatus {
                case "in_progress",
                     "inprogress": .inProgress
                case "completed",
                     "done": .done
                case "failed": .failed
                case "skipped": .skipped
                default: .pending
                }
                return AgentPlanItem(id: entry["id"]?.stringValue ?? "acp-plan-\(idx)", title: title, status: status)
            }
            guard !items.isEmpty else { return [] }
            return [.planUpdated(turnID: turnID, checklist: AgentPlanChecklist(title: "Plan", items: items), timestamp: timestamp)]

        case "available_commands_update":
            let rawCommands = update["availableCommands"]?.arrayValue ?? []
            let commands: [AgentSlashCommand] = rawCommands.compactMap { item in
                guard let name = item["name"]?.stringValue, !name.isEmpty else { return nil }
                return AgentSlashCommand(
                    name: name,
                    description: item["description"]?.stringValue ?? "",
                    argumentHint: item["input"]?["hint"]?.stringValue,
                    harnessKind: harnessKind,
                    source: .harness
                )
            }
            return [.sessionMetadata(AgentSessionMetadataUpdate(slashCommands: commands))]

        case "current_mode_update":
            if let modeID = update["currentModeId"]?.stringValue {
                return [.systemNotice(
                    turnID: turnID,
                    notice: AgentSystemNotice(level: .info, title: "Mode", message: "Switched mode to \(modeID)"),
                    timestamp: timestamp
                )]
            }
            return []

        case "config_option_update",
             "session_info_update":
            var meta = AgentSessionMetadataUpdate()
            if let title = update["title"]?.stringValue {
                meta.title = title
            }
            if let model = update["model"]?.stringValue {
                meta.modelName = model
            }
            if let options = update["configOptions"]?.arrayValue {
                for option in options {
                    let optID = option["id"]?.stringValue?.lowercased() ?? ""
                    let current = option["currentValue"]?.stringValue
                    if optID.contains("model"), let current {
                        meta.modelName = current
                    } else if optID.contains("effort") || optID.contains("reasoning"),
                              let current,
                              let effort = AgentReasoningEffort(harnessValue: current)
                    {
                        meta.reasoningEffort = effort
                    }
                }
            }
            return [.sessionMetadata(meta)]

        case "usage_update":
            let usageObj = update["usage"] ?? update
            let input = usageObj["inputTokens"]?.intValue ?? usageObj["input_tokens"]?.intValue ?? 0
            let output = usageObj["outputTokens"]?.intValue ?? usageObj["output_tokens"]?.intValue ?? 0
            let cached = usageObj["cachedReadTokens"]?.intValue ?? usageObj["cached_input_tokens"]?.intValue ?? 0
            let reasoning = usageObj["thoughtTokens"]?.intValue ?? usageObj["reasoningTokens"]?.intValue ?? 0
            let total = AgentTokenUsage(
                inputTokens: input,
                outputTokens: output,
                cachedInputTokens: cached,
                reasoningTokens: reasoning
            )
            guard !total.isEmpty else { return [] }
            return [.totalTokenUsageUpdated(turnID: turnID, turnUsage: total, sessionTotal: total)]

        default:
            return []
        }
    }

    /// Parses an ACP `session/request_permission` server-initiated request into an `AgentPermissionRequest`.
    static func parsePermissionRequest(id: JSONRPCRequestID, params: JSONValue?) -> AgentPermissionRequest {
        let toolCall = params?["toolCall"]
        let title = toolCall?["title"]?.stringValue ?? "Permission Requested"
        let rawInput = toolCall?["rawInput"]?.displayPreview ?? ""
        let kind = toolCall?["kind"]?.stringValue ?? ""

        let rawOptions = params?["options"]?.arrayValue ?? []
        var options: [AgentPromptOption] = rawOptions.compactMap { item in
            guard let optID = item["optionId"]?.stringValue,
                  let label = item["name"]?.stringValue
            else { return nil }
            let rawKind = item["kind"]?.stringValue?.lowercased() ?? ""
            let optKind: AgentPromptOption.Kind = switch rawKind {
            case "allow_once": .approveOnce
            case "allow_always": .approveSession
            case "reject_once",
                 "reject_always": .deny
            default: .choice
            }
            return AgentPromptOption(id: optID, label: label, kind: optKind)
        }
        if options.isEmpty {
            options = AgentPermissionRequest.defaultOptions
        }

        let risk: AgentRiskLevel = (kind == "execute" || kind == "delete") ? .high : .medium
        return AgentPermissionRequest(
            id: "acp-perm-\(id.stringKey)",
            title: title,
            detail: kind.isEmpty ? nil : "Tool kind: \(kind)",
            commandOrPatch: rawInput.isEmpty ? title : rawInput,
            riskLevel: risk,
            options: options,
            harnessRequestID: id.stringKey
        )
    }

    // MARK: - Private helpers

    private static func parseToolCallUpdate(
        _ update: JSONValue,
        turnID: String?,
        timestamp: Date
    ) -> [AgentNormalizedEvent] {
        let callID = update["toolCallId"]?.stringValue ?? UUID().uuidString
        let title = update["title"]?.stringValue ?? update["name"]?.stringValue ?? "Tool call"
        let kind = update["kind"]?.stringValue?.lowercased() ?? ""
        let category: AgentToolCategory = switch kind {
        case "read": .read
        case "edit",
             "delete",
             "move": .edit
        case "search": .search
        case "execute": .command
        case "fetch": .web
        default: AgentToolCategory.infer(fromToolName: title)
        }

        let rawStatus = update["status"]?.stringValue?.lowercased() ?? "in_progress"
        let status: AgentWorkStatus = switch rawStatus {
        case "completed": .succeeded
        case "failed",
             "error": .failed
        case "pending": .awaitingApproval
        default: .running
        }

        var filePaths: [String] = []
        if let locations = update["locations"]?.arrayValue {
            for loc in locations {
                if let path = loc["path"]?.stringValue {
                    filePaths.append(path)
                }
            }
        }

        var events: [AgentNormalizedEvent] = []
        var outputParts: [String] = []
        var inlineDiff: String?

        if let contentItems = update["content"]?.arrayValue {
            for item in contentItems {
                let itemType = item["type"]?.stringValue ?? ""
                if itemType == "diff", let path = item["path"]?.stringValue {
                    let oldText = item["oldText"]?.stringValue ?? ""
                    let newText = item["newText"]?.stringValue ?? ""
                    let unified = synthesizeSimpleDiff(path: path, oldText: oldText, newText: newText)
                    inlineDiff = unified
                    filePaths.append(path)
                    let changeKind: AgentFileChangeKind = oldText.isEmpty ? .added : (newText.isEmpty ? .deleted : .modified)
                    events.append(.diffRecorded(
                        turnID: turnID,
                        diff: AgentFileDiff(id: "\(callID):\(path)", path: path, changeKind: changeKind, unifiedDiff: unified),
                        timestamp: timestamp
                    ))
                } else if let text = extractTextContent(item["content"] ?? item) {
                    outputParts.append(text)
                }
            }
        }

        let inputPreview = update["rawInput"]?.displayPreview
        let outputPreview = outputParts.isEmpty ? update["rawOutput"]?.displayPreview : outputParts.joined(separator: "\n")
        let toolCall = AgentToolCall(
            id: callID,
            name: kind.isEmpty ? title : kind,
            category: category,
            summary: title,
            inputPreview: inputPreview?.isEmpty == true ? nil : inputPreview,
            outputPreview: outputPreview?.isEmpty == true ? nil : outputPreview,
            status: status,
            filePaths: Array(Set(filePaths)),
            diff: inlineDiff
        )
        events.insert(.toolCallUpdated(turnID: turnID, toolCall: toolCall, timestamp: timestamp), at: 0)
        return events
    }

    private static func extractTextContent(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let text = value.stringValue {
            return text
        }
        if let text = value["text"]?.stringValue {
            return text
        }
        if let items = value.arrayValue {
            let texts = items.compactMap { $0["text"]?.stringValue }
            return texts.isEmpty ? nil : texts.joined()
        }
        return nil
    }

    private static func synthesizeSimpleDiff(path: String, oldText: String, newText: String) -> String {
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
}

/// Spec-compliant Agent Client Protocol (ACP) stdio adapter supporting any ACP-compatible CLI
/// (such as `agy acp`, `opencode acp`, `gemini`, or custom user harnesses).
@MainActor
final class GenericACPAdapter: AgentAdapter {
    let harnessKind: AgentHarnessKind
    let connectionMode: AgentConnectionMode = .nativeProtocol
    let capabilities: AgentAdapterCapabilities = [
        .sendPrompt,
        .interrupt,
        .changeModel,
        .structuredPrompts,
        .resumeSession,
    ]
    let events: AsyncStream<AgentNormalizedEvent>

    private let continuation: AsyncStream<AgentNormalizedEvent>.Continuation
    private let client: JSONRPCStdioClient
    private let commandOverride: [String]
    private var incomingTask: Task<Void, Never>?
    private var activeSessionID: String?
    private var activeTurnID: String?
    private var workingDirectory = ""
    private var pendingPermissionRequests: [String: JSONRPCRequestID] = [:]
    private var supportsSessionLoad = false

    init(
        harnessKind: AgentHarnessKind,
        command: [String]? = nil,
        transport: any ProcessTransport = LocalProcessTransport()
    ) {
        self.harnessKind = harnessKind
        if let command, !command.isEmpty {
            commandOverride = command
        } else if case let .acp(_, cmd) = harnessKind {
            commandOverride = cmd
        } else if let defaultBinary = harnessKind.defaultBinaryName {
            commandOverride = [defaultBinary, "acp"]
        } else {
            commandOverride = []
        }
        client = JSONRPCStdioClient(transport: transport)
        let pair = AsyncStream<AgentNormalizedEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: AgentAdapterStartConfig) async throws {
        workingDirectory = configuration.workingDirectory

        let binaryName = configuration.customBinaryPath ?? commandOverride.first ?? ""
        guard !binaryName.isEmpty else {
            throw AgentAdapterError.binaryNotFound(harnessKind.displayName)
        }
        guard let executablePath = CLIPathResolver.resolve(binaryName) else {
            throw AgentAdapterError.binaryNotFound(binaryName)
        }
        let args = configuration.customArguments.isEmpty
            ? Array(commandOverride.dropFirst())
            : configuration.customArguments

        let env = CLIPathResolver.childEnvironment(overrides: configuration.environmentOverrides)
        try client.start(
            executablePath: executablePath,
            arguments: args,
            workingDirectory: configuration.workingDirectory,
            environment: env
        )

        startIncomingLoop()

        let initResult = try await client.sendRequest(
            method: "initialize",
            params: ACPProtocolCodec.initializeParams()
        )
        let caps = initResult["agentCapabilities"]
        supportsSessionLoad = caps?["loadSession"]?.boolValue
            ?? caps?["load_session"]?.boolValue
            ?? false
        let supportsResume = caps?["sessionCapabilities"]?["resume"] != nil
            || caps?["session_capabilities"]?["resume"] != nil

        if let resumeID = configuration.externalSessionID, !resumeID.isEmpty, supportsSessionLoad || supportsResume {
            let method = supportsSessionLoad ? "session/load" : "session/resume"
            _ = try await client.sendRequest(
                method: method,
                params: ACPProtocolCodec.loadSessionParams(sessionID: resumeID, workingDirectory: configuration.workingDirectory)
            )
            activeSessionID = resumeID
        } else {
            let newResult = try await client.sendRequest(
                method: "session/new",
                params: ACPProtocolCodec.newSessionParams(workingDirectory: configuration.workingDirectory)
            )
            guard let sessionID = newResult["sessionId"]?.stringValue, !sessionID.isEmpty else {
                throw AgentAdapterError.protocolHandshakeFailed("Missing sessionId in session/new response")
            }
            activeSessionID = sessionID
            emitSessionMetadata(from: newResult, sessionID: sessionID)
        }

        if let sessionID = activeSessionID {
            continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
                externalSessionID: sessionID,
                connectionMode: .nativeProtocol
            )))
        }
        continuation.yield(.runStateChanged(.idle))
    }

    func sendPrompt(_ text: String, attachments: [AgentAttachment]) async throws {
        guard let sessionID = activeSessionID else {
            throw AgentAdapterError.sessionNotStarted
        }
        let turnID = UUID().uuidString
        activeTurnID = turnID
        continuation.yield(.turnStarted(AgentTurnStartPayload(
            turnID: turnID,
            userText: text,
            attachments: attachments
        )))

        do {
            let result = try await client.sendRequest(
                method: "session/prompt",
                params: ACPProtocolCodec.promptParams(sessionID: sessionID, text: text, attachments: attachments)
            )
            let stopReason = result["stopReason"]?.stringValue
            let usage = parseACPUsage(result["usage"])
            let errorMessage: String? = (stopReason == "refusal" || stopReason == "error") ? "Turn ended: \(stopReason ?? "error")" : nil
            continuation.yield(.turnCompleted(AgentTurnCompletionPayload(
                turnID: turnID,
                usage: usage,
                errorMessage: errorMessage
            )))
            activeTurnID = nil
        } catch {
            continuation.yield(.turnCompleted(AgentTurnCompletionPayload(
                turnID: turnID,
                errorMessage: EnglishErrorText.describe(error)
            )))
            activeTurnID = nil
            throw error
        }
    }

    func interrupt() async throws {
        guard let sessionID = activeSessionID else { return }
        try? client.sendNotification(method: "session/cancel", params: .object(["sessionId": .string(sessionID)]))
    }

    func respond(to response: AgentPromptResponse) async throws {
        switch response {
        case let .permissionDecision(promptID, optionID):
            guard let requestID = pendingPermissionRequests.removeValue(forKey: promptID) else { return }
            try client.sendResponse(id: requestID, result: ACPProtocolCodec.permissionOutcome(optionID: optionID))
            continuation.yield(.pendingPromptChanged(nil))

        case let .dismissed(promptID):
            guard let requestID = pendingPermissionRequests.removeValue(forKey: promptID) else { return }
            try client.sendResponse(id: requestID, result: ACPProtocolCodec.permissionOutcome(optionID: nil))
            continuation.yield(.pendingPromptChanged(nil))

        case .questionAnswers:
            continuation.yield(.pendingPromptChanged(nil))
        }
    }

    func setModel(_ modelID: String) async throws {
        guard let sessionID = activeSessionID else { return }
        _ = try? await client.sendRequest(
            method: "session/set_model",
            params: .object([
                "sessionId": .string(sessionID),
                "modelId": .string(modelID),
            ])
        )
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(modelName: modelID)))
    }

    func stop() async {
        incomingTask?.cancel()
        incomingTask = nil
        pendingPermissionRequests.removeAll()
        client.stop()
        continuation.finish()
    }

    // MARK: - Private helpers

    private func startIncomingLoop() {
        incomingTask?.cancel()
        incomingTask = Task { [weak self] in
            guard let self else { return }
            for await message in client.incomingMessages {
                handleIncomingMessage(message)
            }
        }
    }

    private func handleIncomingMessage(_ message: JSONRPCIncomingMessage) {
        switch message {
        case let .notification(method, params):
            if method == "session/update" {
                let normalized = ACPProtocolCodec.parseSessionUpdate(
                    params: params,
                    turnID: activeTurnID,
                    harnessKind: harnessKind
                )
                for event in normalized {
                    continuation.yield(event)
                }
            }

        case let .request(id, method, params):
            handleServerRequest(id: id, method: method, params: params)

        case .transportEnded:
            if let turnID = activeTurnID {
                continuation.yield(.turnCompleted(AgentTurnCompletionPayload(
                    turnID: turnID,
                    errorMessage: "ACP process exited"
                )))
                activeTurnID = nil
            }
            continuation.yield(.runStateChanged(.idle))
        }
    }

    private func handleServerRequest(id: JSONRPCRequestID, method: String, params: JSONValue?) {
        switch method {
        case "session/request_permission":
            let request = ACPProtocolCodec.parsePermissionRequest(id: id, params: params)
            pendingPermissionRequests[request.id] = id
            continuation.yield(.pendingPromptChanged(.permissionApproval(request)))

        case "fs/read_text_file":
            handleReadTextFile(id: id, params: params)

        case "fs/write_text_file":
            handleWriteTextFile(id: id, params: params)

        default:
            logger.debug("unsupported ACP server request: \(method, privacy: .public)")
            try? client.sendErrorResponse(id: id, code: -32601, message: "Method not supported by Hermit: \(method)")
        }
    }

    private func handleReadTextFile(id: JSONRPCRequestID, params: JSONValue?) {
        guard let rawPath = params?["path"]?.stringValue,
              let resolved = resolveWorkspaceSafePath(rawPath),
              let content = try? String(contentsOfFile: resolved, encoding: .utf8)
        else {
            try? client.sendErrorResponse(id: id, code: -32000, message: "Cannot read file")
            return
        }
        try? client.sendResponse(id: id, result: .object(["content": .string(content)]))
    }

    private func handleWriteTextFile(id: JSONRPCRequestID, params: JSONValue?) {
        guard let rawPath = params?["path"]?.stringValue,
              let content = params?["content"]?.stringValue,
              let resolved = resolveWorkspaceSafePath(rawPath)
        else {
            try? client.sendErrorResponse(id: id, code: -32000, message: "Cannot write file outside workspace")
            return
        }
        do {
            try content.write(toFile: resolved, atomically: true, encoding: .utf8)
            try client.sendResponse(id: id, result: .object([:]))
        } catch {
            try? client.sendErrorResponse(id: id, code: -32000, message: EnglishErrorText.describe(error))
        }
    }

    private func resolveWorkspaceSafePath(_ path: String) -> String? {
        let base = (workingDirectory as NSString).standardizingPath
        let expanded = (path as NSString).expandingTildeInPath
        let candidate = expanded.hasPrefix("/")
            ? (expanded as NSString).standardizingPath
            : ((base as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
        guard !base.isEmpty, candidate == base || candidate.hasPrefix(base + "/") else {
            return nil
        }
        return candidate
    }

    private func emitSessionMetadata(from result: JSONValue, sessionID: String) {
        var models: [AgentModelOption] = []
        if let rawModels = result["models"]?["availableModels"]?.arrayValue {
            models = rawModels.compactMap { entry in
                guard let id = entry["modelId"]?.stringValue ?? entry["id"]?.stringValue else { return nil }
                return AgentModelOption(
                    id: id,
                    displayName: entry["name"]?.stringValue ?? id,
                    isDefault: false
                )
            }
        }
        let currentModel = result["models"]?["currentModelId"]?.stringValue
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(
            externalSessionID: sessionID,
            modelName: currentModel,
            availableModels: models.isEmpty ? nil : models,
            connectionMode: .nativeProtocol
        )))
    }

    private func parseACPUsage(_ value: JSONValue?) -> AgentTokenUsage? {
        guard let value, value != .null else { return nil }
        let input = value["inputTokens"]?.intValue ?? value["input_tokens"]?.intValue ?? 0
        let output = value["outputTokens"]?.intValue ?? value["output_tokens"]?.intValue ?? 0
        let cached = value["cachedReadTokens"]?.intValue ?? value["cached_input_tokens"]?.intValue ?? 0
        let reasoning = value["thoughtTokens"]?.intValue ?? value["reasoningTokens"]?.intValue ?? 0
        guard input > 0 || output > 0 else { return nil }
        return AgentTokenUsage(
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cached,
            reasoningTokens: reasoning
        )
    }
}
