import Foundation
@testable import Macterm
import Testing

struct RunningTabsTests {
    private let project = UUID()
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func at(_ seconds: TimeInterval) -> Date {
        start.addingTimeInterval(seconds)
    }

    private func observe(_ statuses: [(UUID, TabStatus)]) -> [RunningTabs.Observation] {
        statuses.map { RunningTabs.Observation(projectID: project, tabID: $0.0, status: $0.1) }
    }

    /// A list with one row, whose tab started at 0 s.
    private func running(_ tab: UUID) -> RunningTabs {
        var tabs = RunningTabs()
        _ = tabs.update(observe([(tab, .running)]), now: at(0))
        _ = tabs.update(observe([(tab, .running)]), now: at(5))
        return tabs
    }

    // MARK: - Enter

    @Test
    func a_run_gets_a_row_after_the_entry_delay_and_counts_from_its_start() {
        let tab = UUID()
        var tabs = RunningTabs()
        let next = tabs.update(observe([(tab, .running)]), now: at(0))
        #expect(tabs.entries.isEmpty)
        #expect(next == at(RunningTabs.entryDelay))
        _ = tabs.update(observe([(tab, .running)]), now: at(5))
        #expect(tabs.entries.map(\.tabID) == [tab])
        #expect(tabs.entries.first?.since == at(0))
    }

    @Test
    func a_short_run_never_gets_a_row_and_the_next_run_counts_from_zero() {
        let tab = UUID()
        var tabs = RunningTabs()
        _ = tabs.update(observe([(tab, .running)]), now: at(0))
        #expect(tabs.update(observe([(tab, .done)]), now: at(3.25)) == nil)
        _ = tabs.update(observe([(tab, .running)]), now: at(4))
        _ = tabs.update(observe([(tab, .running)]), now: at(6))
        #expect(tabs.entries.isEmpty)
        _ = tabs.update(observe([(tab, .running)]), now: at(9))
        #expect(tabs.entries.first?.since == at(4))
    }

    @Test
    func a_tab_that_needs_the_user_enters_at_once() {
        let tab = UUID()
        var tabs = RunningTabs()
        _ = tabs.update(observe([(tab, .needsYou)]), now: at(0))
        #expect(tabs.entries.map(\.status) == [.needsYou])
    }

    @Test
    func the_delay_is_longer_than_the_shortest_run_that_output_can_make() {
        #expect(RunningTabs.entryDelay > TerminalActivityTiming.quietPollDelay)
    }

    // MARK: - Order

    @Test
    func a_status_change_moves_no_row_and_a_new_row_goes_to_the_end() {
        let (a, b, c) = (UUID(), UUID(), UUID())
        var tabs = RunningTabs()
        _ = tabs.update(observe([(c, .idle), (b, .running), (a, .running)]), now: at(0))
        _ = tabs.update(observe([(c, .running), (b, .running), (a, .running)]), now: at(5))
        #expect(tabs.entries.map(\.tabID) == [b, a])
        _ = tabs.update(observe([(c, .running), (b, .running), (a, .needsYou)]), now: at(10))
        #expect(tabs.entries.map(\.tabID) == [b, a, c])
        #expect(tabs.entries.map(\.status) == [.running, .needsYou, .running])
    }

    // MARK: - Leave

    @Test
    func a_row_shows_how_the_run_ended_and_then_goes() {
        let tab = UUID()
        var tabs = running(tab)
        #expect(tabs.update(observe([(tab, .failed)]), now: at(60)) == at(60 + RunningTabs.exitDelay))
        #expect(tabs.entries.map(\.status) == [.failed])
        // A look at the tab clears its status. The row keeps the outcome.
        _ = tabs.update(observe([(tab, .idle)]), now: at(62))
        #expect(tabs.entries.map(\.status) == [.failed])
        #expect(tabs.update(observe([(tab, .idle)]), now: at(70)) == nil)
        #expect(tabs.entries.isEmpty)
    }

    @Test
    func a_run_that_ends_on_the_screen_shows_done() {
        let tab = UUID()
        var tabs = running(tab)
        _ = tabs.update(observe([(tab, .idle)]), now: at(60))
        #expect(tabs.entries.map(\.status) == [.done])
    }

    @Test
    func a_closed_tab_goes_at_once_also_under_the_pointer() {
        let tab = UUID()
        var tabs = running(tab)
        #expect(tabs.update([], now: at(6), isHeld: true) == nil)
        #expect(tabs.entries.isEmpty)
    }

    // MARK: - Claude Code's question

    @Test
    func the_question_that_comes_six_seconds_after_the_run_keeps_the_row_and_its_start() {
        let tab = UUID()
        var tabs = running(tab)
        _ = tabs.update(observe([(tab, .done)]), now: at(60))
        #expect(tabs.update(observe([(tab, .needsYou)]), now: at(66)) == nil)
        #expect(tabs.entries.map(\.status) == [.needsYou])
        // It waits for as long as the user takes.
        _ = tabs.update(observe([(tab, .needsYou)]), now: at(6000))
        #expect(tabs.entries.count == 1)
        // The answer: the flag goes, then the same work continues.
        _ = tabs.update(observe([(tab, .idle)]), now: at(6001))
        #expect(tabs.entries.map(\.status) == [.idle])
        _ = tabs.update(observe([(tab, .running)]), now: at(6002))
        #expect(tabs.entries.map(\.status) == [.running])
        #expect(tabs.entries.first?.since == at(0))
        #expect(tabs.entries.first?.endedAt == nil)
    }

    @Test
    func a_new_prompt_after_a_turn_that_ended_is_a_new_run() {
        let tab = UUID()
        var tabs = running(tab)
        _ = tabs.update(observe([(tab, .done)]), now: at(60))
        _ = tabs.update(observe([(tab, .running)]), now: at(65))
        #expect(tabs.entries.first?.since == at(65))
    }

    // MARK: - The pointer

    @Test
    func the_pointer_holds_the_rows_but_not_their_status() {
        let (a, b) = (UUID(), UUID())
        var tabs = running(a)
        _ = tabs.update(observe([(a, .running), (b, .running)]), now: at(6))
        let next = tabs.update(observe([(a, .done), (b, .running)]), now: at(20), isHeld: true)
        #expect(tabs.entries.map(\.tabID) == [a])
        #expect(tabs.entries.map(\.status) == [.done])
        #expect(next == at(20 + RunningTabs.holdRetry))
        _ = tabs.update(observe([(a, .done), (b, .running)]), now: at(40), isHeld: true)
        #expect(tabs.entries.map(\.tabID) == [a])
        _ = tabs.update(observe([(a, .done), (b, .running)]), now: at(41))
        #expect(tabs.entries.map(\.tabID) == [b])
        #expect(tabs.entries.first?.since == at(6))
    }

    @Test
    func a_tab_that_moves_to_another_project_keeps_its_row() {
        let tab = UUID()
        let other = UUID()
        var tabs = running(tab)
        _ = tabs.update([RunningTabs.Observation(projectID: other, tabID: tab, status: .running)], now: at(9))
        #expect(tabs.entries.map(\.projectID) == [other])
        #expect(tabs.entries.first?.since == at(0))
    }
}
