import Foundation

/// Execution status of an agent session displayed by the rich canvas.
enum CanvasRunState: Codable, Equatable {
    case idle
    case running
    case awaitingInput
    case error(String)

    private enum CodingKeys: String, CodingKey {
        case state
        case message
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let state = try container.decode(String.self, forKey: .state)
        switch state {
        case "running":
            self = .running
        case "awaitingInput":
            self = .awaitingInput
        case "error":
            let message = try container.decodeIfPresent(String.self, forKey: .message) ?? ""
            self = .error(message)
        default:
            self = .idle
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .idle:
            try container.encode("idle", forKey: .state)
        case .running:
            try container.encode("running", forKey: .state)
        case .awaitingInput:
            try container.encode("awaitingInput", forKey: .state)
        case let .error(message):
            try container.encode("error", forKey: .state)
            try container.encode(message, forKey: .message)
        }
    }
}

/// Complete read-only document state rendered inside `AgentCanvasWebView`.
struct CanvasDocumentSnapshot: Codable, Equatable {
    var sessionID: String
    var workingDirectory: String?
    var title: String?
    var harnessKind: String
    var runState: CanvasRunState
    var activeSubagentName: String?
    var turns: [CanvasTurn]
    var activePlan: [CanvasPlanStep]
    var recommendedSkills: [CanvasSkillBadge]
    var swarmSummary: CanvasSwarmSummary?

    init(
        sessionID: String,
        workingDirectory: String? = nil,
        title: String? = nil,
        harnessKind: String = "genericPTY",
        runState: CanvasRunState = .idle,
        activeSubagentName: String? = nil,
        turns: [CanvasTurn] = [],
        activePlan: [CanvasPlanStep] = [],
        recommendedSkills: [CanvasSkillBadge] = [],
        swarmSummary: CanvasSwarmSummary? = nil
    ) {
        self.sessionID = sessionID
        self.workingDirectory = workingDirectory
        self.title = title
        self.harnessKind = harnessKind
        self.runState = runState
        self.activeSubagentName = activeSubagentName
        self.turns = turns
        self.activePlan = activePlan
        self.recommendedSkills = recommendedSkills
        self.swarmSummary = swarmSummary
    }
}

/// Compact inline swarm status summary rendered at the top of the canvas.
struct CanvasSwarmSummary: Codable, Equatable {
    var title: String
    var goal: String?
    var activeWorkerCount: Int
    var totalWorkerCount: Int
    var members: [CanvasSwarmMemberChip]

    init(
        title: String,
        goal: String? = nil,
        activeWorkerCount: Int,
        totalWorkerCount: Int,
        members: [CanvasSwarmMemberChip] = []
    ) {
        self.title = title
        self.goal = goal
        self.activeWorkerCount = activeWorkerCount
        self.totalWorkerCount = totalWorkerCount
        self.members = members
    }
}

/// One swarm member chip inside `CanvasSwarmSummary`.
struct CanvasSwarmMemberChip: Codable, Equatable {
    var id: String
    var name: String
    var role: String?
    var modelName: String?
    var status: CanvasSubagentStatus

    init(
        id: String,
        name: String,
        role: String? = nil,
        modelName: String? = nil,
        status: CanvasSubagentStatus
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.modelName = modelName
        self.status = status
    }
}

/// Author role for a timeline turn.
enum CanvasTurnRole: String, Codable, Equatable {
    case user
    case assistant
    case system
}

/// One conversation turn containing an optional user prompt and assistant blocks.
struct CanvasTurn: Codable, Equatable {
    var id: String
    var role: CanvasTurnRole
    var userPrompt: String?
    var attachments: [CanvasAttachment]
    var blocks: [CanvasBlock]
    var timestamp: Date?
    var isStreaming: Bool
    var tokenUsage: CanvasTokenUsage?

