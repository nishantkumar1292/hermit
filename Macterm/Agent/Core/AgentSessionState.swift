import Foundation

/// Canonical observable state for one agent session or drilled-in subagent transcript.
@MainActor @Observable
final class AgentSessionState: Identifiable {
    let id: UUID
    var harnessKind: AgentHarnessKind
    var mode: AgentConnectionMode
    var workingDirectory: String
    var externalSessionID: String?
    var transcriptPath: String?
    var title: String
    var modelName: String?
    var availableModels: [AgentModelOption]
    var reasoningEffort: AgentReasoningEffort?
    var approvalPolicy: AgentApprovalPolicy
    var runState: AgentRunState
    var turns: [AgentTurn]
    var activePlan: [AgentPlanItem]
    var subagents: [AgentSubagent]
    var swarm: AgentSwarmState?
    var skills: [AgentSessionSkill]
    var slashCommands: [AgentSlashCommand]
    var changedFiles: [AgentFileChange]
    var pendingPrompt: AgentPendingPrompt?
    var totalTokenUsage: AgentTokenUsage
    var lastError: String?
    var activeSubagentID: String?
    private(set) var revision: UInt64

    @ObservationIgnored
    private var isSuppressingRevisionBumps = false
    @ObservationIgnored
    private var hasDeferredRevisionBump = false

    init(
        id: UUID = UUID(),
        harnessKind: AgentHarnessKind,
        mode: AgentConnectionMode = .nativeProtocol,
        workingDirectory: String,
        externalSessionID: String? = nil,
        transcriptPath: String? = nil,
        title: String? = nil,
        modelName: String? = nil,
        availableModels: [AgentModelOption] = [],
        reasoningEffort: AgentReasoningEffort? = nil,
        approvalPolicy: AgentApprovalPolicy = .onRequest,
        runState: AgentRunState = .idle
    ) {
        self.id = id
        self.harnessKind = harnessKind
        self.mode = mode
        self.workingDirectory = workingDirectory
        self.externalSessionID = externalSessionID
        self.transcriptPath = transcriptPath
        self.title = title ?? harnessKind.displayName
        self.modelName = modelName
        self.availableModels = availableModels
        self.reasoningEffort = reasoningEffort
        self.approvalPolicy = approvalPolicy
        self.runState = runState
        turns = []
        activePlan = []
        subagents = []
        swarm = nil
        skills = []
        slashCommands = []
        changedFiles = []
        pendingPrompt = nil
        totalTokenUsage = AgentTokenUsage()
        lastError = nil
        activeSubagentID = nil
        revision = 0
    }

    /// The session currently displayed on the canvas: either a drilled-in subagent or `self`.
    var activeSession: AgentSessionState {
        guard let activeSubagentID,
              let subagent = findSubagent(id: activeSubagentID),
              let nested = subagent.nestedSession
        else { return self }
        return nested
    }

    /// Breadcrumb trail from the root session to the active subagent.
    var breadcrumbChain: [AgentBreadcrumbItem] {
        var items = [
            AgentBreadcrumbItem(id: "root", title: title, isRoot: true, subagentID: nil),
        ]
        if let activeSubagentID, let subagent = findSubagent(id: activeSubagentID) {
            if let parentID = subagent.parentID, let parent = findSubagent(id: parentID) {
                items.append(AgentBreadcrumbItem(id: parent.id, title: parent.name, isRoot: false, subagentID: parent.id))
            }
            items.append(AgentBreadcrumbItem(id: subagent.id, title: subagent.name, isRoot: false, subagentID: subagent.id))
        }
        return items
    }

    /// Skills currently flagged as recommended for this session.
    var recommendedSkills: [AgentSessionSkill] {
        skills.filter(\.isRecommended)
    }

    /// Number of subagents currently executing.
    var runningSubagentCount: Int {
        subagents.count(where: { $0.status == .running })
    }

    /// Number of active Swarm workers, or zero when no Swarm is active.
    var activeSwarmWorkerCount: Int {
        swarm?.activeMemberCount ?? 0
    }

    /// Looks up a subagent by identifier.
    func findSubagent(id: String) -> AgentSubagent? {
        subagents.first { $0.id == id }
    }

