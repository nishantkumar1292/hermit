import Foundation

/// A single conversational exchange: one user prompt and its assistant output blocks.
struct AgentTurn: Identifiable, Codable, Hashable {
    var id: String
    var userText: String
    var userAttachments: [AgentAttachment]
    var blocks: [AgentBlock]
    var startedAt: Date
    var completedAt: Date?
    var isStreaming: Bool
    var tokenUsage: AgentTokenUsage?

    init(
        id: String = UUID().uuidString,
        userText: String = "",
        userAttachments: [AgentAttachment] = [],
        blocks: [AgentBlock] = [],
        startedAt: Date = Date(),
        completedAt: Date? = nil,
        isStreaming: Bool = false,
        tokenUsage: AgentTokenUsage? = nil
    ) {
        self.id = id
        self.userText = userText
        self.userAttachments = userAttachments
        self.blocks = blocks
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.isStreaming = isStreaming
        self.tokenUsage = tokenUsage
    }
}

/// One structured block inside a turn timeline.
struct AgentBlock: Identifiable, Codable, Hashable {
    var id: String
    var isStreaming: Bool
    var createdAt: Date
    var updatedAt: Date
    var content: AgentBlockContent

    init(
        id: String = UUID().uuidString,
        isStreaming: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        content: AgentBlockContent
    ) {
        self.id = id
        self.isStreaming = isStreaming
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.content = content
    }
}

/// Payload variants for an `AgentBlock`.
enum AgentBlockContent: Codable, Hashable {
    case markdown(String)
    case thinking(AgentThinkingBlock)
    case toolCall(AgentToolCall)
    case diff(AgentFileDiff)
    case subagentRef(AgentSubagentRef)
    case planChecklist(AgentPlanChecklist)
    case mediaArtifact(AgentMediaArtifact)
    case systemNotice(AgentSystemNotice)
}

/// Model reasoning or thinking stream block.
struct AgentThinkingBlock: Codable, Hashable {
    var text: String
    var summary: String?
    var durationSeconds: Double?
    var isComplete: Bool

    init(
        text: String,
        summary: String? = nil,
        durationSeconds: Double? = nil,
        isComplete: Bool = false
    ) {
        self.text = text
        self.summary = summary
        self.durationSeconds = durationSeconds
        self.isComplete = isComplete
    }
}

/// Broad grouping for tool calls so the canvas can collapse consecutive reads and searches.
enum AgentToolCategory: String, Codable, Hashable {
    case read
    case search
    case edit
    case command
    case web
    case mcp
    case subagent
    case other

    /// Infers a canonical category from a harness tool name.
    static func infer(fromToolName name: String) -> AgentToolCategory {
        let lower = name.lowercased()
        if lower.contains("subagent") || lower == "agent" || lower == "task" || lower == "swarm" || lower.contains("spawn") {
            return .subagent
        }
        if lower.contains("read") || lower.contains("view_file") || lower.contains("cat") || lower.contains("list_dir") {
            return .read
        }
        if lower.contains("grep") || lower.contains("glob") || lower.contains("search") || lower.contains("find") {
            if lower.contains("web") {
                return .web
            }
            return .search
        }
        if lower.contains("edit") || lower.contains("write") || lower.contains("patch") || lower.contains("replace") {
            return .edit
        }
        if lower.contains("bash") || lower.contains("shell") || lower.contains("exec") || lower.contains("command") || lower == "terminal" {
            return .command
        }
        if lower.contains("web") || lower.contains("fetch") || lower.contains("url") || lower.contains("browser") {
            return .web
        }
        if lower.hasPrefix("mcp__") || lower.contains("mcp_") || lower.contains("resource") {
            return .mcp
        }
        return .other
    }
}

/// Execution state of a single tool invocation.
enum AgentWorkStatus: String, Codable, Hashable {
    case running
    case succeeded
    case failed
    case awaitingApproval
}

/// A tool invocation and its output summary.
struct AgentToolCall: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var category: AgentToolCategory
    var summary: String
    var inputPreview: String?
    var outputPreview: String?
    var status: AgentWorkStatus
    var durationSeconds: Double?
    var exitCode: Int?
    var filePaths: [String]
    var diff: String?

    init(
        id: String = UUID().uuidString,
        name: String,
        category: AgentToolCategory? = nil,
        summary: String,
        inputPreview: String? = nil,
        outputPreview: String? = nil,
        status: AgentWorkStatus = .running,
        durationSeconds: Double? = nil,
        exitCode: Int? = nil,
        filePaths: [String] = [],
        diff: String? = nil
    ) {
        self.id = id
        self.name = name
        self.category = category ?? AgentToolCategory.infer(fromToolName: name)
        self.summary = summary
        self.inputPreview = inputPreview
        self.outputPreview = outputPreview
        self.status = status
        self.durationSeconds = durationSeconds
        self.exitCode = exitCode
        self.filePaths = filePaths
        self.diff = diff
    }
}

