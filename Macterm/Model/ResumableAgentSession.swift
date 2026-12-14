import Foundation

/// A local coding agent whose conversation can resume by ID after a Mac restart.
enum ResumableAgentKind: String, Codable, Equatable, Hashable, CaseIterable {
    case claude
    case codex
    case antigravity

    /// Map a live pane's `AgentIcon` to a resumable agent kind, or nil when
    /// that agent has no local session-ID resume support.
    init?(agentIcon: AgentIcon?) {
        switch agentIcon {
        case .claude: self = .claude
        case .codex: self = .codex
        case .antigravity: self = .antigravity
        default: return nil
        }
    }

    var agentIcon: AgentIcon {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }

    /// Fallback sidebar label while a pane waits to resume lazily.
    var defaultDisplayName: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }
}

/// Persisted identity of a local coding-agent conversation running in a pane.
///
/// When a local zmx session ends (for example, after a Mac restart), Macterm
/// keeps the pane instead of closing it and starts the agent again with its
/// resume command the first time the user views that tab.
struct ResumableAgentSession: Codable, Equatable {
    var kind: ResumableAgentKind
    var sessionID: String
    /// Title shown in the sidebar while the pane waits to resume lazily.
    var title: String?
    /// Safe permission or mode flags carried from the original invocation.
    var extraArguments: [String]?

    init(
        kind: ResumableAgentKind,
        sessionID: String,
        title: String? = nil,
        extraArguments: [String]? = nil
    ) {
        self.kind = kind
        self.sessionID = sessionID
        self.title = Self.normalizedTitle(title)
        let validated = extraArguments.flatMap { Self.validatedExtraArguments($0, for: kind) }
        self.extraArguments = validated?.isEmpty == false ? validated : nil
    }

    /// The command typed into the pane's fresh shell (`initial_input`) when
    /// resuming lazily, or nil if `sessionID` is not valid.
    ///
    /// Every token is a bare word with no shell metacharacters, so the line
    /// parses the same in zsh, bash, fish and nu. The leading space keeps
    /// automated resumes out of history in shells that ignore leading spaces.
    var resumeCommand: String? {
        guard Self.isValidSessionID(sessionID) else { return nil }
        let safeFlags = extraArguments.flatMap { Self.validatedExtraArguments($0, for: kind) } ?? []
        var parts: [String] = switch kind {
        case .claude:
            ["claude", "--resume", sessionID]
        case .codex:
            ["codex", "resume", sessionID]
        case .antigravity:
            ["agy", "--resume", sessionID]
        }
        parts.append(contentsOf: safeFlags)
        return " " + parts.joined(separator: " ")
    }

    /// Strict session-ID check: starts with an ASCII alphanumeric character,
    /// holds only `[A-Za-z0-9._:-]`, and fits within 128 characters. Rejects
    /// leading dashes (flags) and all whitespace or shell metacharacters.
    static func isValidSessionID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128 else { return false }
        guard let first = value.unicodeScalars.first, isASCIIAlphanumeric(first) else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            isASCIIAlphanumeric(scalar)
                || scalar == "-"
                || scalar == "_"
                || scalar == "."
                || scalar == ":"
        }
    }

    /// Extract a small allowlist of verified permission and mode flags from a
    /// live agent process's `argv` so resumed sessions keep the user's mode.
    static func extractSafeFlags(kind: ResumableAgentKind, argv: [String]) -> [String] {
        guard argv.count > 1 else { return [] }
        var flags: [String] = []
        var seen: Set<String> = []
        var index = 1

        func appendFlag(_ flag: String) {
            if seen.insert(flag).inserted {
                flags.append(flag)
            }
        }

        func appendOption(_ flag: String, value: String) {
            guard isSafeValueToken(value), seen.insert(flag).inserted else { return }
            flags.append(flag)
            flags.append(value)
        }

        while index < argv.count {
            let arg = argv[index]
            if arg == "--" {
                break
            }
            switch kind {
            case .claude:
                if arg == "--dangerously-skip-permissions" {
                    appendFlag(arg)
                } else if arg == "--permission-mode", index + 1 < argv.count {
                    appendOption("--permission-mode", value: argv[index + 1])
                    index += 1
                } else if arg.hasPrefix("--permission-mode=") {
                    appendOption("--permission-mode", value: String(arg.dropFirst("--permission-mode=".count)))
                }

            case .codex:
                if arg == "--yolo" || arg == "--dangerously-bypass-approvals-and-sandbox" {
                    appendFlag(arg)
                }

            case .antigravity:
                if arg == "--dangerously-skip-permissions" || arg == "--sandbox" {
                    appendFlag(arg)
                } else if arg == "--mode", index + 1 < argv.count {
                    appendOption("--mode", value: argv[index + 1])
                    index += 1
                } else if arg.hasPrefix("--mode=") {
                    appendOption("--mode", value: String(arg.dropFirst("--mode=".count)))
                }
            }
            index += 1
        }
        return flags
    }

    /// Clean a discovered or OSC title for sidebar display. Returns nil for
    /// empty strings and bare version numbers (for example, Claude Code's
    /// `2.1.202` prompt title).
    static func normalizedTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init) ?? ""
        let collapsed = firstLine
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty, !ProcessInspector.looksLikeVersionString(collapsed) else { return nil }
        if collapsed.count > 80 {
            return String(collapsed.prefix(79)) + "…"
        }
        return collapsed
    }

    /// Re-validate persisted extra arguments before emitting a command line, so
    /// a hand-edited snapshot cannot inject arbitrary flags or shell syntax.
    private static func validatedExtraArguments(_ args: [String], for kind: ResumableAgentKind) -> [String]? {
        let extracted = extractSafeFlags(kind: kind, argv: ["agent"] + args)
        return extracted.isEmpty ? nil : extracted
    }

    private static func isSafeValueToken(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64 else { return false }
        guard let first = value.unicodeScalars.first, isASCIIAlphanumeric(first) else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            isASCIIAlphanumeric(scalar) || scalar == "-" || scalar == "_" || scalar == "."
        }
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39)
            || (scalar.value >= 0x41 && scalar.value <= 0x5A)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }
}