    init(
        id: String,
        role: CanvasTurnRole = .assistant,
        userPrompt: String? = nil,
        attachments: [CanvasAttachment] = [],
        blocks: [CanvasBlock] = [],
        timestamp: Date? = nil,
        isStreaming: Bool = false,
        tokenUsage: CanvasTokenUsage? = nil
    ) {
        self.id = id
        self.role = role
        self.userPrompt = userPrompt
        self.attachments = attachments
        self.blocks = blocks
        self.timestamp = timestamp
        self.isStreaming = isStreaming
        self.tokenUsage = tokenUsage
    }
}

/// File or media attachment associated with a prompt.
struct CanvasAttachment: Codable, Equatable {
    var id: String
    var name: String
    var path: String?
    var mimeType: String?
    var kind: CanvasMediaKind

    init(
        id: String,
        name: String,
        path: String? = nil,
        mimeType: String? = nil,
        kind: CanvasMediaKind = .other
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.mimeType = mimeType
        self.kind = kind
    }
}

/// Token and cost metrics for one turn.
struct CanvasTokenUsage: Codable, Equatable {
    var inputTokens: Int?
    var outputTokens: Int?
    var cachedTokens: Int?
    var costUSD: Double?

    init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedTokens: Int? = nil,
        costUSD: Double? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.costUSD = costUSD
    }
}

/// One structured block inside a turn.
struct CanvasBlock: Codable, Equatable {
    var id: String
    var isStreaming: Bool
    var kind: CanvasBlockKind

    init(id: String, isStreaming: Bool = false, kind: CanvasBlockKind) {
        self.id = id
        self.isStreaming = isStreaming
        self.kind = kind
    }
}

/// Typed content payloads rendered by the canvas engine.
enum CanvasBlockKind: Codable, Equatable {
    case markdown(text: String)
    case thinking(text: String, summary: String?, durationSeconds: Double?, isComplete: Bool)
    case toolCall(CanvasToolCall)
    case diff(CanvasDiff)
    case subagentRef(CanvasSubagentRef)
    case planChecklist(title: String?, steps: [CanvasPlanStep])
    case mediaArtifact(CanvasMediaArtifact)
    case systemNotice(level: CanvasNoticeLevel, title: String?, message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case summary
        case durationSeconds
        case isComplete
        case toolCall
        case diff
        case subagentRef
        case title
        case steps
        case mediaArtifact
        case level
        case message
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "markdown":
            self = try .markdown(text: container.decode(String.self, forKey: .text))
        case "thinking":
            self = try .thinking(
                text: container.decode(String.self, forKey: .text),
                summary: container.decodeIfPresent(String.self, forKey: .summary),
                durationSeconds: container.decodeIfPresent(Double.self, forKey: .durationSeconds),
                isComplete: container.decodeIfPresent(Bool.self, forKey: .isComplete) ?? false
            )
        case "toolCall":
            self = try .toolCall(container.decode(CanvasToolCall.self, forKey: .toolCall))
        case "diff":
            self = try .diff(container.decode(CanvasDiff.self, forKey: .diff))
        case "subagentRef":
            self = try .subagentRef(container.decode(CanvasSubagentRef.self, forKey: .subagentRef))
        case "planChecklist":
            self = try .planChecklist(
                title: container.decodeIfPresent(String.self, forKey: .title),
                steps: container.decode([CanvasPlanStep].self, forKey: .steps)
            )
        case "mediaArtifact":
            self = try .mediaArtifact(container.decode(CanvasMediaArtifact.self, forKey: .mediaArtifact))
        case "systemNotice":
            self = try .systemNotice(
                level: container.decode(CanvasNoticeLevel.self, forKey: .level),
                title: container.decodeIfPresent(String.self, forKey: .title),
                message: container.decode(String.self, forKey: .message)
            )
        default:
            self = .markdown(text: "")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .markdown(text):
            try container.encode("markdown", forKey: .type)
            try container.encode(text, forKey: .text)
        case let .thinking(text, summary, durationSeconds, isComplete):
            try container.encode("thinking", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(summary, forKey: .summary)
            try container.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
            try container.encode(isComplete, forKey: .isComplete)
        case let .toolCall(call):
            try container.encode("toolCall", forKey: .type)
            try container.encode(call, forKey: .toolCall)
        case let .diff(diff):
            try container.encode("diff", forKey: .type)
            try container.encode(diff, forKey: .diff)
        case let .subagentRef(ref):
            try container.encode("subagentRef", forKey: .type)
            try container.encode(ref, forKey: .subagentRef)
        case let .planChecklist(title, steps):
            try container.encode("planChecklist", forKey: .type)
            try container.encodeIfPresent(title, forKey: .title)
            try container.encode(steps, forKey: .steps)
        case let .mediaArtifact(artifact):
            try container.encode("mediaArtifact", forKey: .type)
            try container.encode(artifact, forKey: .mediaArtifact)
        case let .systemNotice(level, title, message):
            try container.encode("systemNotice", forKey: .type)
            try container.encode(level, forKey: .level)
            try container.encodeIfPresent(title, forKey: .title)
            try container.encode(message, forKey: .message)
        }
    }
}