/// Type of modification made to a workspace file.
enum AgentFileChangeKind: String, Codable, Hashable {
    case added
    case modified
    case deleted
    case renamed
}

/// A unified file diff emitted during a turn.
struct AgentFileDiff: Identifiable, Codable, Hashable {
    var id: String
    var path: String
    var changeKind: AgentFileChangeKind
    var unifiedDiff: String
    var additions: Int
    var deletions: Int
    var language: String?

    init(
        id: String = UUID().uuidString,
        path: String,
        changeKind: AgentFileChangeKind = .modified,
        unifiedDiff: String,
        additions: Int? = nil,
        deletions: Int? = nil,
        language: String? = nil
    ) {
        self.id = id
        self.path = path
        self.changeKind = changeKind
        self.unifiedDiff = unifiedDiff
        let counts = Self.countDiffLines(unifiedDiff)
        self.additions = additions ?? counts.additions
        self.deletions = deletions ?? counts.deletions
        self.language = language ?? Self.inferLanguage(fromPath: path)
    }

    /// Counts added and deleted lines in a unified diff string.
    static func countDiffLines(_ diff: String) -> (additions: Int, deletions: Int) {
        var additions = 0
        var deletions = 0
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+"), !line.hasPrefix("+++") {
                additions += 1
            } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                deletions += 1
            }
        }
        return (additions, deletions)
    }

    /// Maps a file extension to a syntax highlight language token.
    static func inferLanguage(fromPath path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        switch ext {
        case "swift": return "swift"
        case "ts",
             "tsx": return "typescript"
        case "js",
             "jsx",
             "mjs",
             "cjs": return "javascript"
        case "py": return "python"
        case "rs": return "rust"
        case "go": return "go"
        case "zig": return "zig"
        case "json",
             "jsonl": return "json"
        case "yml",
             "yaml": return "yaml"
        case "md",
             "markdown": return "markdown"
        case "html",
             "htm": return "html"
        case "css": return "css"
        case "sh",
             "zsh",
             "bash": return "bash"
        case "c",
             "h": return "c"
        case "cc",
             "cpp",
             "hpp",
             "mm": return "cpp"
        default: return ext
        }
    }
}

/// Inline reference to a subagent or Swarm worker rendered inside the parent timeline.
struct AgentSubagentRef: Identifiable, Codable, Hashable {
    var id: String { subagentID }
    var subagentID: String
    var name: String
    var role: String?
    var modelName: String?
    var harnessKind: AgentHarnessKind
    var status: AgentSubagentStatus
    var currentActivity: String?
    var stepCount: Int?
    var conversationID: String?

    init(
        subagentID: String,
        name: String,
        role: String? = nil,
        modelName: String? = nil,
        harnessKind: AgentHarnessKind,
        status: AgentSubagentStatus = .running,
        currentActivity: String? = nil,
        stepCount: Int? = nil,
        conversationID: String? = nil
    ) {
        self.subagentID = subagentID
        self.name = name
        self.role = role
        self.modelName = modelName
        self.harnessKind = harnessKind
        self.status = status
        self.currentActivity = currentActivity
        self.stepCount = stepCount
        self.conversationID = conversationID
    }
}

/// One task step inside an agent plan checklist.
struct AgentPlanItem: Identifiable, Codable, Hashable {
    enum Status: String, Codable, Hashable {
        case pending
        case inProgress
        case done
        case skipped
        case failed
    }

    var id: String
    var title: String
    var status: Status

    init(id: String = UUID().uuidString, title: String, status: Status = .pending) {
        self.id = id
        self.title = title
        self.status = status
    }
}

/// Checklist block displaying an agent's live plan progress.
struct AgentPlanChecklist: Codable, Hashable {
    var title: String?
    var items: [AgentPlanItem]

    init(title: String? = nil, items: [AgentPlanItem]) {
        self.title = title
        self.items = items
    }
}

/// Rich file or media artifact generated or referenced by an agent.
struct AgentMediaArtifact: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, Hashable {
        case markdownDoc
        case htmlWidget
        case image
        case video
        case audio
        case pdf
        case other

