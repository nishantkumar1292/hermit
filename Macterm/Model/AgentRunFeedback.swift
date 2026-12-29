import Foundation

/// A tool event describes a request. Only the pane can tell us whether the agent still runs.
enum AgentRunFeedback: Equatable {
    case working
    case failed
    case noReply

    static func status(for turn: AgentHistory.Turn, execution: TerminalExecutionState, failed: Bool) -> Self? {
        if failed { return .failed }
        if execution == .running, turn.durationMS == nil { return .working }
        if !turn.isTask, !turn.prompt.isEmpty, turn.steps.allSatisfy(\.text.isEmpty) { return .noReply }
        return nil
    }

    /// Match only the launch instruction for this pane. A user can paste the same words into a later turn.
    static func handoffTitle(for transcript: AgentHistory.Transcript, step: AgentTaskStep?, path: String?) -> String? {
        guard !transcript.partial, let path, let step, step.source != nil, step.target == transcript.source.kind,
              transcript.turns.first?.prompt == "Read the handoff in \(path) and follow the next step. If you cannot read it, tell me."
        else { return nil }
        return step.title
    }
}
