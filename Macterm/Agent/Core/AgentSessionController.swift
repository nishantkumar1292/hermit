import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "AgentSessionController")

/// Factory closure for creating an `AgentAdapter` for a given harness and connection mode.
typealias AgentAdapterFactory = @MainActor (
    AgentHarnessKind,
    AgentConnectionMode,
    (any PTYBridgeTransport)?
) -> any AgentAdapter

/// Single `@MainActor @Observable` controller attached to a Hermit pane for driving Native or Companion agent sessions.
@MainActor @Observable
final class AgentSessionController: Identifiable {
    let id: UUID
    let state: AgentSessionState

    private let adapterFactory: AgentAdapterFactory
    private let fileTransport: any FileTailTransport
    private let promptDetector: InteractivePromptDetector

    @ObservationIgnored
    private weak var ptyBridge: (any PTYBridgeTransport)?
    @ObservationIgnored
    private var activeAdapter: (any AgentAdapter)?
    @ObservationIgnored
    private var eventTask: Task<Void, Never>?
    @ObservationIgnored
    private var ptyMonitorTask: Task<Void, Never>?
    @ObservationIgnored
    private var subagentTailTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var lastObservedViewport = ""
    @ObservationIgnored
    private var lastViewportChangedAt = Date()
    @ObservationIgnored
    private var dismissedPTYPromptIDs: Set<String> = []
    @ObservationIgnored
    private var isStarted = false
    @ObservationIgnored
    private var startupTask: Task<Void, Never>?

    init(
        configuration: AgentSessionConfiguration,
        ptyBridge: (any PTYBridgeTransport)? = nil,
        fileTransport: any FileTailTransport = LocalFileTailTransport(),
        promptDetector: InteractivePromptDetector = InteractivePromptDetector(),
        adapterFactory: AgentAdapterFactory? = nil
    ) {
        id = UUID()
        self.ptyBridge = ptyBridge
        self.fileTransport = fileTransport
        self.promptDetector = promptDetector
        self.adapterFactory = adapterFactory ?? Self.defaultAdapterFactory(fileTransport: fileTransport)

        let initialMode: AgentConnectionMode = if configuration.preferredMode == .nativeProtocol,
                                                  !configuration.harnessKind.supportsNativeProtocol
        {
            .companionPTYFallback
        } else {
            configuration.preferredMode
        }

        state = AgentSessionState(
            harnessKind: configuration.harnessKind,
            mode: initialMode,
            workingDirectory: configuration.workingDirectory,
            externalSessionID: configuration.externalSessionID,
            modelName: configuration.modelName,
            reasoningEffort: configuration.reasoningEffort,
            approvalPolicy: configuration.approvalPolicy
        )
    }

