import Foundation

/// Capabilities advertised by an `AgentAdapter` implementation.
struct AgentAdapterCapabilities: OptionSet, Hashable {
    let rawValue: Int

    static let sendPrompt = AgentAdapterCapabilities(rawValue: 1 << 0)
    static let interrupt = AgentAdapterCapabilities(rawValue: 1 << 1)
    static let changeModel = AgentAdapterCapabilities(rawValue: 1 << 2)
    static let changeEffort = AgentAdapterCapabilities(rawValue: 1 << 3)
    static let changeApprovalPolicy = AgentAdapterCapabilities(rawValue: 1 << 4)
    static let structuredPrompts = AgentAdapterCapabilities(rawValue: 1 << 5)
    static let resumeSession = AgentAdapterCapabilities(rawValue: 1 << 6)
    static let subagents = AgentAdapterCapabilities(rawValue: 1 << 7)
    static let swarm = AgentAdapterCapabilities(rawValue: 1 << 8)

    static let fullNative: AgentAdapterCapabilities = [
        .sendPrompt,
        .interrupt,
        .changeModel,
        .changeEffort,
        .changeApprovalPolicy,
        .structuredPrompts,
        .resumeSession,
        .subagents,
        .swarm,
    ]

    static let companionLive: AgentAdapterCapabilities = [
        .sendPrompt,
        .interrupt,
        .subagents,
        .swarm,
    ]
}

/// Start parameters passed to an adapter when launching or attaching a session.
struct AgentAdapterStartConfig {
    var workingDirectory: String
    var externalSessionID: String?
    var transcriptPath: String?
    var modelName: String?
    var reasoningEffort: AgentReasoningEffort?
    var approvalPolicy: AgentApprovalPolicy
    var customBinaryPath: String?
    var customArguments: [String]
    var environmentOverrides: [String: String]
    /// Launch timestamp of the attached foreground CLI process in Companion Mode.
    /// Prevents auto-attaching to an older session running in another window.
    var processStartDate: Date?

    init(
        workingDirectory: String,
        externalSessionID: String? = nil,
        transcriptPath: String? = nil,
        modelName: String? = nil,
        reasoningEffort: AgentReasoningEffort? = nil,
        approvalPolicy: AgentApprovalPolicy = .onRequest,
        customBinaryPath: String? = nil,
        customArguments: [String] = [],
        environmentOverrides: [String: String] = [:],
        processStartDate: Date? = nil
    ) {
        self.workingDirectory = workingDirectory
        self.externalSessionID = externalSessionID
        self.transcriptPath = transcriptPath
        self.modelName = modelName
        self.reasoningEffort = reasoningEffort
        self.approvalPolicy = approvalPolicy
        self.customBinaryPath = customBinaryPath
        self.customArguments = customArguments
        self.environmentOverrides = environmentOverrides
        self.processStartDate = processStartDate
    }
}

/// Partial session metadata emitted by an adapter as the harness reports capabilities and IDs.
struct AgentSessionMetadataUpdate: Hashable {
    var externalSessionID: String?
    var transcriptPath: String?
    var title: String?
    var modelName: String?
    var availableModels: [AgentModelOption]?
    var reasoningEffort: AgentReasoningEffort?
    var approvalPolicy: AgentApprovalPolicy?
    var connectionMode: AgentConnectionMode?
    var slashCommands: [AgentSlashCommand]?

    init(
        externalSessionID: String? = nil,
        transcriptPath: String? = nil,
        title: String? = nil,
        modelName: String? = nil,
        availableModels: [AgentModelOption]? = nil,
        reasoningEffort: AgentReasoningEffort? = nil,
        approvalPolicy: AgentApprovalPolicy? = nil,
        connectionMode: AgentConnectionMode? = nil,
        slashCommands: [AgentSlashCommand]? = nil
    ) {
        self.externalSessionID = externalSessionID
        self.transcriptPath = transcriptPath
        self.title = title
        self.modelName = modelName
        self.availableModels = availableModels
        self.reasoningEffort = reasoningEffort
        self.approvalPolicy = approvalPolicy
        self.connectionMode = connectionMode
        self.slashCommands = slashCommands
    }
}