        /// Infers media kind from a file extension or MIME type.
        static func infer(path: String?, mimeType: String?) -> Kind {
            if let mime = mimeType?.lowercased() {
                if mime.hasPrefix("image/") {
                    return .image
                }
                if mime.hasPrefix("video/") {
                    return .video
                }
                if mime.hasPrefix("audio/") {
                    return .audio
                }
                if mime == "application/pdf" {
                    return .pdf
                }
                if mime == "text/html" {
                    return .htmlWidget
                }
                if mime == "text/markdown" {
                    return .markdownDoc
                }
            }
            guard let path else { return .other }
            switch (path as NSString).pathExtension.lowercased() {
            case "png",
                 "jpg",
                 "jpeg",
                 "gif",
                 "webp",
                 "svg",
                 "heic",
                 "tiff":
                return .image
            case "mp4",
                 "mov",
                 "webm",
                 "m4v":
                return .video
            case "mp3",
                 "wav",
                 "m4a",
                 "aac",
                 "ogg",
                 "flac":
                return .audio
            case "pdf":
                return .pdf
            case "html",
                 "htm":
                return .htmlWidget
            case "md",
                 "markdown":
                return .markdownDoc
            default:
                return .other
            }
        }
    }

    var id: String
    var title: String
    var kind: Kind
    var path: String?
    var url: String?
    var mimeType: String?
    var summary: String?

    init(
        id: String = UUID().uuidString,
        title: String,
        kind: Kind? = nil,
        path: String? = nil,
        url: String? = nil,
        mimeType: String? = nil,
        summary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind ?? Kind.infer(path: path, mimeType: mimeType)
        self.path = path
        self.url = url
        self.mimeType = mimeType
        self.summary = summary
    }
}

/// Severity of an inline notice block.
enum AgentNoticeLevel: String, Codable, Hashable {
    case info
    case tip
    case warning
    case error
    case skillRecommendation
}

/// Non-prose notice emitted by the harness, skill engine, or adapter.
struct AgentSystemNotice: Codable, Hashable {
    var level: AgentNoticeLevel
    var title: String?
    var message: String

    init(level: AgentNoticeLevel, title: String? = nil, message: String) {
        self.level = level
        self.title = title
        self.message = message
    }
}

/// Aggregated file change record for the Inspector drawer's Changes tab.
struct AgentFileChange: Identifiable, Codable, Hashable {
    var id: String { path }
    var path: String
    var changeKind: AgentFileChangeKind
    var additions: Int
    var deletions: Int
    var latestDiff: String?
    var updatedAt: Date

    init(
        path: String,
        changeKind: AgentFileChangeKind = .modified,
        additions: Int = 0,
        deletions: Int = 0,
        latestDiff: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.path = path
        self.changeKind = changeKind
        self.additions = additions
        self.deletions = deletions
        self.latestDiff = latestDiff
        self.updatedAt = updatedAt
    }
}

/// Where a discovered skill came from.
enum AgentSkillSource: String, Codable, Hashable {
    case project
    case userClaude
    case userCodex
    case antigravityBuiltin
    case antigravityUser
    case agentsGuide
    case harnessAdvertised
}

/// A skill available to the session, with optional live recommendation state.
struct AgentSessionSkill: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var description: String
    var sourcePath: String
    var source: AgentSkillSource
    var isRecommended: Bool
    var recommendationReason: String?

    init(
        id: String? = nil,
        name: String,
        description: String,
        sourcePath: String,
        source: AgentSkillSource,
        isRecommended: Bool = false,
        recommendationReason: String? = nil
    ) {
        self.id = id ?? "\(source.rawValue):\(name)"
        self.name = name
        self.description = description
        self.sourcePath = sourcePath
        self.source = source
        self.isRecommended = isRecommended
        self.recommendationReason = recommendationReason
    }
}

/// A slash command available in the composer autocomplete menu.
struct AgentSlashCommand: Identifiable, Codable, Hashable {
    enum Source: String, Codable, Hashable {
        case builtin
        case harness
        case skill
    }

    var id: String { name }
    var name: String
    var description: String
    var argumentHint: String?
    var harnessKind: AgentHarnessKind?
    var source: Source

    init(
        name: String,
        description: String,
        argumentHint: String? = nil,
        harnessKind: AgentHarnessKind? = nil,
        source: Source = .builtin
    ) {
        self.name = name.hasPrefix("/") ? name : "/\(name)"
        self.description = description
        self.argumentHint = argumentHint
        self.harnessKind = harnessKind
        self.source = source
    }
}