    /// Starts a new turn for a user prompt and marks the session as running.
    /// Reconciles server-issued turn IDs or echoed user turns into an active provisional turn
    /// rather than duplicating turns when native harnesses confirm a submitted prompt.
    @discardableResult
    func beginTurn(
        id: String = UUID().uuidString,
        userText: String,
        attachments: [AgentAttachment] = [],
        timestamp: Date = Date(),
        isStreaming: Bool = true
    ) -> String {
        let trimmedIncoming = userText.trimmingCharacters(in: .whitespacesAndNewlines)

        if let lastIndex = turns.indices.last, turns[lastIndex].isStreaming {
            let existing = turns[lastIndex]
            let trimmedExisting = existing.userText.trimmingCharacters(in: .whitespacesAndNewlines)

            // 1. Exact ID match: enrich empty userText in place instead of duplicating.
            if existing.id == id {
                if trimmedExisting.isEmpty, !trimmedIncoming.isEmpty {
                    turns[lastIndex].userText = userText
                    if title == harnessKind.displayName {
                        title = Self.deriveTitle(from: userText)
                    }
                    bumpRevision()
                }
                return existing.id
            }

            // 2. Server `turn/started` with empty userText arriving after a provisional user prompt:
            // adopt the authoritative server turn ID in place.
            if trimmedIncoming.isEmpty, !trimmedExisting.isEmpty, existing.blocks.isEmpty {
                turns[lastIndex].id = id
                bumpRevision()
                return id
            }

            // 3. Echoed `userMessage` item matching the active provisional prompt:
            // reconcile ID and attachments in place without creating a second turn.
            if !trimmedIncoming.isEmpty, trimmedIncoming == trimmedExisting, existing.blocks.isEmpty {
                turns[lastIndex].id = id
                if turns[lastIndex].userAttachments.isEmpty, !attachments.isEmpty {
                    turns[lastIndex].userAttachments = attachments
                }
                bumpRevision()
                return id
            }

            turns[lastIndex].isStreaming = false
            turns[lastIndex].completedAt = timestamp
        }

        let turn = AgentTurn(
            id: id,
            userText: userText,
            userAttachments: attachments,
            blocks: [],
            startedAt: timestamp,
            completedAt: isStreaming ? nil : timestamp,
            isStreaming: isStreaming
        )
        turns.append(turn)
        if title == harnessKind.displayName, !trimmedIncoming.isEmpty {
            title = Self.deriveTitle(from: userText)
        }
        if isStreaming {
            runState = .running
        }
        bumpRevision()
        return turn.id
    }

