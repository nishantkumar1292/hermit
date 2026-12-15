import Foundation
@testable import Macterm
import Testing

/// Pins the source-precedence rules behind the tab activity indicator.
/// Foreground/progress are authoritative; output may start or sustain only
/// under the guarded interaction and submission rules exercised below.
struct TerminalExecutionTrackerTests {
    @Test
    func markTerminalActivity_fromIdleWithoutInteraction_staysIdle() {
        var tracker = TerminalExecutionTracker()
        let state = tracker.markTerminalActivity(at: Date(timeIntervalSince1970: 1), currentState: .idle)
        #expect(state == .idle)
    }

    @Test
    func markTerminalActivity_fromIdleWithInteraction_startsRun() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        let state = tracker.markTerminalActivity(at: Date(timeIntervalSince1970: 1), currentState: .idle)
        #expect(state == .running)
    }

    @Test
    func markTerminalActivity_fromDone_doesNotReturnToRunning() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        var state = tracker.markTerminalActivity(at: Date(timeIntervalSince1970: 100), currentState: .idle)
        state = tracker.settleIfQuiet(now: Date(timeIntervalSince1970: 103), quietInterval: 3, currentState: state)
        state = tracker.markTerminalActivity(at: Date(timeIntervalSince1970: 110), currentState: state)
        #expect(state == .done)
    }

    @Test
    func markTerminalActivity_fromRunning_keepsAliveAndRefreshesTimestamp() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        let start = Date(timeIntervalSince1970: 100)
        var state = tracker.markTerminalActivity(at: start, currentState: .idle)
        state = tracker.markTerminalActivity(at: start.addingTimeInterval(2), currentState: state)
        state = tracker.settleIfQuiet(now: start.addingTimeInterval(3), quietInterval: 3, currentState: state)
        #expect(state == .running)
        state = tracker.settleIfQuiet(now: start.addingTimeInterval(5), quietInterval: 3, currentState: state)
        #expect(state == .done)
    }

    @Test
    func markOutputActivity_growthStartsOnlyAfterInteraction() {
        var tracker = TerminalExecutionTracker()
        var state = tracker.markOutputActivity(totalRows: 10, at: Date(timeIntervalSince1970: 1), currentState: .idle)
        state = tracker.markOutputActivity(totalRows: 20, at: Date(timeIntervalSince1970: 2), currentState: state)
        #expect(state == .idle)

        tracker.recordUserInteraction()
        state = tracker.markOutputActivity(totalRows: 30, at: Date(timeIntervalSince1970: 3), currentState: state)
        #expect(state == .running)
    }

    @Test
    func markOutputActivity_nonGrowthOnlySustainsActivityRun() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        let start = Date(timeIntervalSince1970: 100)
        var state = tracker.markOutputActivity(totalRows: 10, at: start, currentState: .idle)
        state = tracker.markOutputActivity(totalRows: 10, at: start.addingTimeInterval(1), currentState: state)
        #expect(state == .idle)

        state = tracker.markTerminalActivity(at: start.addingTimeInterval(2), currentState: state)
        state = tracker.markOutputActivity(totalRows: 10, at: start.addingTimeInterval(4), currentState: state)
        state = tracker.settleIfQuiet(now: start.addingTimeInterval(6), quietInterval: 3, currentState: state)
        #expect(state == .running)
        state = tracker.settleIfQuiet(now: start.addingTimeInterval(7), quietInterval: 3, currentState: state)
        #expect(state == .done)
    }

    @Test
    func markOutputActivity_growthDoesNotDemoteCanonicalForegroundRun() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        var state = tracker.refreshForeground(
            name: "sleep", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: .idle
        )
        #expect(state == .running)

        state = tracker.markOutputActivity(totalRows: 10, at: Date(timeIntervalSince1970: 1), currentState: state)
        state = tracker.markOutputActivity(totalRows: 20, at: Date(timeIntervalSince1970: 2), currentState: state)
        state = tracker.settleIfQuiet(now: Date(timeIntervalSince1970: 30), quietInterval: 3, currentState: state)
        #expect(state == .running)

        state = tracker.refreshForeground(
            name: "zsh", pid: 43, foregroundIsShell: true, terminalInputIsRaw: false, currentState: state
        )
        #expect(state == .done)
    }

    @Test
    func markOutputActivity_doesNotResurrectDoneOrReplaceProgress() {
        var doneTracker = TerminalExecutionTracker()
        doneTracker.recordUserInteraction()
        var doneState = doneTracker.markTerminalActivity(at: Date(timeIntervalSince1970: 1), currentState: .idle)
        doneState = doneTracker.settleIfQuiet(
            now: Date(timeIntervalSince1970: 4), quietInterval: 3, currentState: doneState
        )
        _ = doneTracker.markOutputActivity(totalRows: 10, at: Date(timeIntervalSince1970: 5), currentState: doneState)
        doneState = doneTracker.markOutputActivity(
            totalRows: 20, at: Date(timeIntervalSince1970: 6), currentState: doneState
        )
        #expect(doneState == .done)

        var progressTracker = TerminalExecutionTracker()
        progressTracker.recordUserInteraction()
        var progressState = progressTracker.markProgressStarted(currentState: .idle)
        _ = progressTracker.markOutputActivity(
            totalRows: 10, at: Date(timeIntervalSince1970: 1), currentState: progressState
        )
        progressState = progressTracker.markOutputActivity(
            totalRows: 20, at: Date(timeIntervalSince1970: 2), currentState: progressState
        )
        progressState = progressTracker.settleIfQuiet(
            now: Date(timeIntervalSince1970: 100), quietInterval: 3, currentState: progressState
        )
        #expect(progressState == .running)
    }

    @Test
    func rawForegroundCannotStartButCanonicalRunDemotesAndSettles() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        var state = tracker.refreshForeground(
            name: "pi", pid: 42, foregroundIsShell: false, terminalInputIsRaw: true, currentState: .idle
        )
        #expect(state == .idle)

        state = tracker.refreshForeground(
            name: "pi", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: state
        )
        #expect(state == .idle)
        state = tracker.refreshForeground(
            name: "pi", pid: 43, foregroundIsShell: false, terminalInputIsRaw: false, currentState: state
        )
        #expect(state == .running)

        let rawAt = Date(timeIntervalSince1970: 100)
        state = tracker.refreshForeground(
            name: "pi",
            pid: 43,
            foregroundIsShell: false,
            terminalInputIsRaw: true,
            at: rawAt,
            currentState: state
        )
        state = tracker.markOutputActivity(totalRows: 10, at: rawAt.addingTimeInterval(2), currentState: state)
        state = tracker.settleIfQuiet(now: rawAt.addingTimeInterval(4), quietInterval: 3, currentState: state)
        #expect(state == .running)
        state = tracker.settleIfQuiet(now: rawAt.addingTimeInterval(5), quietInterval: 3, currentState: state)
        #expect(state == .done)
    }

    /// The reported case, end to end: `ls` completes, then a prompt hook forks.
    /// The hook must not start a run at all — once started it can strand
    /// indefinitely, because a foreground-owned run has no self-settling wake
    /// and `PollCadence` stops the timer entirely for an occluded, inactive app
    /// ("it refreshes state when I click on the app").
    @Test
    func promptHookAfterCompletion_cannotStartForegroundRun() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        tracker.recordUserInteraction()
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: false, hasContent: true)

        // `ls` is a nushell builtin: no process ever holds the foreground, and
        // OSC 133;D lands while the pane still reads idle.
        var state = tracker.markCommandFinished(currentState: .idle)
        #expect(state == .idle)

        // Now the prompt hooks fork, exactly as `starship`/`mise`/`zoxide` do.
        state = tracker.refreshForeground(
            name: "starship", pid: 2, foregroundIsShell: false, terminalInputIsRaw: false,
            at: submittedAt.addingTimeInterval(0.25), currentState: state
        )
        #expect(state == .idle)
        state = tracker.refreshForeground(
            name: "mise", pid: 3, foregroundIsShell: false, terminalInputIsRaw: false,
            at: submittedAt.addingTimeInterval(0.5), currentState: state
        )
        #expect(state == .idle)

        // A blank Return launches nothing, so it must not re-open the gate.
        tracker.recordCommandSubmission(
            at: submittedAt.addingTimeInterval(1), allowInPlaceOutputStart: false, hasContent: false
        )
        state = tracker.refreshForeground(
            name: "starship", pid: 4, foregroundIsShell: false, terminalInputIsRaw: false,
            at: submittedAt.addingTimeInterval(1.25), currentState: state
        )
        #expect(state == .idle)

        // The next real submission does, and a genuine command still runs.
        tracker.recordCommandSubmission(
            at: submittedAt.addingTimeInterval(2), allowInPlaceOutputStart: false, hasContent: true
        )
        state = tracker.refreshForeground(
            name: "sleep", pid: 5, foregroundIsShell: false, terminalInputIsRaw: false,
            at: submittedAt.addingTimeInterval(2.25), currentState: state
        )
        #expect(state == .running)
        state = tracker.markCommandFinished(currentState: state)
        #expect(state == .done)
    }

    /// A shell with no OSC 133 integration (CI's bash 3.2) never reports a
    /// completion, so the prompt gate must never arm and foreground detection
    /// has to behave exactly as it did before it existed.
    @Test
    func withoutShellIntegration_foregroundDetectionIsUnchanged() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        var state = tracker.refreshForeground(
            name: "sleep", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: .idle
        )
        #expect(state == .running)
        state = tracker.refreshForeground(
            name: "bash", pid: 7, foregroundIsShell: true, terminalInputIsRaw: false, currentState: state
        )
        #expect(state == .done)
        // Still no D anywhere in this timeline: the next command runs normally.
        state = tracker.refreshForeground(
            name: "find", pid: 43, foregroundIsShell: false, terminalInputIsRaw: false, currentState: .idle
        )
        #expect(state == .running)
    }

    /// The reported "spinner lingers ~3s after `ls`" sequence, replayed exactly.
    ///
    /// In a hook-heavy shell (starship / mise / zoxide), returning to the prompt
    /// briefly runs a real external process, which the poll can catch as a
    /// foreground command. What happens next depends entirely on whether the
    /// pane's own shell is recognized as a shell on the following poll — the
    /// single value `ProcessInspector.foregroundProcessIsShell` returns, which
    /// the `--execute` classification bug had stuck at `false` for every
    /// nushell pane (see `ProcessInspectorTests`).
    ///
    /// Misclassified, the return-to-prompt looks like "a non-shell program went
    /// raw", which demotes the run to activity ownership — exiting only through
    /// the 3-second quiet-settle. Classified correctly it is the authoritative
    /// completion edge and the run ends on the very next poll.
    @Test
    func promptHookRun_endsAtOncePerShellClassification_insteadOfQuietSettling() {
        let submittedAt = Date(timeIntervalSince1970: 100)

        func replay(shellIsRecognized: Bool) -> (
            afterPrompt: TerminalExecutionState,
            atTwoSeconds: TerminalExecutionState,
            atFourSeconds: TerminalExecutionState
        ) {
            var tracker = TerminalExecutionTracker()
            // Idle at the prompt: nushell holds the tty in raw mode for line editing.
            var state = tracker.refreshForeground(
                name: "nu", pid: 1, foregroundIsShell: shellIsRecognized, terminalInputIsRaw: true,
                at: submittedAt.addingTimeInterval(-1), currentState: .idle
            )
            tracker.recordUserInteraction()
            tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: false, hasContent: true)

            // `ls` is a nushell builtin — it never appears as a process. The
            // poll instead catches the pre-prompt hook, canonical and non-shell.
            state = tracker.refreshForeground(
                name: "starship", pid: 2, foregroundIsShell: false, terminalInputIsRaw: false,
                at: submittedAt.addingTimeInterval(0.25), currentState: state
            )
            #expect(state == .running)

            // Next poll: the prompt is back, raw mode again.
            let promptAt = submittedAt.addingTimeInterval(0.5)
            state = tracker.refreshForeground(
                name: "nu", pid: 1, foregroundIsShell: shellIsRecognized, terminalInputIsRaw: true,
                at: promptAt, currentState: state
            )
            let afterPrompt = state
            let atTwo = tracker.settleIfQuiet(
                now: promptAt.addingTimeInterval(2), quietInterval: 3, currentState: state
            )
            let atFour = tracker.settleIfQuiet(
                now: promptAt.addingTimeInterval(4), quietInterval: 3, currentState: atTwo
            )
            return (afterPrompt, atTwo, atFour)
        }

        // The bug: the run survives the prompt and only clears on quiet-settle.
        let buggy = replay(shellIsRecognized: false)
        #expect(buggy.afterPrompt == .running)
        #expect(buggy.atTwoSeconds == .running)
        #expect(buggy.atFourSeconds == .done)

        // Fixed: returning to the prompt IS the completion edge.
        let fixed = replay(shellIsRecognized: true)
        #expect(fixed.afterPrompt == .done)
    }

    @Test
    func samePIDReturningToCanonicalRestoresForegroundAuthority() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        var state = tracker.refreshForeground(
            name: "agent", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: .idle
        )
        state = tracker.refreshForeground(
            name: "agent",
            pid: 42,
            foregroundIsShell: false,
            terminalInputIsRaw: true,
            at: Date(timeIntervalSince1970: 100),
            currentState: state
        )
        state = tracker.refreshForeground(
            name: "agent", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: state
        )
        state = tracker.settleIfQuiet(
            now: Date(timeIntervalSince1970: 1000), quietInterval: 3, currentState: state
        )
        #expect(state == .running)

        state = tracker.refreshForeground(
            name: "zsh", pid: 43, foregroundIsShell: true, terminalInputIsRaw: false, currentState: state
        )
        #expect(state == .done)
    }

    @Test
    func settledSamePIDRawProcessDoesNotRestartWhenCanonical() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        var state = tracker.refreshForeground(
            name: "agent", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: .idle
        )
        let rawAt = Date(timeIntervalSince1970: 100)
        state = tracker.refreshForeground(
            name: "agent",
            pid: 42,
            foregroundIsShell: false,
            terminalInputIsRaw: true,
            at: rawAt,
            currentState: state
        )
        state = tracker.settleIfQuiet(now: rawAt.addingTimeInterval(3), quietInterval: 3, currentState: state)
        #expect(state == .done)

        state = tracker.refreshForeground(
            name: "agent", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: state
        )
        #expect(state == .done)
    }

    @Test
    func submittedCommand_requiresTwoNonGrowingHeartbeatsToStartAndThenQuietSettles() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: true)

        var state = tracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.5), currentState: .idle
        )
        #expect(state == .idle)
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(1), currentState: state)
        #expect(state == .running)
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(2), currentState: state)
        state = tracker.settleIfQuiet(now: submittedAt.addingTimeInterval(4.9), quietInterval: 3, currentState: state)
        #expect(state == .running)
        state = tracker.settleIfQuiet(now: submittedAt.addingTimeInterval(5), quietInterval: 3, currentState: state)
        #expect(state == .done)
    }

    @Test
    func submittedCommand_candidateExpiresAtTwoSeconds() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: true)
        var state = tracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.5), currentState: .idle
        )
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(2), currentState: state)
        #expect(state == .idle)
    }

    @Test
    func genericInteractionCancelsSubmissionCandidate() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: true)
        var state = tracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.5), currentState: .idle
        )
        tracker.recordUserInteraction()
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(1), currentState: state)
        #expect(state == .idle)
    }

    @Test
    func emptyCommandFinishPreservesBlankSuppressionForLaterGrowth() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        var state = tracker.markOutputActivity(
            totalRows: 10, at: submittedAt.addingTimeInterval(-1), currentState: .idle
        )
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: false)
        state = tracker.markCommandFinished(currentState: state)
        state = tracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.7), currentState: state
        )
        #expect(state == .idle)
    }

    @Test
    func blankSubmissionSuppressesImmediateGrowthThenExpires() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        var state = tracker.markOutputActivity(
            totalRows: 10, at: submittedAt.addingTimeInterval(-1), currentState: .idle
        )
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: false)

        state = tracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.5), currentState: state
        )
        state = tracker.markTerminalActivity(at: submittedAt.addingTimeInterval(1), currentState: state)
        #expect(state == .idle)

        state = tracker.markOutputActivity(
            totalRows: 30, at: submittedAt.addingTimeInterval(2), currentState: state
        )
        #expect(state == .running)
    }

    @Test
    func commandFinishWhileIdleRebasesRowGrowth_lateHeartbeatCannotStartRun() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        var state = tracker.markOutputActivity(
            totalRows: 10, at: submittedAt.addingTimeInterval(-1), currentState: .idle
        )
        tracker.recordUserInteraction()
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: false, hasContent: true)

        // A fast command (`ls`) whose output chunks were all dropped by the
        // 500ms leading-edge heartbeat throttle: OSC 133;D arrives while the
        // pane still reads idle, so the completion itself shows nothing.
        state = tracker.markCommandFinished(currentState: state)
        #expect(state == .idle)

        // The next emitted heartbeat carries the finished command's row
        // growth. It must rebase, not start a quiet-settle activity run for a
        // command that already ended.
        state = tracker.markOutputActivity(
            totalRows: 30, at: submittedAt.addingTimeInterval(0.6), currentState: state
        )
        #expect(state == .idle)

        // Genuinely new growth after the rebase still starts a run.
        state = tracker.markOutputActivity(
            totalRows: 40, at: submittedAt.addingTimeInterval(1.2), currentState: state
        )
        #expect(state == .running)
    }

    @Test
    func foregroundReturnToShellRebasesRowGrowth() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        let start = Date(timeIntervalSince1970: 100)
        var state = tracker.markOutputActivity(totalRows: 10, at: start, currentState: .idle)
        state = tracker.refreshForeground(
            name: "find", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false,
            currentState: state
        )
        #expect(state == .running)

        // The command's output tail was dropped by the heartbeat throttle
        // before the poll saw its process exit.
        state = tracker.refreshForeground(
            name: "zsh", pid: 7, foregroundIsShell: true, terminalInputIsRaw: false,
            currentState: state
        )
        #expect(state == .done)

        // After the completion is acknowledged, the late heartbeat carrying
        // that tail must rebase instead of restarting the finished command.
        state = tracker.markOutputActivity(
            totalRows: 30, at: start.addingTimeInterval(1), currentState: .idle
        )
        #expect(state == .idle)
    }

    @Test
    func progressTransitionCancelsSubmissionCandidate() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: true)
        var state = tracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.2), currentState: .idle
        )
        state = tracker.markProgressStarted(currentState: state)
        state = tracker.markProgressFinished(currentState: state)
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(0.7), currentState: state)
        #expect(state == .done)
    }

    @Test
    func unchangedRawPiPreservesSubmissionButForegroundChangeCancelsIt() {
        let submittedAt = Date(timeIntervalSince1970: 100)
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        var state = tracker.refreshForeground(
            name: "pi", pid: 42, foregroundIsShell: false, terminalInputIsRaw: true, currentState: .idle
        )
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: true)
        state = tracker.refreshForeground(
            name: "pi", pid: 42, foregroundIsShell: false, terminalInputIsRaw: true, currentState: state
        )
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(0.5), currentState: state)
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(1), currentState: state)
        #expect(state == .running)

        var changedTracker = TerminalExecutionTracker()
        changedTracker.recordUserInteraction()
        _ = changedTracker.refreshForeground(
            name: "pi", pid: 42, foregroundIsShell: false, terminalInputIsRaw: true, currentState: .idle
        )
        changedTracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: true, hasContent: true)
        _ = changedTracker.refreshForeground(
            name: "node", pid: 43, foregroundIsShell: false, terminalInputIsRaw: true, currentState: .idle
        )
        var changedState = changedTracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.5), currentState: .idle
        )
        changedState = changedTracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(1), currentState: changedState
        )
        #expect(changedState == .idle)
    }

    @Test
    func unrecognizedRawProgramCannotArmInPlaceOutputStart() {
        var tracker = TerminalExecutionTracker()
        let submittedAt = Date(timeIntervalSince1970: 100)
        tracker.recordCommandSubmission(at: submittedAt, allowInPlaceOutputStart: false, hasContent: true)
        var state = tracker.markOutputActivity(
            totalRows: 20, at: submittedAt.addingTimeInterval(0.5), currentState: .idle
        )
        state = tracker.markOutputActivity(totalRows: 20, at: submittedAt.addingTimeInterval(1), currentState: state)
        #expect(state == .idle)
    }

    @Test
    func startupOutputCannotUseSubmissionPath() {
        var tracker = TerminalExecutionTracker()
        let start = Date(timeIntervalSince1970: 100)
        var state = tracker.markOutputActivity(totalRows: 20, at: start, currentState: .idle)
        state = tracker.markOutputActivity(totalRows: 20, at: start.addingTimeInterval(0.5), currentState: state)
        #expect(state == .idle)
    }

    // MARK: - OSC 7501 program status

    @Test
    func programStatusSummary_reducesRecordsByPrecedence() {
        #expect(TerminalProgramStatusSummary(records: []) == .none)
        #expect(TerminalProgramStatusSummary(records: [.init(state: .unknown)]) == .none)
        #expect(
            TerminalProgramStatusSummary(records: [.init(state: .idle)])
                == .init(execution: .idle, awaitingInput: false)
        )
        #expect(
            TerminalProgramStatusSummary(records: [.init(state: .working)])
                == .init(execution: .working, awaitingInput: false)
        )
        #expect(
            TerminalProgramStatusSummary(records: [.init(state: .blocked, kind: .permission)])
                == .init(execution: .idle, awaitingInput: true)
        )
        #expect(
            TerminalProgramStatusSummary(records: [
                .init(id: "", state: .working),
                .init(id: "worker-1", state: .blocked, kind: .permission),
            ]) == .init(execution: .working, awaitingInput: true)
        )
        #expect(
            TerminalProgramStatusSummary(records: [.init(state: .done), .init(state: .error)])
                == .init(execution: .error, awaitingInput: false)
        )
        #expect(
            TerminalProgramStatusSummary(records: [.init(state: .idle), .init(state: .done)])
                == .init(execution: .done, awaitingInput: false)
        )
    }

    @Test
    func programStatus_workingStartsWithoutPriorInteractionAndDoesNotQuietSettle() {
        var tracker = TerminalExecutionTracker()
        let start = Date(timeIntervalSince1970: 100)

        let update = tracker.applyProgramStatus(.working, currentState: .idle)
        #expect(update == .init(state: .running, failed: false, runEnded: false))
        #expect(tracker.hasActiveProgramStatus)

        // Quiet periods, raw foreground polls, unresolved polls, and OSC 9;4
        // PAUSE/REMOVE must not cancel or demote a program-status run.
        var state = tracker.settleIfQuiet(now: start.addingTimeInterval(300), quietInterval: 3, currentState: update.state)
        #expect(state == .running)
        state = tracker.refreshForeground(
            name: nil, pid: nil, foregroundIsShell: false, terminalInputIsRaw: false,
            at: start.addingTimeInterval(1), currentState: state
        )
        #expect(state == .running)
        state = tracker.refreshForeground(
            name: "agy", pid: 42, foregroundIsShell: false, terminalInputIsRaw: true,
            at: start.addingTimeInterval(2), currentState: state
        )
        #expect(state == .running)
        state = tracker.markProgressFinished(failed: false, currentState: state)
        #expect(state == .running)
        state = tracker.markOutputActivity(totalRows: 40, at: start.addingTimeInterval(3), currentState: state)
        state = tracker.settleIfQuiet(now: start.addingTimeInterval(30), quietInterval: 3, currentState: state)
        #expect(state == .running)

        let done = tracker.applyProgramStatus(.done, currentState: state)
        #expect(done == .init(state: .done, failed: false, runEnded: true))
    }

    @Test
    func programStatus_initialOrRepeatedDoneDoesNotFlashDot() {
        var tracker = TerminalExecutionTracker()
        // Pre-existing `.done` delivered on initial channel connect after a
        // relaunch must not flash a dot on an already-idle pane.
        let initial = tracker.applyProgramStatus(.done, currentState: .idle)
        #expect(initial == .init(state: .idle, failed: false, runEnded: false))

        // Repeated `.done` after user acknowledged stays idle.
        let repeated = tracker.applyProgramStatus(.done, currentState: .idle)
        #expect(repeated == .init(state: .idle, failed: false, runEnded: false))

        // Live transition from `.idle` to `.error` still fires failure.
        _ = tracker.applyProgramStatus(.idle, currentState: .idle)
        let failed = tracker.applyProgramStatus(.error, currentState: .idle)
        #expect(failed == .init(state: .done, failed: true, runEnded: true))
    }

    @Test
    func programStatus_idleStopsStartupForegroundSpinnerWithoutFlashingDone() {
        var tracker = TerminalExecutionTracker()
        tracker.recordUserInteraction()
        let started = tracker.refreshForeground(
            name: "agy", pid: 42, foregroundIsShell: false, terminalInputIsRaw: false, currentState: .idle
        )
        #expect(started == .running)

        let landed = tracker.applyProgramStatus(.idle, currentState: started)
        #expect(landed == .init(state: .idle, failed: false, runEnded: false))

        // Output while explicitly idle must not flash a spinner.
        var state = tracker.markOutputActivity(totalRows: 10, at: Date(timeIntervalSince1970: 1), currentState: landed.state)
        state = tracker.markOutputActivity(totalRows: 50, at: Date(timeIntervalSince1970: 2), currentState: state)
        #expect(state == .idle)
    }

    @Test
    func programStatus_shellReturnAndClearReleaseOwnership() {
        var tracker = TerminalExecutionTracker()
        let working = tracker.applyProgramStatus(.working, currentState: .idle)
        #expect(working.state == .running)

        let cleared = tracker.applyProgramStatus(.none, currentState: working.state)
        #expect(cleared == .init(state: .idle, failed: false, runEnded: false))
        #expect(!tracker.hasActiveProgramStatus)

        let workingAgain = tracker.applyProgramStatus(.working, currentState: .idle)
        _ = tracker.refreshForeground(
            name: "agy", pid: 42, foregroundIsShell: false, terminalInputIsRaw: true, currentState: workingAgain.state
        )
        let backAtShell = tracker.refreshForeground(
            name: "zsh", pid: 10, foregroundIsShell: true, terminalInputIsRaw: false, currentState: workingAgain.state
        )
        #expect(backAtShell == .done)
        #expect(!tracker.hasActiveProgramStatus)
    }

    @Test
    func nonFailedProgressFinishDoesNotStopOrQuiesceActivityRun() {
        var tracker = TerminalExecutionTracker()
        let start = Date(timeIntervalSince1970: 100)
        tracker.recordUserInteraction()
        _ = tracker.refreshForeground(
            name: "agy", pid: 42, foregroundIsShell: false, terminalInputIsRaw: true, at: start, currentState: .idle
        )
        var state = tracker.markTerminalActivity(at: start, currentState: .idle)
        #expect(state == .running)

        // Stray OSC 9;4 PAUSE/REMOVE without an OSC 9;4 start must neither end
        // the activity run nor quiesce the foreground pid.
        state = tracker.markProgressFinished(failed: false, currentState: state)
        #expect(state == .running)

        // Even if the run later settles and acknowledges, future output still
        // starts normally because the pid was not quiesced.
        state = tracker.settleIfQuiet(now: start.addingTimeInterval(4), quietInterval: 3, currentState: state)
        #expect(state == .done)
        state = tracker.markTerminalActivity(at: start.addingTimeInterval(5), currentState: .idle)
        #expect(state == .running)
    }
}