/// Estimated impact level of a permission approval request.
enum AgentRiskLevel: String, Codable, Hashable {
    case low
    case medium
    case high
}

/// One selectable action or answer option in a prompt card.
struct AgentPromptOption: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, Hashable {
        case approveOnce
        case approveSession
        case deny
        case choice
    }

    var id: String
    var label: String
    var description: String?
    var kind: Kind

    init(id: String, label: String, description: String? = nil, kind: Kind = .choice) {
        self.id = id
        self.label = label
        self.description = description
        self.kind = kind
    }
}

/// Structured request asking the user to approve a command, file edit, or permission escalation.
struct AgentPermissionRequest: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var detail: String?
    var commandOrPatch: String
    var riskLevel: AgentRiskLevel
    var options: [AgentPromptOption]
    var harnessRequestID: String?

    init(
        id: String = UUID().uuidString,
        title: String,
        detail: String? = nil,
        commandOrPatch: String,
        riskLevel: AgentRiskLevel = .medium,
        options: [AgentPromptOption] = AgentPermissionRequest.defaultOptions,
        harnessRequestID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.commandOrPatch = commandOrPatch
        self.riskLevel = riskLevel
        self.options = options
        self.harnessRequestID = harnessRequestID
    }

    static let defaultOptions: [AgentPromptOption] = [
        AgentPromptOption(id: "allow_once", label: "Allow Once", kind: .approveOnce),
        AgentPromptOption(id: "allow_session", label: "Always Allow", kind: .approveSession),
        AgentPromptOption(id: "deny", label: "Deny", kind: .deny),
    ]
}

/// Single question item inside a structured user-input prompt.
struct AgentPromptQuestion: Identifiable, Codable, Hashable {
    var id: String
    var header: String?
    var prompt: String
    var options: [AgentPromptOption]
    var allowsMultipleSelection: Bool
    var allowsFreeform: Bool
    var isSecret: Bool

    init(
        id: String = UUID().uuidString,
        header: String? = nil,
        prompt: String,
        options: [AgentPromptOption] = [],
        allowsMultipleSelection: Bool = false,
        allowsFreeform: Bool = true,
        isSecret: Bool = false
    ) {
        self.id = id
        self.header = header
        self.prompt = prompt
        self.options = options
        self.allowsMultipleSelection = allowsMultipleSelection
        self.allowsFreeform = allowsFreeform
        self.isSecret = isSecret
    }
}

/// Structured multi-question request from a harness (`ask_question`, `AskUserQuestion`, `requestUserInput`).
struct AgentUserQuestionRequest: Identifiable, Codable, Hashable {
    var id: String
    var title: String?
    var questions: [AgentPromptQuestion]
    var harnessRequestID: String?

    init(
        id: String = UUID().uuidString,
        title: String? = nil,
        questions: [AgentPromptQuestion],
        harnessRequestID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.questions = questions
        self.harnessRequestID = harnessRequestID
    }
}

/// Fallback signal when an unrecognized interactive prompt waits for input in the PTY.
struct AgentUnrecognizedPTYPrompt: Identifiable, Codable, Hashable {
    var id: String
    var reason: String
    var lastLines: String
    var detectedAt: Date

    init(
        id: String = UUID().uuidString,
        reason: String,
        lastLines: String,
        detectedAt: Date = Date()
    ) {
        self.id = id
        self.reason = reason
        self.lastLines = lastLines
        self.detectedAt = detectedAt
    }
}

/// Active interactive request waiting for user action.
enum AgentPendingPrompt: Identifiable, Codable, Hashable {
    case permissionApproval(AgentPermissionRequest)
    case userQuestion(AgentUserQuestionRequest)
    case unrecognizedPTYPrompt(AgentUnrecognizedPTYPrompt)

    var id: String {
        switch self {
        case let .permissionApproval(request):
            request.id
        case let .userQuestion(request):
            request.id
        case let .unrecognizedPTYPrompt(prompt):
            prompt.id
        }
    }
}

/// User response submitted to resolve an `AgentPendingPrompt`.
enum AgentPromptResponse: Codable, Hashable {
    case permissionDecision(promptID: String, optionID: String)
    case questionAnswers(promptID: String, answers: [String: [String]])
    case dismissed(promptID: String)

    var promptID: String {
        switch self {
        case let .permissionDecision(promptID, _),
             let .questionAnswers(promptID, _),
             let .dismissed(promptID):
            promptID
        }
    }
}
