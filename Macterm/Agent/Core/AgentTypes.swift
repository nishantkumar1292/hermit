import Foundation

/// Identifies the AI agent harness behind a session.
enum AgentHarnessKind: Codable, Hashable {
    case codex
    case claude
    case antigravity
    case acp(name: String, command: [String])
    case genericPTY

    /// Creates a harness kind from a detected terminal agent icon.
    init(agentIcon: AgentIcon?) {
        switch agentIcon {
        case .codex:
            self = .codex
        case .claude:
            self = .claude
        case .antigravity:
            self = .antigravity
        case .opencode:
            self = .acp(name: "OpenCode", command: ["opencode", "acp"])
        case .gemini:
            self = .acp(name: "Gemini CLI", command: ["gemini"])
        case .cursor,
             .copilot,
             .grok,
             .pi,
             .omp,
             .none:
            self = .genericPTY
        }
    }

    /// Human-readable name for logs and default labels.
    var displayName: String {
        switch self {
        case .codex:
            "Codex"
        case .claude:
            "Claude Code"
        case .antigravity:
            "Antigravity"
        case let .acp(name, _):
            name.isEmpty ? "Custom ACP" : name
        case .genericPTY:
            "Terminal Agent"
        }
    }

    /// Short identifier for compact headers and snapshot metadata.
    var shortName: String {
        switch self {
        case .codex:
            "codex"
        case .claude:
            "claude"
        case .antigravity:
            "antigravity"
        case let .acp(name, _):
            name.isEmpty ? "acp" : name.lowercased()
        case .genericPTY:
            "pty"
        }
    }

    /// Matching monochrome logo in the asset catalog, if one exists.
    var agentIcon: AgentIcon? {
        switch self {
        case .codex:
            .codex
        case .claude:
            .claude
        case .antigravity:
            .antigravity
        case let .acp(name, command):
            AgentIcon.match(processName: command.first) ?? AgentIcon.match(processName: name)
        case .genericPTY:
            nil
        }
    }

    /// Default executable name for native launches.
    var defaultBinaryName: String? {
        switch self {
        case .codex:
            "codex"
        case .claude:
            "claude"
        case .antigravity:
            "agy"
        case let .acp(_, command):
            command.first
        case .genericPTY:
            nil
        }
    }

    /// Whether this harness has a structured bidirectional native protocol adapter.
    var supportsNativeProtocol: Bool {
        switch self {
        case .codex,
             .claude,
             .antigravity,
             .acp:
            true
        case .genericPTY:
            false
        }
    }

    /// Whether this harness writes structured local session JSONL logs.
    var supportsCompanionJSONL: Bool {
        switch self {
        case .codex,
             .claude,
             .antigravity:
            true
        case .acp,
             .genericPTY:
            false
        }
    }
}

/// How Hermit communicates with an agent session.
enum AgentConnectionMode: String, Codable, Hashable {
    /// Hermit spawns and drives the harness over its structured wire protocol.
    case nativeProtocol
    /// Hermit tails the harness's structured local JSONL logs alongside a live PTY.
    case companionJSONL
    /// Hermit extracts structured turns from PTY snapshots when no JSONL log exists.
    case companionPTYFallback

    /// Short English description of the connection mode.
    var displayLabel: String {
        switch self {
        case .nativeProtocol:
            "Native Protocol"
        case .companionJSONL:
            "Live Companion"
        case .companionPTYFallback:
            "PTY Fallback"
        }
    }
}

/// High-level execution state of a session.
enum AgentRunState: Codable, Hashable {
    case idle
    case running
    case awaitingInput
    case error(String)

    /// True while the harness is actively producing a turn.
    var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }

    /// True when the harness requires a user decision or answer.
    var isAwaitingInput: Bool {
        if case .awaitingInput = self {
            return true
        }
        return false
    }
}

/// Reasoning effort level supported across harnesses.
enum AgentReasoningEffort: String, Codable, CaseIterable, Hashable, Identifiable {
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    /// Parses harness-specific effort strings into the canonical value.
    init?(harnessValue: String) {
        let normalized = harnessValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        switch normalized {
        case "minimal",
             "none":
            self = .minimal
        case "low":
            self = .low
        case "medium",
             "med",
             "default",
             "normal":
            self = .medium
        case "high":
            self = .high
        case "xhigh",
             "extrahigh",
             "veryhigh":
            self = .xhigh
        case "max",
             "maximum":
            self = .max
        default:
            return nil
        }
    }

    /// Short English label for selector pills.
    var displayName: String {
        switch self {
        case .minimal:
            "Minimal"
        case .low:
            "Low"
        case .medium:
            "Medium"
        case .high:
            "High"
        case .xhigh:
            "XHigh"
        case .max:
            "Max"
        }
    }
}