    /// Starts the configured adapter (native protocol, companion JSONL, or PTY fallback) and discovers skills.
    func start() async {
        if let startupTask {
            await startupTask.value
            return
        }
        guard !isStarted else { return }
        isStarted = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await refreshSkillsAndCommands()

            let startConfig = makeStartConfig(forCompanion: state.mode != .nativeProtocol)

            if state.mode == .nativeProtocol {
                let adapter = adapterFactory(state.harnessKind, .nativeProtocol, ptyBridge)
                await activateAdapter(adapter, startConfig: startConfig)
            } else {
                await startCompanionWithFallback(startConfig: startConfig)
                startPTYMonitorLoop()
            }
        }
        startupTask = task
        await task.value
        if startupTask == task {
            startupTask = nil
        }
    }

    /// Attaches or re-attaches Companion Mode to a live Hermit Ghostty pane without restarting the shell.
    func attachCompanion(
        ptyBridge: any PTYBridgeTransport,
        detectedIcon: AgentIcon?,
        workingDirectory: String
    ) async {
        self.ptyBridge = ptyBridge
        let resolvedDir = workingDirectory.isEmpty ? (ptyBridge.workingDirectory() ?? state.workingDirectory) : workingDirectory
        state.workingDirectory = resolvedDir

        let detectedKind = AgentHarnessKind(agentIcon: detectedIcon)
        if detectedKind != .genericPTY || state.harnessKind == .genericPTY {
            state.harnessKind = detectedKind
        }
        state.mode = state.harnessKind.supportsCompanionJSONL ? .companionJSONL : .companionPTYFallback

        await stopCurrentAdapter()
        isStarted = true
        await refreshSkillsAndCommands()

        let startConfig = makeStartConfig(forCompanion: true)
        await startCompanionWithFallback(startConfig: startConfig)
        startPTYMonitorLoop()
    }

    /// Sends a user prompt (plus optional attachments) through the native protocol or Companion PTY bridge.
    func sendPrompt(_ text: String, attachments: [AgentAttachment] = []) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }

        // Record the submitted prompt right away whenever the native handshake is still finishing or
        // a structured Companion CLI has not yet written its first JSONL file, so the empty centered
        // composer transitions immediately into the conversation stream with zero latency.
        let needsProvisionalTurn = startupTask != nil
            || !isStarted
            || activeAdapter == nil
            || (state.mode == .companionPTYFallback && state.harnessKind.supportsCompanionJSONL)
        if needsProvisionalTurn {
            state.beginTurn(
                id: "pending-prompt-\(UUID().uuidString)",
                userText: trimmed,
                attachments: attachments,
                isStreaming: true
            )
        }

        if let startupTask {
            await startupTask.value
        } else if !isStarted {
            await start()
        }

        // Clear any unrecognized PTY prompt banner once the user submits input.
        if case let .unrecognizedPTYPrompt(prompt) = state.pendingPrompt {
            dismissedPTYPromptIDs.insert(prompt.id)
            state.applyEvent(.pendingPromptChanged(nil))
        }

        guard let adapter = activeAdapter else {
            if let ptyBridge {
                let payload = trimmed.hasSuffix("\n") ? trimmed : "\(trimmed)\r"
                ptyBridge.sendInput(payload)
                state.applyEvent(.runStateChanged(.running))
            } else {
                state.applyEvent(.runStateChanged(.error("No active agent adapter")))
            }
            return
        }

        do {
            try await adapter.sendPrompt(trimmed, attachments: attachments)
        } catch {
            let description = EnglishErrorText.describe(error)
            logger.error("sendPrompt failed: \(description, privacy: .public)")
            state.applyEvent(.systemNotice(
                turnID: state.turns.last?.id,
                notice: AgentSystemNotice(level: .error, title: "Send Failed", message: description),
                timestamp: Date()
            ))
            state.applyEvent(.runStateChanged(.error(description)))
        }
    }

    /// Interrupts the currently running turn or sends Ctrl-C to the Companion PTY.
    func interrupt() async {
        do {
            try await activeAdapter?.interrupt()
        } catch {
            logger.debug("interrupt error: \(EnglishErrorText.describe(error), privacy: .public)")
            ptyBridge?.sendInterrupt()
        }
    }

    /// Submits a structured decision or answer for the active `pendingPrompt`.
    func respondToPrompt(_ response: AgentPromptResponse) async {
        if case let .dismissed(promptID) = response {
            dismissedPTYPromptIDs.insert(promptID)
        }
        do {
            try await activeAdapter?.respond(to: response)
        } catch {
            logger.error("respondToPrompt failed: \(EnglishErrorText.describe(error), privacy: .public)")
        }
        if state.pendingPrompt?.id == response.promptID {
            state.applyEvent(.pendingPromptChanged(nil))
        }
    }

    /// Updates the session's selected model.
    func selectModel(_ modelID: String) async {
        state.modelName = modelID
        do {
            try await activeAdapter?.setModel(modelID)
        } catch {
            logger.debug("setModel ignored by adapter: \(EnglishErrorText.describe(error), privacy: .public)")
        }
    }

    /// Updates the session's reasoning effort level.
    func selectReasoningEffort(_ effort: AgentReasoningEffort) async {
        state.reasoningEffort = effort
        do {
            try await activeAdapter?.setReasoningEffort(effort)
        } catch {
            logger.debug("setReasoningEffort ignored by adapter: \(EnglishErrorText.describe(error), privacy: .public)")
        }
    }

    /// Updates the session's permission approval policy.
    func selectApprovalPolicy(_ policy: AgentApprovalPolicy) async {
        state.approvalPolicy = policy
        do {
            try await activeAdapter?.setApprovalPolicy(policy)
        } catch {
            logger.debug("setApprovalPolicy ignored by adapter: \(EnglishErrorText.describe(error), privacy: .public)")
        }
    }

    /// Drills into a subagent or Swarm worker, loading and live-tailing its transcript into `nestedSession`.
    func inspectSubagent(id: String) async {
        guard let subagent = state.findSubagent(id: id) else { return }
        if subagent.nestedSession == nil {
            subagent.nestedSession = AgentSessionState(
                harnessKind: subagent.harnessKind,
                mode: .companionJSONL,
                workingDirectory: state.workingDirectory,
                externalSessionID: subagent.conversationID ?? subagent.id,
                transcriptPath: subagent.transcriptPath,
                title: subagent.name,
                modelName: subagent.modelName,
                runState: subagent.status == .running ? .running : .idle
            )
        }
        state.activeSubagentID = id

        if let transcriptPath = subagent.transcriptPath,
           !transcriptPath.isEmpty,
           subagentTailTasks[id] == nil,
           fileTransport.fileExists(at: transcriptPath),
           let nestedSession = subagent.nestedSession
        {
            startSubagentTail(subagent: subagent, nestedSession: nestedSession, transcriptPath: transcriptPath)
        }
    }

    /// Navigates up one level from a drilled-in subagent back to the parent session.
    func navigateBackToParent() {
        guard let currentID = state.activeSubagentID,
              let subagent = state.findSubagent(id: currentID)
        else {
            state.activeSubagentID = nil
            return
        }
        state.activeSubagentID = subagent.parentID
    }

    /// Navigates directly to a breadcrumb item (`nil` returns to the root session).
    func navigateToBreadcrumb(id: String?) {
        guard let id, id != "root" else {
            state.activeSubagentID = nil
            return
        }
        if state.findSubagent(id: id) != nil {
            state.activeSubagentID = id
        } else {
            state.activeSubagentID = nil
        }
    }

    /// Refreshes workspace, user, and builtin skills plus harness slash commands.
    func refreshSkillsAndCommands() async {
        let cwd = state.workingDirectory
        let kind = state.harnessKind
        let result = SkillDiscovery.discover(workingDirectory: cwd, harnessKind: kind)

        // Preserve any existing live recommendation flags across refreshes.
        let previouslyRecommended = Dictionary(
            uniqueKeysWithValues: state.skills
                .filter(\.isRecommended)
                .map { ($0.name.lowercased(), $0.recommendationReason) }
        )
        state.skills = result.skills.map { skill in
            var copy = skill
            if let reason = previouslyRecommended[skill.name.lowercased()] {
                copy.isRecommended = true
                copy.recommendationReason = reason
            }
            return copy
        }
        state.mergeSlashCommands(result.slashCommands)
    }

    /// Samples Companion PTY health: detects unrecognized interactive prompts and auto-upgrades
    /// from PTY fallback to structured JSONL companion once the CLI creates its log file.
    func pollPTYHealth(now: Date = Date(), checkUpgrade: Bool = true) async {
        guard state.mode != .nativeProtocol, let bridge = ptyBridge else { return }

        if let cwd = bridge.workingDirectory(), !cwd.isEmpty, cwd != state.workingDirectory {
            state.workingDirectory = cwd
        }

        // Auto-upgrade from PTY fallback to live JSONL companion once a structured session log appears.
        if checkUpgrade, state.mode == .companionPTYFallback, state.harnessKind.supportsCompanionJSONL {
            let startConfig = makeStartConfig(forCompanion: true)
            let candidate = adapterFactory(state.harnessKind, .companionJSONL, bridge)
            do {
                try await candidate.start(configuration: startConfig)
                await stopCurrentAdapter()
                state.turns.removeAll { $0.id.hasPrefix("pty-turn-") || $0.id.hasPrefix("pending-prompt-") }
                activeAdapter = candidate
                state.mode = .companionJSONL
                consumeEvents(from: candidate)
            } catch {
                await candidate.stop()
            }
        }

        // Always run unrecognized PTY prompt detection in Companion Mode so TUI pickers/OAuth dialogs
        // slide open the inline PTY drawer even while tailing JSONL.
        let hasStructuredPrompt = switch state.pendingPrompt {
        case .permissionApproval,
             .userQuestion: true
        case .unrecognizedPTYPrompt,
             .none: false
        }

        let viewport = bridge.readViewportSnapshot() ?? ""
        if viewport != lastObservedViewport {
            lastObservedViewport = viewport
            lastViewportChangedAt = now
        }

        let observation = PTYObservation(
            viewportText: viewport,
            isRawMode: bridge.isRawMode(),
            isReadingPassword: bridge.isReadingPassword(),
            secondsSinceLastOutput: max(0, now.timeIntervalSince(lastViewportChangedAt)),
            hasStructuredPendingPrompt: hasStructuredPrompt,
            isKnownIdleShell: bridge.foregroundCommand() == nil
        )

        if let detected = promptDetector.detect(in: observation, now: now) {
            if !dismissedPTYPromptIDs.contains(detected.id), state.pendingPrompt?.id != detected.id {
                state.applyEvent(.pendingPromptChanged(.unrecognizedPTYPrompt(detected)))
            }
        } else {
            dismissedPTYPromptIDs.removeAll()
            if case .unrecognizedPTYPrompt = state.pendingPrompt {
                state.applyEvent(.pendingPromptChanged(nil))
            }
        }
    }

    /// Exports the currently displayed session (root or drilled-in subagent) as GitHub-flavored Markdown.
    func exportMarkdownTranscript() -> String {
        state.activeSession.exportMarkdown()
    }

    /// Creates a persistable snapshot configuration for `PaneSnapshot`.
    func makePersistenceConfiguration() -> AgentSessionConfiguration {
        AgentSessionConfiguration(
            harnessKind: state.harnessKind,
            preferredMode: state.mode,
            workingDirectory: state.workingDirectory,
            externalSessionID: state.externalSessionID,
            modelName: state.modelName,
            reasoningEffort: state.reasoningEffort,
            approvalPolicy: state.approvalPolicy
        )
    }

    /// Stops the active adapter, PTY monitor, and all subagent transcript tailers.
    func stop() async {
        startupTask?.cancel()
        startupTask = nil
        isStarted = false
        ptyMonitorTask?.cancel()
        ptyMonitorTask = nil
        for (_, task) in subagentTailTasks {
            task.cancel()
        }
        subagentTailTasks.removeAll()
        await stopCurrentAdapter()
    }

    // MARK: - Private helpers

    private func startCompanionWithFallback(startConfig: AgentAdapterStartConfig) async {
        if state.harnessKind.supportsCompanionJSONL {
            let jsonlAdapter = adapterFactory(state.harnessKind, .companionJSONL, ptyBridge)
            do {
                try await jsonlAdapter.start(configuration: startConfig)
                activeAdapter = jsonlAdapter
                state.mode = .companionJSONL
                consumeEvents(from: jsonlAdapter)
                return
            } catch {
                await jsonlAdapter.stop()
                logger
                    .info("companion JSONL not yet found for \(self.state.harnessKind.shortName, privacy: .public); starting PTY fallback")
            }
        }

        let fallback = adapterFactory(state.harnessKind, .companionPTYFallback, ptyBridge)
        state.mode = .companionPTYFallback
        await activateAdapter(fallback, startConfig: startConfig)
    }

    private func activateAdapter(_ adapter: any AgentAdapter, startConfig: AgentAdapterStartConfig) async {
        activeAdapter = adapter
        consumeEvents(from: adapter)
        do {
            try await adapter.start(configuration: startConfig)
        } catch {
            let description = EnglishErrorText.describe(error)
            logger.error("adapter start failed for \(self.state.harnessKind.shortName, privacy: .public): \(description, privacy: .public)")
            state.applyEvent(.systemNotice(
                turnID: nil,
                notice: AgentSystemNotice(level: .error, title: "Session Start Failed", message: description),
                timestamp: Date()
            ))
            state.applyEvent(.runStateChanged(.error(description)))
        }
    }

    private func consumeEvents(from adapter: any AgentAdapter) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await event in adapter.events {
                guard !Task.isCancelled, let self else { break }
                state.applyEvent(event)
            }
        }
    }

    private func stopCurrentAdapter() async {
        eventTask?.cancel()
        eventTask = nil
        if let adapter = activeAdapter {
            activeAdapter = nil
            await adapter.stop()
        }
    }

    private func startPTYMonitorLoop() {
        ptyMonitorTask?.cancel()
        ptyMonitorTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, let self else { break }
                tick &+= 1
                await pollPTYHealth(checkUpgrade: tick.isMultiple(of: 2))
            }
        }
    }

    private func startSubagentTail(
        subagent: AgentSubagent,
        nestedSession: AgentSessionState,
        transcriptPath: String
    ) {
        let harness = subagent.harnessKind
        let transport = fileTransport
        subagentTailTasks[subagent.id] = Task { [weak subagent, weak nestedSession] in
            switch harness {
            case .codex:
                var parser = CodexRolloutParser()
                for await batch in transport.tailLineBatches(at: transcriptPath, pollInterval: .milliseconds(350)) {
                    guard !Task.isCancelled, let nestedSession else { break }
                    var events: [AgentNormalizedEvent] = []
                    for line in batch {
                        events.append(contentsOf: parser.parseLine(line))
                    }
                    nestedSession.applyEvents(events)
                    subagent?.stepCount = nestedSession.turns.reduce(0) { $0 + $1.blocks.count }
                }

            case .claude:
                var parser = ClaudeEventParser()
                for await batch in transport.tailLineBatches(at: transcriptPath, pollInterval: .milliseconds(350)) {
                    guard !Task.isCancelled, let nestedSession else { break }
                    var events: [AgentNormalizedEvent] = []
                    for line in batch {
                        events.append(contentsOf: parser.parseLine(line))
                    }
                    nestedSession.applyEvents(events)
                    subagent?.stepCount = nestedSession.turns.reduce(0) { $0 + $1.blocks.count }
                }

            case .antigravity:
                var parser = AntigravityTranscriptParser()
                for await batch in transport.tailLineBatches(at: transcriptPath, pollInterval: .milliseconds(350)) {
                    guard !Task.isCancelled, let nestedSession else { break }
                    var events: [AgentNormalizedEvent] = []
                    for line in batch {
                        events.append(contentsOf: parser.parseLine(line))
                    }
                    nestedSession.applyEvents(events)
                    subagent?.stepCount = nestedSession.turns.reduce(0) { $0 + $1.blocks.count }
                }

            case .acp,
                 .genericPTY:
                break
            }
        }
    }

    private func makeStartConfig(forCompanion: Bool) -> AgentAdapterStartConfig {
        let resumeIDFromCommand = forCompanion
            ? Self.parseExplicitResumeSessionID(from: ptyBridge?.foregroundCommand())
            : nil
        let effectiveExternalID = state.externalSessionID ?? resumeIDFromCommand
        let processStartDate: Date? = if forCompanion, effectiveExternalID == nil, state.transcriptPath == nil {
            ptyBridge?.foregroundProcessStartDate()
        } else {
            nil
        }
        return AgentAdapterStartConfig(
            workingDirectory: state.workingDirectory,
            externalSessionID: effectiveExternalID,
            transcriptPath: state.transcriptPath,
            modelName: state.modelName,
            reasoningEffort: state.reasoningEffort,
            approvalPolicy: state.approvalPolicy,
            processStartDate: processStartDate
        )
    }

    /// Extracts an explicit session ID passed via `--resume <id>`, `-r <id>`, `--conversation <id>`, or `codex resume <id>`.
    static func parseExplicitResumeSessionID(from command: String?) -> String? {
        guard let command, !command.isEmpty else { return nil }
        let tokens = command.split(whereSeparator: \.isWhitespace).map(String.init)
        for index in tokens.indices {
            let token = tokens[index]
            if ["--resume", "-r", "--conversation", "resume"].contains(token), index + 1 < tokens.count {
                let candidate = tokens[index + 1]
                if !candidate.hasPrefix("-"), candidate.count >= 8 {
                    return candidate
                }
            }
            for prefix in ["--resume=", "--conversation="] where token.hasPrefix(prefix) {
                let candidate = String(token.dropFirst(prefix.count))
                if candidate.count >= 8 {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func defaultAdapterFactory(fileTransport: any FileTailTransport) -> AgentAdapterFactory {
        { harnessKind, mode, ptyBridge in
            if mode == .companionPTYFallback {
                return PTYSemanticFallbackAdapter(harnessKind: harnessKind, ptyBridge: ptyBridge)
            }
            switch harnessKind {
            case .codex:
                return CodexAdapter(mode: mode, fileTransport: fileTransport, ptyBridge: ptyBridge)
            case .claude:
                return ClaudeCodeAdapter(mode: mode, fileTransport: fileTransport, ptyBridge: ptyBridge)
            case .antigravity:
                return AntigravityAdapter(mode: mode, fileTransport: fileTransport, ptyBridge: ptyBridge)
            case .acp:
                return GenericACPAdapter(harnessKind: harnessKind)
            case .genericPTY:
                return PTYSemanticFallbackAdapter(harnessKind: .genericPTY, ptyBridge: ptyBridge)
            }
        }
    }
}
