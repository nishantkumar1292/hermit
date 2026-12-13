import Foundation

/// Pure mapper from the canonical `AgentSessionState` into the read-only
/// `CanvasDocumentSnapshot` consumed by `AgentCanvasWebView`.
@MainActor
enum AgentCanvasSnapshotMapper {
    /// Builds a snapshot for the currently focused view (either the root session
    /// or the drilled-in subagent transcript).
    static func snapshot(from root: AgentSessionState) -> CanvasDocumentSnapshot {
        let activeSubagent = root.activeSubagentID.flatMap { root.findSubagent(id: $0) }
        let displayed = root.activeSession
        let subagentName = activeSubagent?.name

        let turns = displayed.turns.map(mapTurn)
        let activePlan = displayed.activePlan.map(mapPlanStep)
        let recommendedSkills = displayed.recommendedSkills.map { skill in
            CanvasSkillBadge(
                name: skill.name,
                description: skill.description,
                source: skill.source.rawValue,
                isRecommended: skill.isRecommended
            )
        }

        // Only attach the root swarm overview banner when viewing the root session.
        let swarmSummary: CanvasSwarmSummary? = activeSubagent == nil
            ? root.swarm.map(mapSwarmSummary)
            : nil

        return CanvasDocumentSnapshot(
            sessionID: displayed.id.uuidString,
            workingDirectory: displayed.workingDirectory,
            title: displayed.title,
            harnessKind: displayed.harnessKind.shortName,
            runState: mapRunState(displayed.runState),
            activeSubagentName: subagentName,
            turns: turns,
            activePlan: activePlan,
            recommendedSkills: recommendedSkills,
            swarmSummary: swarmSummary
        )
    }

    private static func boundedPreview(_ text: String?, limit: Int) -> String? {
        guard let text, text.count > limit else { return text }
        let suffix = "\n… [truncated]"
        return String(text.prefix(max(0, limit - suffix.count))) + suffix
    }

    static func mapRunState(_ state: AgentRunState) -> CanvasRunState {
        switch state {
        case .idle:
            .idle
        case .running:
            .running
        case .awaitingInput:
            .awaitingInput
        case let .error(message):
            .error(message)
        }
    }

    static func mapTurn(_ turn: AgentTurn) -> CanvasTurn {
        let prompt = turn.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep role stable across streaming start so token 1 patches cleanly instead
        // of flipping `.user` -> `.assistant` and forcing a full turn re-render.
        let role: CanvasTurnRole = (turn.blocks.isEmpty && !turn.isStreaming && !prompt.isEmpty) ? .user : .assistant
        let attachments = turn.userAttachments.map { item in
            CanvasAttachment(
                id: item.id,
                name: item.displayName,
                path: item.path,
                mimeType: item.mimeType,
                kind: mapAttachmentKind(item)
            )
        }
        let usage = turn.tokenUsage.map { usage in
            CanvasTokenUsage(
                inputTokens: usage.inputTokens > 0 ? usage.inputTokens : nil,
                outputTokens: usage.outputTokens > 0 ? usage.outputTokens : nil,
                cachedTokens: usage.cachedInputTokens > 0 ? usage.cachedInputTokens : nil,
                costUSD: usage.costUSD
            )
        }
        return CanvasTurn(
            id: turn.id,
            role: role,
            userPrompt: prompt.isEmpty ? nil : turn.userText,
            attachments: attachments,
            blocks: turn.blocks.map(mapBlock),
            timestamp: turn.startedAt,
            isStreaming: turn.isStreaming,
            tokenUsage: usage
        )
    }

    static func mapBlock(_ block: AgentBlock) -> CanvasBlock {
        CanvasBlock(
            id: block.id,
            isStreaming: block.isStreaming,
            kind: mapBlockContent(block.content)
        )
    }

