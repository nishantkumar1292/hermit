import Foundation

/// The status that the sidebar and the tab switcher show. The CLI still
/// reports the three states of `TerminalExecutionState`.
///
/// The cases are in rank order, lowest first, so `max()` gives the state that
/// a tab shows. Needs You is above Running because it requires an answer.
/// Failed is above Done, so a split where one pane failed and one passed shows
/// the failure.
enum TabStatus: Int, CaseIterable, Comparable {
    /// No work or request.
    case idle
    /// A run ended while the user did not look (`TerminalExecutionState.done`).
    case done
    /// Claude sent an idle reminder after a reply. No answer is required.
    case waiting
    /// A run ended with an OSC 9;4 ERROR (`Pane.completionFailed`).
    case failed
    /// A run is in progress (`TerminalExecutionState.running`).
    case running
    /// An agent waits for an answer (`Pane.awaitingInput`).
    case needsYou

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// The status of one pane. The flag of an open question wins over every
    /// state of the tracker, because the flag is independent of it.
    @MainActor
    init(pane: Pane) {
        if pane.awaitingInput {
            self = .needsYou
            return
        }
        switch pane.executionState {
        case .running: self = .running
        case .done where pane.completionFailed: self = .failed
        case .done: self = pane.waitingForPrompt ? .waiting : .done
        case .idle: self = pane.waitingForPrompt ? .waiting : .idle
        }
    }

    /// Keep requests and running tabs visible together. On collapse,
    /// include failures or, if no run failed, unread completions.
    static func projectCounts(_ statuses: [TabStatus], isExpanded: Bool) -> [RollUp] {
        var kinds: [TabStatus] = [.needsYou, .running]
        if !isExpanded {
            kinds.append(.waiting)
            kinds.append(statuses.contains(.failed) ? .failed : .done)
        }
        return kinds.compactMap { status in
            let count = statuses.count(where: { $0 == status })
            return count > 0 ? RollUp(status: status, count: count) : nil
        }
    }

    struct RollUp: Equatable {
        let status: TabStatus
        let count: Int
    }
}

/// Claude Code sends separate OSC 777 messages for a request and for
/// a reminder after a reply. Only a request belongs in Agent Inbox.
///
/// Measured on Claude Code 2.1.326 under a pty. A permission prompt and an
/// AskUserQuestion send the same body, about 6 s after Claude stops (its
/// OSC 9;4 progress goes at once). A turn that ends normally sends nothing.
/// After 60 s with no input, Claude sends `Claude is waiting for your input`.
/// A notification has no type field. The body text is the only signal.
enum ClaudeCodeNotice {
    /// The start of the body that a permission prompt and a question send.
    static let answerRequestPrefix = "Claude needs your permission"

    static func isIdleReminder(body: String) -> Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines) == "Claude is waiting for your input"
    }

    /// Whether a notification body says that Claude waits for an answer.
    static func asksForAnswer(body: String) -> Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(answerRequestPrefix)
    }
}