/// Grouping category for tool activity rows.
enum CanvasToolCategory: String, Codable, Equatable {
    case read
    case search
    case edit
    case command
    case web
    case mcp
    case other
}

/// Execution state for a tool invocation.
enum CanvasToolStatus: String, Codable, Equatable {
    case running
    case succeeded
    case failed
}

/// Structured tool invocation displayed in collapsible activity groups.
struct CanvasToolCall: Codable, Equatable {
    var id: String
    var name: String
    var category: CanvasToolCategory
    var summary: String
    var input: String?
    var output: String?
    var status: CanvasToolStatus
    var durationSeconds: Double?
    var exitCode: Int?
    var filePath: String?
    var filePaths: [String]
    var diff: String?

    init(
        id: String,
        name: String,
        category: CanvasToolCategory = .other,
        summary: String,
        input: String? = nil,
        output: String? = nil,
        status: CanvasToolStatus = .running,
        durationSeconds: Double? = nil,
        exitCode: Int? = nil,
        filePath: String? = nil,
        filePaths: [String] = [],
        diff: String? = nil
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.summary = summary
        self.input = input
        self.output = output
        self.status = status
        self.durationSeconds = durationSeconds
        self.exitCode = exitCode
        self.filePath = filePath
        self.filePaths = filePaths
        self.diff = diff
    }
}

/// Unified diff block with file metadata for clickable navigation.
struct CanvasDiff: Codable, Equatable {
    var filePath: String
    var unifiedDiff: String
    var additions: Int
    var deletions: Int
    var language: String?
    var changeKind: String?

    init(
        filePath: String,
        unifiedDiff: String,
        additions: Int = 0,
        deletions: Int = 0,
        language: String? = nil,
        changeKind: String? = nil
    ) {
        self.filePath = filePath
        self.unifiedDiff = unifiedDiff
        self.additions = additions
        self.deletions = deletions
        self.language = language
        self.changeKind = changeKind
    }
}

/// Live lifecycle status of a subagent or swarm worker.
enum CanvasSubagentStatus: String, Codable, Equatable {
    case running
    case waiting
    case done
    case failed
}

/// Inline card linking to a subagent or swarm worker transcript.
struct CanvasSubagentRef: Codable, Equatable {
    var id: String
    var name: String
    var role: String?
    var harnessKind: String
    var modelName: String?
    var status: CanvasSubagentStatus
    var currentActivity: String?
    var stepCount: Int?

    init(
        id: String,
        name: String,
        role: String? = nil,
        harnessKind: String = "genericPTY",
        modelName: String? = nil,
        status: CanvasSubagentStatus = .running,
        currentActivity: String? = nil,
        stepCount: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.harnessKind = harnessKind
        self.modelName = modelName
        self.status = status
        self.currentActivity = currentActivity
        self.stepCount = stepCount
    }
}

/// Status of one checklist step in an active plan.
enum CanvasPlanStepStatus: String, Codable, Equatable {
    case pending
    case inProgress
    case done
    case skipped
    case failed
}

/// One step inside a plan checklist block.
struct CanvasPlanStep: Codable, Equatable {
    var id: String
    var title: String
    var status: CanvasPlanStepStatus
}

