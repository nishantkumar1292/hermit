import Foundation

/// Removes ANSI/VT escape sequences and normalizes carriage-return overwrites from PTY text.
enum ANSIStripper {
    /// Strips CSI, OSC, DCS, single-character ESC sequences, and applies `\r` line overwrites.
    static func strip(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var output = ""
        output.reserveCapacity(raw.count)

        let scalars = Array(raw.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let ch = scalars[i]
            if ch == "\u{1B}" {
                i += 1
                guard i < scalars.count else { break }
                let next = scalars[i]
                switch next {
                case "[":
                    // CSI: ESC [ params intermediate final (0x40...0x7E)
                    i += 1
                    while i < scalars.count {
                        let value = scalars[i].value
                        i += 1
                        if value >= 0x40, value <= 0x7E {
                            break
                        }
                    }
                case "]":
                    // OSC: terminated by BEL (0x07) or ST (ESC \)
                    i += 1
                    while i < scalars.count {
                        if scalars[i].value == 0x07 {
                            i += 1
                            break
                        }
                        if scalars[i] == "\u{1B}", i + 1 < scalars.count, scalars[i + 1] == "\\" {
                            i += 2
                            break
                        }
                        i += 1
                    }
                case "P",
                     "_",
                     "^",
                     "X":
                    // DCS / APC / PM / SOS: terminated by ST (ESC \)
                    i += 1
                    while i < scalars.count {
                        if scalars[i] == "\u{1B}", i + 1 < scalars.count, scalars[i + 1] == "\\" {
                            i += 2
                            break
                        }
                        i += 1
                    }
                case "(",
                     ")",
                     "*",
                     "+":
                    // Character set designation: ESC ( X
                    i += 2
                default:
                    // Two-byte escape sequence
                    i += 1
                }
                continue
            }

            // Skip non-printing control bytes except tab, newline, carriage return.
            if ch.value < 0x20, ch != "\n", ch != "\r", ch != "\t" {
                i += 1
                continue
            }
            output.unicodeScalars.append(ch)
            i += 1
        }

        // Collapse carriage-return redraws per line (`spinner\rDone` -> `Done`).
        let normalizedNewlines = output.replacingOccurrences(of: "\r\n", with: "\n")
        let resolvedLines = normalizedNewlines.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard line.contains("\r") else { return String(line) }
            let segments = line.split(separator: "\r", omittingEmptySubsequences: false)
            return segments.last(where: { !$0.isEmpty }).map(String.init) ?? ""
        }
        return resolvedLines.joined(separator: "\n")
    }
}

/// Snapshot of a live PTY inspected by `InteractivePromptDetector`.
struct PTYObservation: Hashable {
    var viewportText: String
    var isRawMode: Bool
    var isReadingPassword: Bool
    var secondsSinceLastOutput: TimeInterval
    var hasStructuredPendingPrompt: Bool
    var isKnownIdleShell: Bool

    init(
        viewportText: String,
        isRawMode: Bool,
        isReadingPassword: Bool,
        secondsSinceLastOutput: TimeInterval,
        hasStructuredPendingPrompt: Bool = false,
        isKnownIdleShell: Bool = false
    ) {
        self.viewportText = viewportText
        self.isRawMode = isRawMode
        self.isReadingPassword = isReadingPassword
        self.secondsSinceLastOutput = secondsSinceLastOutput
        self.hasStructuredPendingPrompt = hasStructuredPendingPrompt
        self.isKnownIdleShell = isKnownIdleShell
    }
}

/// Detects unrecognized interactive PTY prompts (TUI pickers, OAuth device logins,
/// password reads, and raw confirmation dialogs) so Hermit can slide open the inline PTY drawer.
struct InteractivePromptDetector {
    /// Quiet period after an open question or picker before opening the inline PTY drawer.
    var quietThresholdSeconds: TimeInterval

    init(quietThresholdSeconds: TimeInterval = 1.2) {
        self.quietThresholdSeconds = quietThresholdSeconds
    }