/// Payload for starting a normalized turn.
struct AgentTurnStartPayload: Hashable {
    var turnID: String
    var userText: String
    var attachments: [AgentAttachment]
    var timestamp: Date
    var isStreaming: Bool

    init(
        turnID: String = UUID().uuidString,
        userText: String,
        attachments: [AgentAttachment] = [],
        timestamp: Date = Date(),
        isStreaming: Bool = true
    ) {
        self.turnID = turnID
        self.userText = userText
        self.attachments = attachments
        self.timestamp = timestamp
        self.isStreaming = isStreaming
    }
}

/// Payload for an incremental text delta on a Markdown block.
struct AgentTextDeltaPayload: Hashable {
    var turnID: String?
    var blockID: String?
    var delta: String
    var timestamp: Date

    init(turnID: String? = nil, blockID: String? = nil, delta: String, timestamp: Date = Date()) {
        self.turnID = turnID
        self.blockID = blockID
        self.delta = delta
        self.timestamp = timestamp
    }
}

/// Payload for a completed Markdown block.
struct AgentTextBlockPayload: Hashable {
    var turnID: String?
    var blockID: String
    var text: String
    var timestamp: Date

    init(turnID: String? = nil, blockID: String, text: String, timestamp: Date = Date()) {
        self.turnID = turnID
        self.blockID = blockID
        self.text = text
        self.timestamp = timestamp
    }
}

/// Payload for an incremental thinking or reasoning delta.
struct AgentThinkingDeltaPayload: Hashable {
    var turnID: String?
    var blockID: String?
    var delta: String
    var summary: String?
    var durationSeconds: Double?
    var timestamp: Date

    init(
        turnID: String? = nil,
        blockID: String? = nil,
        delta: String,
        summary: String? = nil,
        durationSeconds: Double? = nil,
        timestamp: Date = Date()
    ) {
        self.turnID = turnID
        self.blockID = blockID
        self.delta = delta
        self.summary = summary
        self.durationSeconds = durationSeconds
        self.timestamp = timestamp
    }
}

/// Payload for finishing a thinking block.
struct AgentThinkingCompletedPayload: Hashable {
    var turnID: String?
    var blockID: String
    var text: String?
    var summary: String?
    var durationSeconds: Double?
    var timestamp: Date

    init(
        turnID: String? = nil,
        blockID: String,
        text: String? = nil,
        summary: String? = nil,
        durationSeconds: Double? = nil,
        timestamp: Date = Date()
    ) {
        self.turnID = turnID
        self.blockID = blockID
        self.text = text
        self.summary = summary
        self.durationSeconds = durationSeconds
        self.timestamp = timestamp
    }
}

/// Payload for inserting or updating a subagent node.
struct AgentSubagentUpdatePayload: Hashable {
    var turnID: String?
    var summary: AgentSubagentSummary
    var addTimelineCard: Bool
    var timestamp: Date

    init(
        turnID: String? = nil,
        summary: AgentSubagentSummary,
        addTimelineCard: Bool = true,
        timestamp: Date = Date()
    ) {
        self.turnID = turnID
        self.summary = summary
        self.addTimelineCard = addTimelineCard
        self.timestamp = timestamp
    }
}

/// Payload for finishing a turn.
struct AgentTurnCompletionPayload: Hashable {
    var turnID: String?
    var usage: AgentTokenUsage?
    var errorMessage: String?
    var timestamp: Date

    init(
        turnID: String? = nil,
        usage: AgentTokenUsage? = nil,
        errorMessage: String? = nil,
        timestamp: Date = Date()
    ) {
        self.turnID = turnID
        self.usage = usage
        self.errorMessage = errorMessage
        self.timestamp = timestamp
    }
}