/// Media classification used for native inline rendering.
enum CanvasMediaKind: String, Codable, Equatable {
    case image
    case video
    case audio
    case pdf
    case html
    case document
    case other
}

/// Explicit media artifact emitted by an agent turn.
struct CanvasMediaArtifact: Codable, Equatable {
    var path: String?
    var url: String?
    var title: String?
    var mimeType: String?
    var kind: CanvasMediaKind
    var summary: String?

    init(
        path: String? = nil,
        url: String? = nil,
        title: String? = nil,
        mimeType: String? = nil,
        kind: CanvasMediaKind,
        summary: String? = nil
    ) {
        self.path = path
        self.url = url
        self.title = title
        self.mimeType = mimeType
        self.kind = kind
        self.summary = summary
    }
}

/// Severity level for a system notice callout.
enum CanvasNoticeLevel: String, Codable, Equatable {
    case info
    case tip
    case warning
    case error
}

/// Skill or slash-command badge rendered inline.
struct CanvasSkillBadge: Codable, Equatable {
    var name: String
    var description: String?
    var source: String?
    var isRecommended: Bool

    init(
        name: String,
        description: String? = nil,
        source: String? = nil,
        isRecommended: Bool = false
    ) {
        self.name = name
        self.description = description
        self.source = source
        self.isRecommended = isRecommended
    }
}

/// Incremental update payload sent to JS when only one active block changed.
struct CanvasBlockPatch: Codable, Equatable {
    var turnID: String
    var block: CanvasBlock
    var runState: CanvasRunState
    var turnIsStreaming: Bool
    var appendIfMissing: Bool
    var tokenUsage: CanvasTokenUsage?

    init(
        turnID: String,
        block: CanvasBlock,
        runState: CanvasRunState = .running,
        turnIsStreaming: Bool = true,
        appendIfMissing: Bool = false,
        tokenUsage: CanvasTokenUsage? = nil
    ) {
        self.turnID = turnID
        self.block = block
        self.runState = runState
        self.turnIsStreaming = turnIsStreaming
        self.appendIfMissing = appendIfMissing
        self.tokenUsage = tokenUsage
    }
}

/// Events sent from the web canvas to Swift over `WKScriptMessageHandler`.
enum CanvasEvent: Equatable {
    case ready
    case openLink(url: String?, filePath: String?, line: Int?, column: Int?)
    case inspectSubagent(id: String)
    case copyText(text: String)
    case openQuickLook(path: String)
    case promptAction(promptID: String, decision: String)
    case toggleRawPTY
    case invokeSkill(name: String)
    case scrollStateChanged(isAtBottom: Bool)
    case findResults(count: Int, activeIndex: Int)
}