    /// Evaluates a PTY observation and returns an unrecognized prompt descriptor when user action is required.
    func detect(in observation: PTYObservation, now: Date = Date()) -> AgentUnrecognizedPTYPrompt? {
        guard !observation.hasStructuredPendingPrompt, !observation.isKnownIdleShell else {
            return nil
        }

        let cleaned = ANSIStripper.strip(observation.viewportText)
        let nonEmptyLines = cleaned
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmptyLines.isEmpty else { return nil }

        let tailLines = Array(nonEmptyLines.suffix(6))
        let tailText = tailLines.joined(separator: "\n")
        let lastLine = tailLines.last ?? ""

        // 1. Kernel line-discipline password read (canonical + echo off).
        if observation.isReadingPassword {
            return AgentUnrecognizedPTYPrompt(
                id: Self.stableID(reason: "password", lines: tailText),
                reason: "Password or secret input required in terminal",
                lastLines: tailText,
                detectedAt: now
            )
        }

        // 2. OAuth / device authentication / browser confirmation flows.
        if Self.matchesOAuthOrBrowserPrompt(tailText) {
            return AgentUnrecognizedPTYPrompt(
                id: Self.stableID(reason: "oauth", lines: tailText),
                reason: "Authentication or browser sign-in prompt detected",
                lastLines: tailText,
                detectedAt: now
            )
        }

        // 3. Explicit confirmation prompts (`[y/N]`, `[Y/n]`, `(yes/no)`, `Press Enter to continue`).
        if Self.matchesConfirmationPrompt(lastLine) || Self.matchesConfirmationPrompt(tailText) {
            return AgentUnrecognizedPTYPrompt(
                id: Self.stableID(reason: "confirm", lines: tailText),
                reason: "Interactive confirmation prompt waiting for input",
                lastLines: tailText,
                detectedAt: now
            )
        }

        // 4. Interactive TUI selector / picker (fzf, inquirer, Claude/Codex custom menus).
        if observation.isRawMode, Self.matchesInteractiveMenu(tailLines) {
            return AgentUnrecognizedPTYPrompt(
                id: Self.stableID(reason: "tui-menu", lines: tailText),
                reason: "Interactive terminal menu requires keyboard selection",
                lastLines: tailText,
                detectedAt: now
            )
        }

        // 5. Raw-mode idle-after-question heuristic.
        if observation.isRawMode,
           observation.secondsSinceLastOutput >= quietThresholdSeconds,
           Self.looksLikeOpenQuestion(lastLine)
        {
            return AgentUnrecognizedPTYPrompt(
                id: Self.stableID(reason: "raw-question", lines: tailText),
                reason: "Terminal program paused waiting for a response",
                lastLines: tailText,
                detectedAt: now
            )
        }

        return nil
    }

    private static func matchesOAuthOrBrowserPrompt(_ text: String) -> Bool {
        let lower = text.lowercased()
        let signals = [
            "press enter to open",
            "open this url",
            "paste the authorization code",
            "enter one-time code",
            "enter verification code",
            "waiting for authentication",
            "device login",
            "sign in via browser",
            "authenticate in your browser",
        ]
        return signals.contains { lower.contains($0) }
    }

    private static func matchesConfirmationPrompt(_ text: String) -> Bool {
        let patterns = [
            #"\[[yY]/[nN]\]"#,
            #"\[[nN]/[yY]\]"#,
            #"\(yes/no\)"#,
            #"(?i)press enter to continue"#,
            #"(?i)press any key to continue"#,
            #"(?i)do you want to proceed\?"#,
            #"(?i)are you sure you want to"#,
            #"(?i)overwrite .+\?"#,
        ]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    private static func matchesInteractiveMenu(_ lines: [String]) -> Bool {
        let joined = lines.joined(separator: "\n").lowercased()
        let footerHints = [
            "use arrow keys",
            "↑/↓",
            "enter to select",
            "enter to confirm",
            "space to toggle",
            "esc to cancel",
            "tab to select",
        ]
        if footerHints.contains(where: { joined.contains($0) }) {
            return true
        }
        let cursorMarkers = ["❯ ", "▸ ", "› ", "● ", "◉ ", "[x] ", "[ ] "]
        let markerLineCount = lines.count(where: { line in
            cursorMarkers.contains { line.hasPrefix($0) }
        })
        if markerLineCount >= 2 {
            return true
        }
        // fzf style counter + prompt (`12/48` and `> `)
        let hasFzfCounter = lines.contains { $0.range(of: #"^\d+/\d+"#, options: .regularExpression) != nil }
        let hasCaretPrompt = lines.contains { $0.hasPrefix("> ") || $0 == ">" }
        return hasFzfCounter && hasCaretPrompt
    }

    private static func looksLikeOpenQuestion(_ lastLine: String) -> Bool {
        guard lastLine.count >= 4, lastLine.count <= 160 else { return false }
        if lastLine.hasSuffix("?") {
            return true
        }
        let lower = lastLine.lowercased()
        if lastLine.hasSuffix(":"),
           ["enter ", "select ", "choose ", "password", "passphrase", "token", "api key", "confirm"]
           .contains(where: { lower.contains($0) })
        {
            return true
        }
        return false
    }

    private static func stableID(reason: String, lines: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in "\(reason)|\(lines)".utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "\(reason)-\(String(hash, radix: 16))"
    }
}