    static func mapBlockContent(_ content: AgentBlockContent) -> CanvasBlockKind {
        switch content {
        case let .markdown(text):
            .markdown(text: text)
        case let .thinking(thinking):
            .thinking(
                text: thinking.text,
                summary: thinking.summary,
                durationSeconds: thinking.durationSeconds,
                isComplete: thinking.isComplete
            )
        case let .toolCall(call):
            .toolCall(CanvasToolCall(
                id: call.id,
                name: call.name,
                category: mapToolCategory(call.category),
                summary: call.summary,
                input: boundedPreview(call.inputPreview, limit: 4000),
                output: boundedPreview(call.outputPreview, limit: 12000),
                status: mapWorkStatus(call.status),
                durationSeconds: call.durationSeconds,
                exitCode: call.exitCode,
                filePath: call.filePaths.first,
                filePaths: call.filePaths,
                diff: boundedPreview(call.diff, limit: 24000)
            ))
        case let .diff(diff):
            .diff(CanvasDiff(
                filePath: diff.path,
                unifiedDiff: diff.unifiedDiff,
                additions: diff.additions,
                deletions: diff.deletions,
                language: diff.language,
                changeKind: diff.changeKind.rawValue
            ))
        case let .subagentRef(ref):
            .subagentRef(CanvasSubagentRef(
                id: ref.subagentID,
                name: ref.name,
                role: ref.role,
                harnessKind: ref.harnessKind.shortName,
                modelName: ref.modelName,
                status: mapSubagentStatus(ref.status),
                currentActivity: ref.currentActivity,
                stepCount: ref.stepCount
            ))
        case let .planChecklist(checklist):
            .planChecklist(
                title: checklist.title,
                steps: checklist.items.map(mapPlanStep)
            )
        case let .mediaArtifact(artifact):
            .mediaArtifact(CanvasMediaArtifact(
                path: artifact.path,
                url: artifact.url,
                title: artifact.title,
                mimeType: artifact.mimeType,
                kind: mapMediaKind(artifact.kind),
                summary: artifact.summary
            ))
        case let .systemNotice(notice):
            .systemNotice(
                level: mapNoticeLevel(notice.level),
                title: notice.title,
                message: notice.message
            )
        }
    }

    static func mapPlanStep(_ item: AgentPlanItem) -> CanvasPlanStep {
        let status: CanvasPlanStepStatus = switch item.status {
        case .pending: .pending
        case .inProgress: .inProgress
        case .done: .done
        case .skipped: .skipped
        case .failed: .failed
        }
        return CanvasPlanStep(id: item.id, title: item.title, status: status)
    }

    static func mapSwarmSummary(_ swarm: AgentSwarmState) -> CanvasSwarmSummary {
        let members = swarm.members.map { member in
            CanvasSwarmMemberChip(
                id: "swarm:\(member.name)",
                name: member.name,
                role: member.role,
                modelName: member.model,
                status: mapSubagentStatus(member.status)
            )
        }
        return CanvasSwarmSummary(
            title: swarm.title,
            goal: swarm.goal.isEmpty ? nil : swarm.goal,
            activeWorkerCount: swarm.activeMemberCount,
            totalWorkerCount: swarm.members.count,
            members: members
        )
    }

    private static func mapToolCategory(_ category: AgentToolCategory) -> CanvasToolCategory {
        switch category {
        case .read: .read
        case .search: .search
        case .edit: .edit
        case .command: .command
        case .web: .web
        case .mcp: .mcp
        case .subagent,
             .other: .other
        }
    }

    private static func mapWorkStatus(_ status: AgentWorkStatus) -> CanvasToolStatus {
        switch status {
        case .running,
             .awaitingApproval: .running
        case .succeeded: .succeeded
        case .failed: .failed
        }
    }

    private static func mapSubagentStatus(_ status: AgentSubagentStatus) -> CanvasSubagentStatus {
        switch status {
        case .running: .running
        case .waiting: .waiting
        case .done: .done
        case .failed: .failed
        }
    }

    private static func mapMediaKind(_ kind: AgentMediaArtifact.Kind) -> CanvasMediaKind {
        switch kind {
        case .image: .image
        case .video: .video
        case .audio: .audio
        case .pdf: .pdf
        case .htmlWidget: .html
        case .markdownDoc: .document
        case .other: .other
        }
    }

    private static func mapAttachmentKind(_ item: AgentAttachment) -> CanvasMediaKind {
        switch item.kind {
        case .image:
            return .image
        case .media:
            let inferred = AgentMediaArtifact.Kind.infer(path: item.path, mimeType: item.mimeType)
            return mapMediaKind(inferred)
        case .file:
            let inferred = AgentMediaArtifact.Kind.infer(path: item.path, mimeType: item.mimeType)
            return mapMediaKind(inferred)
        }
    }

    private static func mapNoticeLevel(_ level: AgentNoticeLevel) -> CanvasNoticeLevel {
        switch level {
        case .info: .info
        case .tip,
             .skillRecommendation: .tip
        case .warning: .warning
        case .error: .error
        }
    }
}
