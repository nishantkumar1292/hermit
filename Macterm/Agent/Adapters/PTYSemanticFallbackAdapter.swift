import Foundation

/// Pure extractor that turns raw PTY scrollback text into structured Markdown turns
/// when a CLI has no native protocol or structured JSONL session log.
enum PTYSemanticExtractor {
    /// Extracted turn pair from a terminal scrollback snapshot.
    struct ExtractedTurn: Hashable {
        var userPrompt: String
        var assistantMarkdown: String
    }

    /// Strips ANSI escape codes and segments scrollback into user prompts and assistant responses.
    static func extractTurns(fromScrollback rawScrollback: String) -> [ExtractedTurn] {
        let stripped = ANSIStripper.strip(rawScrollback)
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return [] }

        var turns: [ExtractedTurn] = []
        var currentPrompt: String?
        var responseLines: [String] = []

        func flushCurrent() {
            let body = trimOuterBlankLines(responseLines).joined(separator: "\n")
            if let prompt = currentPrompt {
                if !prompt.isEmpty || !body.isEmpty {
                    turns.append(ExtractedTurn(userPrompt: prompt, assistantMarkdown: body))
                }
            } else if !body.isEmpty {
                turns.append(ExtractedTurn(userPrompt: "", assistantMarkdown: body))
            }
            currentPrompt = nil
            responseLines.removeAll()
        }

        for line in lines {
            if let prompt = parseUserPromptLine(line) {
                flushCurrent()
                currentPrompt = prompt
            } else {
                responseLines.append(line)
            }
        }
        flushCurrent()
        return turns
    }

    private static func parseUserPromptLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // Avoid treating Markdown blockquotes inside responses as prompts unless prefixed with CLI markers.
        let prefixes = ["❯ ", "› ", ">>> ", "You: ", "User: ", "Human: "]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            let content = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if !content.isEmpty {
                return content
            }
        }
        return nil
    }

    private static func trimOuterBlankLines(_ lines: [String]) -> [String] {
        var start = 0
        var end = lines.count
        while start < end, lines[start].trimmingCharacters(in: .whitespaces).isEmpty {
            start += 1
        }
        while end > start, lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            end -= 1
        }
        return Array(lines[start ..< end])
    }
}

/// Companion fallback adapter that extracts clean Markdown turns from a live PTY's scrollback
/// and detects unrecognized interactive TUI prompts so the inline PTY drawer auto-opens.
@MainActor
final class PTYSemanticFallbackAdapter: AgentAdapter {
    let harnessKind: AgentHarnessKind
    let connectionMode: AgentConnectionMode = .companionPTYFallback
    let capabilities: AgentAdapterCapabilities = [.sendPrompt, .interrupt]
    let events: AsyncStream<AgentNormalizedEvent>

    private let continuation: AsyncStream<AgentNormalizedEvent>.Continuation
    private weak var ptyBridge: (any PTYBridgeTransport)?
    private let promptDetector: InteractivePromptDetector
    private var pollTask: Task<Void, Never>?
    private var lastScrollbackHash: Int?
    private var lastViewportText = ""
    private var lastOutputChangedAt = Date()
    private var emittedTurnCount = 0
    private var activePromptID: String?
    private var dismissedPromptIDs: Set<String> = []

    init(
        harnessKind: AgentHarnessKind = .genericPTY,
        ptyBridge: (any PTYBridgeTransport)?,
        promptDetector: InteractivePromptDetector = InteractivePromptDetector()
    ) {
        self.harnessKind = harnessKind
        self.ptyBridge = ptyBridge
        self.promptDetector = promptDetector
        let pair = AsyncStream<AgentNormalizedEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration _: AgentAdapterStartConfig) async throws {
        continuation.yield(.sessionMetadata(AgentSessionMetadataUpdate(connectionMode: .companionPTYFallback)))
        pollOnce()

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                self?.pollOnce()
            }
        }
    }

    /// Samples the PTY once and emits any new semantic turns or unrecognized interactive prompts.
    func pollOnce(now: Date = Date()) {
        guard let bridge = ptyBridge else { return }

        if let scrollback = bridge.readScrollbackSnapshot() {
            let hash = scrollback.hashValue
            if hash != lastScrollbackHash {
                lastScrollbackHash = hash
                lastOutputChangedAt = now
                emitExtractedTurns(from: scrollback, timestamp: now)
            }
        }

        let viewport = bridge.readViewportSnapshot() ?? ""
        if viewport != lastViewportText {
            lastViewportText = viewport
            lastOutputChangedAt = now
        }

        let isIdleShell = bridge.foregroundCommand() == nil
        let observation = PTYObservation(
            viewportText: viewport,
            isRawMode: bridge.isRawMode(),
            isReadingPassword: bridge.isReadingPassword(),
            secondsSinceLastOutput: max(0, now.timeIntervalSince(lastOutputChangedAt)),
            hasStructuredPendingPrompt: false,
            isKnownIdleShell: isIdleShell
        )

        if let detected = promptDetector.detect(in: observation, now: now) {
            if !dismissedPromptIDs.contains(detected.id), activePromptID != detected.id {
                activePromptID = detected.id
                continuation.yield(.pendingPromptChanged(.unrecognizedPTYPrompt(detected)))
            }
        } else {
            dismissedPromptIDs.removeAll()
            if activePromptID != nil {
                activePromptID = nil
                continuation.yield(.pendingPromptChanged(nil))
            }
        }
    }

    func sendPrompt(_ text: String, attachments _: [AgentAttachment]) async throws {
        guard let bridge = ptyBridge else {
            throw AgentAdapterError.transportClosed
        }
        let payload = text.hasSuffix("\n") ? text : "\(text)\r"
        bridge.sendInput(payload)
        continuation.yield(.runStateChanged(.running))
    }

    func interrupt() async throws {
        ptyBridge?.sendInterrupt()
    }

    func respond(to response: AgentPromptResponse) async throws {
        if case let .dismissed(promptID) = response {
            dismissedPromptIDs.insert(promptID)
            activePromptID = nil
            continuation.yield(.pendingPromptChanged(nil))
        }
    }

    func stop() async {
        pollTask?.cancel()
        pollTask = nil
        continuation.finish()
    }

    // MARK: - Private helpers

    private func emitExtractedTurns(from scrollback: String, timestamp: Date) {
        let extracted = PTYSemanticExtractor.extractTurns(fromScrollback: scrollback)
        guard !extracted.isEmpty else { return }

        for (index, item) in extracted.enumerated() {
            let turnID = "pty-turn-\(index)"
            let blockID = "pty-md-\(index)"
            if index >= emittedTurnCount {
                continuation.yield(.turnStarted(AgentTurnStartPayload(
                    turnID: turnID,
                    userText: item.userPrompt,
                    timestamp: timestamp
                )))
                emittedTurnCount = index + 1
            }
            if !item.assistantMarkdown.isEmpty {
                continuation.yield(.markdownCompleted(AgentTextBlockPayload(
                    turnID: turnID,
                    blockID: blockID,
                    text: item.assistantMarkdown,
                    timestamp: timestamp
                )))
            }
        }
    }
}