/// JSON coding and decoding helpers for the Swift-to-JS bridge.
enum CanvasBridgeCodec {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func encodeJSONString(_ value: some Encodable) throws -> String {
        let data = try makeEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    /// Parses a `WKScriptMessage.body` dictionary into a typed `CanvasEvent`.
    static func decodeEvent(from body: Any) -> CanvasEvent? {
        guard let dict = body as? [String: Any],
              let type = dict["type"] as? String
        else { return nil }

        switch type {
        case "ready":
            return .ready
        case "openLink":
            let url = dict["url"] as? String
            let filePath = dict["filePath"] as? String
            let line = Self.intValue(dict["line"])
            let column = Self.intValue(dict["column"])
            guard url != nil || filePath != nil else { return nil }
            return .openLink(url: url, filePath: filePath, line: line, column: column)
        case "inspectSubagent":
            guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
            return .inspectSubagent(id: id)
        case "copyText":
            guard let text = dict["text"] as? String else { return nil }
            return .copyText(text: text)
        case "openQuickLook":
            guard let path = dict["path"] as? String, !path.isEmpty else { return nil }
            return .openQuickLook(path: path)
        case "promptAction":
            guard let promptID = dict["promptId"] as? String,
                  let decision = dict["decision"] as? String,
                  !promptID.isEmpty
            else { return nil }
            return .promptAction(promptID: promptID, decision: decision)
        case "toggleRawPTY":
            return .toggleRawPTY
        case "invokeSkill":
            guard let name = dict["name"] as? String, !name.isEmpty else { return nil }
            return .invokeSkill(name: name)
        case "scrollStateChanged":
            guard let isAtBottom = dict["isAtBottom"] as? Bool else { return nil }
            return .scrollStateChanged(isAtBottom: isAtBottom)
        case "findResults":
            let count = Self.intValue(dict["count"]) ?? 0
            let activeIndex = Self.intValue(dict["activeIndex"]) ?? -1
            return .findResults(count: max(0, count), activeIndex: activeIndex)
        default:
            return nil
        }
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let value = raw as? Int {
            return value
        }
        if let value = raw as? NSNumber {
            return value.intValue
        }
        if let value = raw as? String {
            return Int(value)
        }
        return nil
    }
}

/// Detects when a snapshot update can be sent as a single incremental block patch.
enum CanvasSnapshotDiff {
    /// Returns a single block patch when only the last block of the last turn
    /// changed or arrived, so the web view can patch that DOM node without
    /// rebuilding the document.
    static func streamingPatch(
        from previous: CanvasDocumentSnapshot?,
        to next: CanvasDocumentSnapshot
    ) -> CanvasBlockPatch? {
        guard let previous,
              previous.sessionID == next.sessionID,
              previous.workingDirectory == next.workingDirectory,
              previous.title == next.title,
              previous.harnessKind == next.harnessKind,
              previous.activeSubagentName == next.activeSubagentName,
              previous.activePlan == next.activePlan,
              previous.recommendedSkills == next.recommendedSkills,
              previous.swarmSummary == next.swarmSummary,
              !previous.turns.isEmpty,
              previous.turns.count == next.turns.count
        else { return nil }

        let lastTurnIndex = next.turns.count - 1
        for index in 0 ..< lastTurnIndex where previous.turns[index] != next.turns[index] {
            return nil
        }

        let prevTurn = previous.turns[lastTurnIndex]
        let nextTurn = next.turns[lastTurnIndex]
        guard prevTurn.id == nextTurn.id,
              prevTurn.role == nextTurn.role,
              prevTurn.userPrompt == nextTurn.userPrompt,
              prevTurn.attachments == nextTurn.attachments,
              !nextTurn.blocks.isEmpty
        else { return nil }

        // Case 1: Same block count and only the final block's payload updated (with optional tokenUsage update).
        if prevTurn.blocks.count == nextTurn.blocks.count {
            let lastBlockIndex = nextTurn.blocks.count - 1
            for index in 0 ..< lastBlockIndex where prevTurn.blocks[index] != nextTurn.blocks[index] {
                return nil
            }
            let prevBlock = prevTurn.blocks[lastBlockIndex]
            let nextBlock = nextTurn.blocks[lastBlockIndex]
            guard prevBlock.id == nextBlock.id else { return nil }
            // Avoid incremental patching across tool-call grouping boundaries when a tool call changes status/category.
            if case .toolCall = prevBlock.kind, case .toolCall = nextBlock.kind {
                return nil
            }
            return CanvasBlockPatch(
                turnID: nextTurn.id,
                block: nextBlock,
                runState: next.runState,
                turnIsStreaming: nextTurn.isStreaming,
                appendIfMissing: false,
                tokenUsage: nextTurn.tokenUsage
            )
        }

        // Case 2: Exactly one new non-tool block appended to the last turn.
        if nextTurn.blocks.count == prevTurn.blocks.count + 1 {
            for index in 0 ..< prevTurn.blocks.count where prevTurn.blocks[index] != nextTurn.blocks[index] {
                return nil
            }
            let added = nextTurn.blocks[nextTurn.blocks.count - 1]
            if case .toolCall = added.kind {
                return nil
            }
            return CanvasBlockPatch(
                turnID: nextTurn.id,
                block: added,
                runState: next.runState,
                turnIsStreaming: nextTurn.isStreaming,
                appendIfMissing: true,
                tokenUsage: nextTurn.tokenUsage
            )
        }

        return nil
    }
}