    /// Appends incremental Markdown text to the active streaming Markdown block or creates one.
    func appendMarkdownDelta(
        _ delta: String,
        blockID: String? = nil,
        turnID: String? = nil,
        timestamp: Date = Date()
    ) {
        guard !delta.isEmpty else { return }
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
        completeOpenThinkingBlocks(inTurnAt: turnIndex, timestamp: timestamp)
        if let blockID,
           let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }),
           case let .markdown(existing) = turns[turnIndex].blocks[blockIndex].content
        {
            turns[turnIndex].blocks[blockIndex].content = .markdown(existing + delta)
            turns[turnIndex].blocks[blockIndex].isStreaming = true
            turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
            bumpRevision()
            return
        }
        if blockID == nil,
           let lastBlockIndex = turns[turnIndex].blocks.indices.last,
           turns[turnIndex].blocks[lastBlockIndex].isStreaming,
           case let .markdown(existing) = turns[turnIndex].blocks[lastBlockIndex].content
        {
            turns[turnIndex].blocks[lastBlockIndex].content = .markdown(existing + delta)
            turns[turnIndex].blocks[lastBlockIndex].updatedAt = timestamp
            bumpRevision()
            return
        }
        let block = AgentBlock(
            id: blockID ?? UUID().uuidString,
            isStreaming: true,
            createdAt: timestamp,
            updatedAt: timestamp,
            content: .markdown(delta)
        )
        turns[turnIndex].blocks.append(block)
        bumpRevision()
    }

    /// Replaces or completes a Markdown block in the active turn.
    func setMarkdownBlock(
        _ text: String,
        blockID: String,
        turnID: String? = nil,
        isStreaming: Bool = false,
        timestamp: Date = Date()
    ) {
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
        if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }) {
            turns[turnIndex].blocks[blockIndex].content = .markdown(text)
            turns[turnIndex].blocks[blockIndex].isStreaming = isStreaming
            turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
        } else {
            let block = AgentBlock(
                id: blockID,
                isStreaming: isStreaming,
                createdAt: timestamp,
                updatedAt: timestamp,
                content: .markdown(text)
            )
            turns[turnIndex].blocks.append(block)
        }
        bumpRevision()
    }

    /// Appends incremental reasoning or thinking text to a thinking block.
    func appendThinkingDelta(
        _ delta: String,
        blockID: String? = nil,
        summary: String? = nil,
        turnID: String? = nil,
        timestamp: Date = Date()
    ) {
        applyThinkingDelta(AgentThinkingDeltaPayload(
            turnID: turnID,
            blockID: blockID,
            delta: delta,
            summary: summary,
            timestamp: timestamp
        ))
    }

    private func completeOpenThinkingBlocks(inTurnAt turnIndex: Int, timestamp: Date) {
        for blockIndex in turns[turnIndex].blocks.indices {
            guard case var .thinking(thinking) = turns[turnIndex].blocks[blockIndex].content,
                  !thinking.isComplete
            else { continue }
            thinking.isComplete = true
            let elapsed = timestamp.timeIntervalSince(turns[turnIndex].blocks[blockIndex].createdAt)
            if thinking.durationSeconds == nil, elapsed > 0.05 {
                thinking.durationSeconds = elapsed
            }
            turns[turnIndex].blocks[blockIndex].content = .thinking(thinking)
            turns[turnIndex].blocks[blockIndex].isStreaming = false
            turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
        }
    }

    private func applyThinkingDelta(_ payload: AgentThinkingDeltaPayload) {
        guard !payload.delta.isEmpty else { return }
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: payload.turnID, timestamp: payload.timestamp)
        let explicitDuration = payload.durationSeconds.flatMap { $0 > 0.05 ? $0 : nil }

        if let blockID = payload.blockID,
           let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }),
           case var .thinking(thinking) = turns[turnIndex].blocks[blockIndex].content
        {
            thinking.text += payload.delta
            if let summary = payload.summary {
                thinking.summary = summary
            }
            let elapsed = payload.timestamp.timeIntervalSince(turns[turnIndex].blocks[blockIndex].createdAt)
            if let explicitDuration {
                thinking.durationSeconds = explicitDuration
            } else if elapsed > 0.05 {
                thinking.durationSeconds = elapsed
            }
            turns[turnIndex].blocks[blockIndex].content = .thinking(thinking)
            turns[turnIndex].blocks[blockIndex].isStreaming = true
            turns[turnIndex].blocks[blockIndex].updatedAt = payload.timestamp
            bumpRevision()
            return
        }
        if payload.blockID == nil,
           let lastBlockIndex = turns[turnIndex].blocks.indices.last,
           turns[turnIndex].blocks[lastBlockIndex].isStreaming,
           case var .thinking(thinking) = turns[turnIndex].blocks[lastBlockIndex].content
        {
            thinking.text += payload.delta
            if let summary = payload.summary {
                thinking.summary = summary
            }
            let elapsed = payload.timestamp.timeIntervalSince(turns[turnIndex].blocks[lastBlockIndex].createdAt)
            if let explicitDuration {
                thinking.durationSeconds = explicitDuration
            } else if elapsed > 0.05 {
                thinking.durationSeconds = elapsed
            }
            turns[turnIndex].blocks[lastBlockIndex].content = .thinking(thinking)
            turns[turnIndex].blocks[lastBlockIndex].updatedAt = payload.timestamp
            bumpRevision()
            return
        }
        let block = AgentBlock(
            id: payload.blockID ?? UUID().uuidString,
            isStreaming: true,
            createdAt: payload.timestamp,
            updatedAt: payload.timestamp,
            content: .thinking(AgentThinkingBlock(
                text: payload.delta,
                summary: payload.summary,
                durationSeconds: explicitDuration,
                isComplete: false
            ))
        )
        turns[turnIndex].blocks.append(block)
        bumpRevision()
    }

    /// Marks a thinking block complete, preserving any harness-reported duration and avoiding `0.0` overwrites.
    func completeThinking(
        blockID: String,
        summary: String? = nil,
        durationSeconds: Double? = nil,
        turnID: String? = nil,
        timestamp: Date = Date()
    ) {
        applyThinkingCompleted(AgentThinkingCompletedPayload(
            turnID: turnID,
            blockID: blockID,
            summary: summary,
            durationSeconds: durationSeconds,
            timestamp: timestamp
        ))
    }

    private func applyThinkingCompleted(_ payload: AgentThinkingCompletedPayload) {
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: payload.turnID, timestamp: payload.timestamp)
        let explicitDuration = payload.durationSeconds.flatMap { $0 > 0.05 ? $0 : nil }

        if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == payload.blockID }),
           case var .thinking(thinking) = turns[turnIndex].blocks[blockIndex].content
        {
            if let authoritativeText = payload.text, !authoritativeText.isEmpty {
                thinking.text = authoritativeText
            }
            if let summary = payload.summary {
                thinking.summary = summary
            }
            thinking.isComplete = true
            let elapsed = payload.timestamp.timeIntervalSince(turns[turnIndex].blocks[blockIndex].createdAt)
            if let explicitDuration {
                thinking.durationSeconds = explicitDuration
            } else if let existing = thinking.durationSeconds, existing > 0.05 {
                thinking.durationSeconds = existing
            } else if elapsed > 0.05 {
                thinking.durationSeconds = elapsed
            } else {
                thinking.durationSeconds = nil
            }
            turns[turnIndex].blocks[blockIndex].content = .thinking(thinking)
            turns[turnIndex].blocks[blockIndex].isStreaming = false
            turns[turnIndex].blocks[blockIndex].updatedAt = payload.timestamp
            bumpRevision()
            return
        }

        // Allow authoritative thinking completion without a prior delta (e.g. Companion rollout replay).
        guard let authoritativeText = payload.text, !authoritativeText.isEmpty else { return }
        let block = AgentBlock(
            id: payload.blockID,
            isStreaming: false,
            createdAt: payload.timestamp,
            updatedAt: payload.timestamp,
            content: .thinking(AgentThinkingBlock(
                text: authoritativeText,
                summary: payload.summary,
                durationSeconds: explicitDuration,
                isComplete: true
            ))
        )
        turns[turnIndex].blocks.append(block)
        bumpRevision()
    }

    /// Inserts or updates a tool call block and aggregates any diff or changed file paths.
    func upsertToolCall(_ toolCall: AgentToolCall, turnID: String? = nil, timestamp: Date = Date()) {
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
        let blockID = "tool:\(toolCall.id)"
        let streaming = toolCall.status == .running || toolCall.status == .awaitingApproval
        if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }) {
            turns[turnIndex].blocks[blockIndex].content = .toolCall(toolCall)
            turns[turnIndex].blocks[blockIndex].isStreaming = streaming
            turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
        } else {
            let block = AgentBlock(
                id: blockID,
                isStreaming: streaming,
                createdAt: timestamp,
                updatedAt: timestamp,
                content: .toolCall(toolCall)
            )
            turns[turnIndex].blocks.append(block)
        }
        if toolCall.category == .edit {
            for path in toolCall.filePaths where !path.isEmpty {
                recordFileChange(
                    AgentFileChange(
                        path: path,
                        changeKind: .modified,
                        latestDiff: toolCall.diff,
                        updatedAt: timestamp
                    )
                )
            }
        }
        bumpRevision()
    }

    /// Inserts or updates a diff block and updates the aggregated changed-files list.
    func upsertDiff(_ diff: AgentFileDiff, turnID: String? = nil, timestamp: Date = Date()) {
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
        let blockID = "diff:\(diff.id)"
        if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }) {
            turns[turnIndex].blocks[blockIndex].content = .diff(diff)
            turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
        } else {
            let block = AgentBlock(
                id: blockID,
                isStreaming: false,
                createdAt: timestamp,
                updatedAt: timestamp,
                content: .diff(diff)
            )
            turns[turnIndex].blocks.append(block)
        }
        recordFileChange(
            AgentFileChange(
                path: diff.path,
                changeKind: diff.changeKind,
                additions: diff.additions,
                deletions: diff.deletions,
                latestDiff: diff.unifiedDiff,
                updatedAt: timestamp
            )
        )
        bumpRevision()
    }

    /// Inserts or updates a subagent node and optionally places an inline card in the active turn.
    /// Deduplicates by `id`, by non-empty `conversationID`, and correlates placeholder `invoke_subagent`
    /// nodes with discovered child conversation descriptors.
    @discardableResult
    func upsertSubagent(
        _ summary: AgentSubagentSummary,
        addTimelineCard: Bool = true,
        turnID: String? = nil,
        timestamp: Date = Date()
    ) -> AgentSubagent {
        let matched = findMatchingSubagent(for: summary)
        let node: AgentSubagent
        var changed = false

        if let existing = matched {
            let before = existing.summary
            existing.parentID = summary.parentID ?? existing.parentID
            if !summary.name.isEmpty, !existing.id.hasPrefix("swarm:") || summary.id.hasPrefix("swarm:") {
                existing.name = summary.name
            }
            if let role = summary.role {
                existing.role = role
            }
            if let model = summary.modelName {
                existing.modelName = model
            }
            existing.status = summary.status
            if let activity = summary.currentActivity {
                existing.currentActivity = activity
            }
            if summary.stepCount > existing.stepCount {
                existing.stepCount = summary.stepCount
            }
            if let path = summary.transcriptPath {
                existing.transcriptPath = path
            }
            if let conversationID = summary.conversationID {
                existing.conversationID = conversationID
            }
            if existing.summary != before {
                existing.updatedAt = timestamp
                changed = true
            }
            node = existing
        } else {
            let created = AgentSubagent(
                id: summary.id,
                parentID: summary.parentID,
                name: summary.name,
                role: summary.role,
                modelName: summary.modelName,
                harnessKind: summary.harnessKind,
                status: summary.status,
                currentActivity: summary.currentActivity,
                stepCount: summary.stepCount,
                transcriptPath: summary.transcriptPath,
                conversationID: summary.conversationID,
                updatedAt: timestamp
            )
            subagents.append(created)
            node = created
            changed = true
        }

        if addTimelineCard {
            let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
            let blockID = "subagent:\(node.id)"
            let ref = node.reference
            if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }) {
                if turns[turnIndex].blocks[blockIndex].content != .subagentRef(ref)
                    || turns[turnIndex].blocks[blockIndex].isStreaming != (node.status == .running)
                {
                    turns[turnIndex].blocks[blockIndex].content = .subagentRef(ref)
                    turns[turnIndex].blocks[blockIndex].isStreaming = node.status == .running
                    turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
                    changed = true
                }
            } else {
                let block = AgentBlock(
                    id: blockID,
                    isStreaming: node.status == .running,
                    createdAt: timestamp,
                    updatedAt: timestamp,
                    content: .subagentRef(ref)
                )
                turns[turnIndex].blocks.append(block)
                changed = true
            }
        } else if changed {
            // Keep any existing inline timeline card synced with correlated status / conversationID.
            let blockID = "subagent:\(node.id)"
            let ref = node.reference
            for turnIndex in turns.indices {
                if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }) {
                    turns[turnIndex].blocks[blockIndex].content = .subagentRef(ref)
                    turns[turnIndex].blocks[blockIndex].isStreaming = node.status == .running
                    turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
                }
            }
        }
        if changed {
            bumpRevision()
        }
        return node
    }

    private func findMatchingSubagent(for summary: AgentSubagentSummary) -> AgentSubagent? {
        if let direct = findSubagent(id: summary.id) {
            return direct
        }
        if let convID = summary.conversationID, !convID.isEmpty {
            if let byConv = subagents.first(where: { $0.conversationID == convID || $0.id == convID }) {
                return byConv
            }
        }
        // Correlate a discovered subagent (with real conversationID + transcriptPath) back to an earlier
        // placeholder created from an `invoke_subagent` tool call lacking a conversationID.
        if let path = summary.transcriptPath, !path.isEmpty {
            let incomingName = summary.name.lowercased()
            let incomingRole = summary.role?.lowercased()
            return subagents.first { existing in
                existing.transcriptPath == nil
                    && existing.conversationID == nil
                    && existing.harnessKind == summary.harnessKind
                    && (
                        existing.name.lowercased() == incomingName
                            || (incomingRole != nil && existing.role?.lowercased() == incomingRole)
                    )
            }
        }
        return nil
    }

    /// Updates the active checklist and places or refreshes a plan block in the active turn.
    func updatePlan(_ checklist: AgentPlanChecklist, turnID: String? = nil, timestamp: Date = Date()) {
        activePlan = checklist.items
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
        let blockID = "plan:\(turns[turnIndex].id)"
        if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }) {
            turns[turnIndex].blocks[blockIndex].content = .planChecklist(checklist)
            turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
        } else {
            let block = AgentBlock(
                id: blockID,
                isStreaming: false,
                createdAt: timestamp,
                updatedAt: timestamp,
                content: .planChecklist(checklist)
            )
            turns[turnIndex].blocks.append(block)
        }
        bumpRevision()
    }

    /// Adds a media or document artifact card to the active turn.
    func addMediaArtifact(_ artifact: AgentMediaArtifact, turnID: String? = nil, timestamp: Date = Date()) {
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
        let blockID = "artifact:\(artifact.id)"
        if let blockIndex = turns[turnIndex].blocks.lastIndex(where: { $0.id == blockID }) {
            turns[turnIndex].blocks[blockIndex].content = .mediaArtifact(artifact)
            turns[turnIndex].blocks[blockIndex].updatedAt = timestamp
        } else {
            let block = AgentBlock(
                id: blockID,
                isStreaming: false,
                createdAt: timestamp,
                updatedAt: timestamp,
                content: .mediaArtifact(artifact)
            )
            turns[turnIndex].blocks.append(block)
        }
        bumpRevision()
    }

    /// Adds a system notice block to the active turn.
    func addSystemNotice(_ notice: AgentSystemNotice, turnID: String? = nil, timestamp: Date = Date()) {
        let turnIndex = ensureActiveTurnIndex(preferredTurnID: turnID, timestamp: timestamp)
        let block = AgentBlock(
            id: UUID().uuidString,
            isStreaming: false,
            createdAt: timestamp,
            updatedAt: timestamp,
            content: .systemNotice(notice)
        )
        turns[turnIndex].blocks.append(block)
        bumpRevision()
    }

    /// Completes the active turn and transitions the session out of `.running`.
    func finishTurn(
        turnID: String? = nil,
        tokenUsage: AgentTokenUsage? = nil,
        errorMessage: String? = nil,
        timestamp: Date = Date()
    ) {
        if let turnIndex = resolveTurnIndex(preferredTurnID: turnID) {
            turns[turnIndex].isStreaming = false
            turns[turnIndex].completedAt = timestamp
            for blockIndex in turns[turnIndex].blocks.indices {
                turns[turnIndex].blocks[blockIndex].isStreaming = false
                if case var .thinking(thinking) = turns[turnIndex].blocks[blockIndex].content, !thinking.isComplete {
                    thinking.isComplete = true
                    turns[turnIndex].blocks[blockIndex].content = .thinking(thinking)
                }
            }
            if let tokenUsage {
                turns[turnIndex].tokenUsage = tokenUsage
                totalTokenUsage += tokenUsage
            }
        } else if let tokenUsage {
            totalTokenUsage += tokenUsage
        }
        if let errorMessage {
            lastError = errorMessage
            runState = .error(errorMessage)
        } else if pendingPrompt == nil {
            runState = .idle
        }
        bumpRevision()
    }

    /// Applies a batch of normalized events while triggering at most one observation revision bump.
    func applyEvents(_ events: [AgentNormalizedEvent]) {
        guard !events.isEmpty else { return }
        let wasSuppressing = isSuppressingRevisionBumps
        isSuppressingRevisionBumps = true
        defer {
            isSuppressingRevisionBumps = wasSuppressing
            if !wasSuppressing, hasDeferredRevisionBump {
                hasDeferredRevisionBump = false
                revision &+= 1
            }
        }
        for event in events {
            applyEvent(event)
        }
    }

    /// Applies one normalized adapter event to the session state.
    func applyEvent(_ event: AgentNormalizedEvent) {
        switch event {
        case let .sessionMetadata(metadata):
            if let externalID = metadata.externalSessionID {
                externalSessionID = externalID
            }
            if let path = metadata.transcriptPath {
                transcriptPath = path
            }
            if let title = metadata.title, !title.isEmpty {
                self.title = title
            }
            if let model = metadata.modelName, !model.isEmpty {
                modelName = model
            }
            if let models = metadata.availableModels, !models.isEmpty {
                availableModels = models
            }
            if let effort = metadata.reasoningEffort {
                reasoningEffort = effort
            }
            if let policy = metadata.approvalPolicy {
                approvalPolicy = policy
            }
            if let mode = metadata.connectionMode {
                self.mode = mode
            }
            if let commands = metadata.slashCommands, !commands.isEmpty {
                mergeSlashCommands(commands)
            }
            bumpRevision()

        case let .turnStarted(payload):
            beginTurn(
                id: payload.turnID,
                userText: payload.userText,
                attachments: payload.attachments,
                timestamp: payload.timestamp,
                isStreaming: payload.isStreaming
            )

        case let .markdownDelta(payload):
            appendMarkdownDelta(payload.delta, blockID: payload.blockID, turnID: payload.turnID, timestamp: payload.timestamp)
            scanSkillRecommendations(in: payload.delta)

        case let .markdownCompleted(payload):
            setMarkdownBlock(
                payload.text,
                blockID: payload.blockID,
                turnID: payload.turnID,
                isStreaming: false,
                timestamp: payload.timestamp
            )
            scanSkillRecommendations(in: payload.text)

        case let .thinkingDelta(payload):
            applyThinkingDelta(payload)

        case let .thinkingCompleted(payload):
            applyThinkingCompleted(payload)

        case let .toolCallUpdated(turnID, toolCall, timestamp):
            upsertToolCall(toolCall, turnID: turnID, timestamp: timestamp)

        case let .diffRecorded(turnID, diff, timestamp):
            upsertDiff(diff, turnID: turnID, timestamp: timestamp)

        case let .subagentUpdated(payload):
            upsertSubagent(
                payload.summary,
                addTimelineCard: payload.addTimelineCard,
                turnID: payload.turnID,
                timestamp: payload.timestamp
            )

        case let .swarmUpdated(swarmState):
            let swarmChanged = swarm != swarmState
            swarm = swarmState
            syncSwarmMembersIntoSubagents(swarmState)
            if swarmChanged {
                bumpRevision()
            }

        case let .planUpdated(turnID, checklist, timestamp):
            updatePlan(checklist, turnID: turnID, timestamp: timestamp)

        case let .mediaArtifactAdded(turnID, artifact, timestamp):
            addMediaArtifact(artifact, turnID: turnID, timestamp: timestamp)

        case let .systemNotice(turnID, notice, timestamp):
            addSystemNotice(notice, turnID: turnID, timestamp: timestamp)
            scanSkillRecommendations(in: notice.message)

        case let .pendingPromptChanged(prompt):
            pendingPrompt = prompt
            if prompt != nil {
                runState = .awaitingInput
            } else if turns.last?.isStreaming == true {
                runState = .running
            } else if case .awaitingInput = runState {
                runState = .idle
            }
            bumpRevision()

        case let .tokenUsageRecorded(turnID, usage):
            if let turnIndex = resolveTurnIndex(preferredTurnID: turnID) {
                if let existing = turns[turnIndex].tokenUsage {
                    turns[turnIndex].tokenUsage = existing + usage
                } else {
                    turns[turnIndex].tokenUsage = usage
                }
            }
            totalTokenUsage += usage
            bumpRevision()

        case let .totalTokenUsageUpdated(turnID, turnUsage, sessionTotal):
            if let turnUsage, let turnIndex = resolveTurnIndex(preferredTurnID: turnID) {
                turns[turnIndex].tokenUsage = turnUsage
            }
            if totalTokenUsage != sessionTotal {
                totalTokenUsage = sessionTotal
                bumpRevision()
            }

        case let .turnCompleted(payload):
            finishTurn(
                turnID: payload.turnID,
                tokenUsage: payload.usage,
                errorMessage: payload.errorMessage,
                timestamp: payload.timestamp
            )

        case let .runStateChanged(newState):
            runState = newState
            if case let .error(message) = newState {
                lastError = message
            }
            bumpRevision()

        case let .batch(events):
            applyEvents(events)
        }
    }

    /// Merges newly discovered slash commands without duplicating existing names.
    func mergeSlashCommands(_ incoming: [AgentSlashCommand]) {
        var existingByName = Dictionary(uniqueKeysWithValues: slashCommands.map { ($0.name.lowercased(), $0) })
        for command in incoming {
            existingByName[command.name.lowercased()] = command
        }
        slashCommands = existingByName.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Marks matching discovered skills as recommended based on model or system text.
    func scanSkillRecommendations(in text: String) {
        guard !skills.isEmpty, !text.isEmpty else { return }
        let matched = SkillDiscovery.matchRecommendedSkills(in: text, knownSkills: skills)
        guard !matched.isEmpty else { return }
        var changed = false
        for index in skills.indices {
            if let reason = matched[skills[index].name], !skills[index].isRecommended {
                skills[index].isRecommended = true
                skills[index].recommendationReason = reason
                changed = true
            }
        }
        if changed {
            bumpRevision()
        }
    }

    /// Exports the full session timeline as clean GitHub-flavored Markdown.
    func exportMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("")
        for turn in turns {
            if !turn.userText.isEmpty {
                lines.append("## User")
                lines.append("")
                lines.append(turn.userText)
                lines.append("")
            }
            lines.append("## \(harnessKind.displayName)")
            lines.append("")
            for block in turn.blocks {
                switch block.content {
                case let .markdown(text):
                    lines.append(text)
                    lines.append("")
                case let .thinking(thinking):
                    lines.append("<details><summary>Thinking</summary>")
                    lines.append("")
                    lines.append(thinking.text)
                    lines.append("")
                    lines.append("</details>")
                    lines.append("")
                case let .toolCall(call):
                    lines.append("- **\(call.name)**: \(call.summary) (`\(call.status.rawValue)`)")
                case let .diff(diff):
                    lines.append("### Diff: `\(diff.path)` (+\(diff.additions)/-\(diff.deletions))")
                    lines.append("```diff")
                    lines.append(diff.unifiedDiff)
                    lines.append("```")
                    lines.append("")
                case let .subagentRef(ref):
                    lines.append("- Subagent **\(ref.name)** (`\(ref.status.rawValue)`): \(ref.currentActivity ?? ref.role ?? "")")
                case let .planChecklist(plan):
                    if let title = plan.title {
                        lines.append("### \(title)")
                    }
                    for item in plan.items {
                        let mark = item.status == .done ? "x" : " "
                        lines.append("- [\(mark)] \(item.title)")
                    }
                    lines.append("")
                case let .mediaArtifact(artifact):
                    lines.append("- Artifact: **\(artifact.title)** (\(artifact.path ?? artifact.url ?? ""))")
                case let .systemNotice(notice):
                    lines.append("> [!NOTE] \(notice.title ?? notice.level.rawValue): \(notice.message)")
                    lines.append("")
                }
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    // MARK: - Private helpers

    private func bumpRevision() {
        if isSuppressingRevisionBumps {
            hasDeferredRevisionBump = true
        } else {
            revision &+= 1
        }
    }

    private func resolveTurnIndex(preferredTurnID: String?) -> Int? {
        if let preferredTurnID, let match = turns.lastIndex(where: { $0.id == preferredTurnID }) {
            return match
        }
        return turns.indices.last
    }

    private func ensureActiveTurnIndex(preferredTurnID: String?, timestamp: Date) -> Int {
        if let preferredTurnID, let match = turns.lastIndex(where: { $0.id == preferredTurnID }) {
            return match
        }
        if let lastIndex = turns.indices.last {
            return lastIndex
        }
        let turn = AgentTurn(
            id: preferredTurnID ?? UUID().uuidString,
            userText: "",
            startedAt: timestamp,
            isStreaming: true
        )
        turns.append(turn)
        return turns.count - 1
    }

    private func recordFileChange(_ change: AgentFileChange) {
        if let index = changedFiles.firstIndex(where: { $0.path == change.path }) {
            var updated = changedFiles[index]
            updated.changeKind = change.changeKind
            updated.additions += change.additions
            updated.deletions += change.deletions
            if let diff = change.latestDiff {
                updated.latestDiff = diff
            }
            updated.updatedAt = change.updatedAt
            changedFiles[index] = updated
        } else {
            changedFiles.append(change)
        }
    }

    private func syncSwarmMembersIntoSubagents(_ swarmState: AgentSwarmState) {
        for member in swarmState.members {
            let summary = AgentSubagentSummary(
                id: "swarm:\(member.name)",
                parentID: nil,
                name: member.name,
                role: member.role,
                modelName: member.model,
                harnessKind: harnessKind,
                status: member.status,
                currentActivity: member.lastPost,
                stepCount: 0,
                transcriptPath: member.transcriptPath,
                conversationID: member.conversationID
            )
            upsertSubagent(summary, addTimelineCard: false)
        }
    }

    private static func deriveTitle(from prompt: String) -> String {
        let firstLine = prompt
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? prompt
        let cleaned = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > 64 else { return cleaned }
        return String(cleaned.prefix(63)) + "…"
    }
}