/// Permission approval policy for tool execution and edits.
enum AgentApprovalPolicy: String, Codable, CaseIterable, Hashable, Identifiable {
    case untrusted
    case onRequest
    case autoApprove
    case never

    var id: String { rawValue }

    /// Short English label for selector menus.
    var displayName: String {
        switch self {
        case .untrusted:
            "Ask Always"
        case .onRequest:
            "On Request"
        case .autoApprove:
            "Auto-Approve"
        case .never:
            "Never Ask"
        }
    }

    /// Maps the policy to Codex `AskForApproval` wire strings.
    var codexWireValue: String {
        switch self {
        case .untrusted:
            "untrusted"
        case .onRequest:
            "on-request"
        case .autoApprove,
             .never:
            "never"
        }
    }

    /// Maps the policy to Claude Code `--permission-mode` values.
    var claudePermissionMode: String {
        switch self {
        case .untrusted,
             .onRequest:
            "default"
        case .autoApprove:
            "acceptEdits"
        case .never:
            "bypassPermissions"
        }
    }
}

/// Selectable model metadata exposed by a harness.
struct AgentModelOption: Identifiable, Codable, Hashable {
    var id: String
    var displayName: String
    var provider: String?
    var supportsReasoningEffort: Bool
    var supportedEfforts: [AgentReasoningEffort]
    var isDefault: Bool

    init(
        id: String,
        displayName: String,
        provider: String? = nil,
        supportsReasoningEffort: Bool = true,
        supportedEfforts: [AgentReasoningEffort] = [.low, .medium, .high],
        isDefault: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.provider = provider
        self.supportsReasoningEffort = supportsReasoningEffort
        self.supportedEfforts = supportedEfforts
        self.isDefault = isDefault
    }
}

/// Token consumption and optional cost estimate for a turn or session.
struct AgentTokenUsage: Codable, Hashable {
    var inputTokens: Int
    var outputTokens: Int
    var cachedInputTokens: Int
    var reasoningTokens: Int
    var costUSD: Double?

    init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        reasoningTokens: Int = 0,
        costUSD: Double? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.reasoningTokens = reasoningTokens
        self.costUSD = costUSD
    }

    /// Sum of input and output tokens.
    var totalTokens: Int {
        inputTokens + outputTokens
    }

    /// True when no token counts are recorded.
    var isEmpty: Bool {
        inputTokens == 0 && outputTokens == 0 && cachedInputTokens == 0 && reasoningTokens == 0 && costUSD == nil
    }

    static func + (lhs: AgentTokenUsage, rhs: AgentTokenUsage) -> AgentTokenUsage {
        let combinedCost: Double? = switch (lhs.costUSD, rhs.costUSD) {
        case let (left?, right?): left + right
        case let (left?, nil): left
        case let (nil, right?): right
        case (nil, nil): nil
        }
        return AgentTokenUsage(
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            cachedInputTokens: lhs.cachedInputTokens + rhs.cachedInputTokens,
            reasoningTokens: lhs.reasoningTokens + rhs.reasoningTokens,
            costUSD: combinedCost
        )
    }

    static func += (lhs: inout AgentTokenUsage, rhs: AgentTokenUsage) {
        lhs = lhs + rhs
    }
}

/// A file, image, or media item attached to a user prompt.
struct AgentAttachment: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, Hashable {
        case file
        case image
        case media
    }

    var id: String
    var kind: Kind
    var path: String
    var displayName: String
    var mimeType: String?

    init(
        id: String = UUID().uuidString,
        kind: Kind,
        path: String,
        displayName: String? = nil,
        mimeType: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.path = path
        self.displayName = displayName ?? (path as NSString).lastPathComponent
        self.mimeType = mimeType
    }
}

/// Persistable configuration stored with a pane to resume an agent session across app restarts.
struct AgentSessionConfiguration: Codable, Hashable {
    var harnessKind: AgentHarnessKind
    var preferredMode: AgentConnectionMode
    var workingDirectory: String
    var externalSessionID: String?
    var modelName: String?
    var reasoningEffort: AgentReasoningEffort?
    var approvalPolicy: AgentApprovalPolicy

    init(
        harnessKind: AgentHarnessKind,
        preferredMode: AgentConnectionMode = .nativeProtocol,
        workingDirectory: String,
        externalSessionID: String? = nil,
        modelName: String? = nil,
        reasoningEffort: AgentReasoningEffort? = nil,
        approvalPolicy: AgentApprovalPolicy = .onRequest
    ) {
        self.harnessKind = harnessKind
        self.preferredMode = preferredMode
        self.workingDirectory = workingDirectory
        self.externalSessionID = externalSessionID
        self.modelName = modelName
        self.reasoningEffort = reasoningEffort
        self.approvalPolicy = approvalPolicy
    }
}

/// Breadcrumb entry for navigating between a parent session and a drilled-in subagent.
struct AgentBreadcrumbItem: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var isRoot: Bool
    var subagentID: String?
}