/// Canonical event stream produced by every harness adapter and consumed by `AgentSessionState`.
enum AgentNormalizedEvent {
    case sessionMetadata(AgentSessionMetadataUpdate)
    case turnStarted(AgentTurnStartPayload)
    case markdownDelta(AgentTextDeltaPayload)
    case markdownCompleted(AgentTextBlockPayload)
    case thinkingDelta(AgentThinkingDeltaPayload)
    case thinkingCompleted(AgentThinkingCompletedPayload)
    case toolCallUpdated(turnID: String?, toolCall: AgentToolCall, timestamp: Date)
    case diffRecorded(turnID: String?, diff: AgentFileDiff, timestamp: Date)
    case subagentUpdated(AgentSubagentUpdatePayload)
    case swarmUpdated(AgentSwarmState)
    case planUpdated(turnID: String?, checklist: AgentPlanChecklist, timestamp: Date)
    case mediaArtifactAdded(turnID: String?, artifact: AgentMediaArtifact, timestamp: Date)
    case systemNotice(turnID: String?, notice: AgentSystemNotice, timestamp: Date)
    case pendingPromptChanged(AgentPendingPrompt?)
    case tokenUsageRecorded(turnID: String?, usage: AgentTokenUsage)
    case totalTokenUsageUpdated(turnID: String?, turnUsage: AgentTokenUsage?, sessionTotal: AgentTokenUsage)
    case turnCompleted(AgentTurnCompletionPayload)
    case runStateChanged(AgentRunState)
    case batch([AgentNormalizedEvent])
}

/// Errors thrown by harness adapters, always carrying English descriptions for logs.
enum AgentAdapterError: EnglishDescribedError, Equatable {
    case binaryNotFound(String)
    case processStartFailed(String)
    case protocolHandshakeFailed(String)
    case transportClosed
    case invalidResponse(String)
    case unsupportedOperation(String)
    case sessionNotStarted

    var englishDescription: String {
        switch self {
        case let .binaryNotFound(name):
            "Executable not found for \(name)"
        case let .processStartFailed(detail):
            "Could not start harness process: \(detail)"
        case let .protocolHandshakeFailed(detail):
            "Harness protocol handshake failed: \(detail)"
        case .transportClosed:
            "Harness transport closed unexpectedly"
        case let .invalidResponse(detail):
            "Invalid harness response: \(detail)"
        case let .unsupportedOperation(operation):
            "Operation is not supported in this connection mode: \(operation)"
        case .sessionNotStarted:
            "Agent session is not started"
        }
    }
}

/// Common interface implemented by Codex, Claude Code, Antigravity, Generic ACP, and PTY Fallback adapters.
@MainActor
protocol AgentAdapter: AnyObject {
    var harnessKind: AgentHarnessKind { get }
    var connectionMode: AgentConnectionMode { get }
    var capabilities: AgentAdapterCapabilities { get }
    var events: AsyncStream<AgentNormalizedEvent> { get }

    func start(configuration: AgentAdapterStartConfig) async throws
    func sendPrompt(_ text: String, attachments: [AgentAttachment]) async throws
    func interrupt() async throws
    func respond(to response: AgentPromptResponse) async throws
    func setModel(_ modelID: String) async throws
    func setReasoningEffort(_ effort: AgentReasoningEffort) async throws
    func setApprovalPolicy(_ policy: AgentApprovalPolicy) async throws
    func stop() async
}

extension AgentAdapter {
    func setModel(_: String) async throws {
        throw AgentAdapterError.unsupportedOperation("setModel")
    }

    func setReasoningEffort(_: AgentReasoningEffort) async throws {
        throw AgentAdapterError.unsupportedOperation("setReasoningEffort")
    }

    func setApprovalPolicy(_: AgentApprovalPolicy) async throws {
        throw AgentAdapterError.unsupportedOperation("setApprovalPolicy")
    }
}
