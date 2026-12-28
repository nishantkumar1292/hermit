import Foundation

/// The members of the Running section at the top of the sidebar
/// (`RunningSection`), and the rules for when a tab enters it, stays in it and
/// leaves it. Pure: the caller gives the statuses and the time
/// (`RunningTabsMonitor`).
///
/// - **Enter**: after `entryDelay` of one run without a break. A tab that
///   needs the user enters at once.
/// - **Stay**: a tab that asks a question keeps its row. Its status changes in
///   place.
/// - **Leave**: `exitDelay` after the run ended. The row shows how it ended
///   until then. A tab that closes leaves at once.
/// - **Order**: the order of entry. A new row goes to the end, and no status
///   change moves a row.
///
/// A filter on `TerminalTab.status` is not enough. Claude Code ends its
/// progress about 6 s before its question arrives (see "Needs You" in
/// `Macterm/App/AGENTS.md`), and a run that ends while the user looks at it
/// goes to idle at once. With a filter, the row would go away and come back.
struct RunningTabs: Equatable {
    /// How long one run must last before its tab gets a row. Longer than the
    /// shortest run that output alone can make
    /// (`TerminalActivityTiming.quietPollDelay`, 3.25 s), so neither `ls` nor
    /// one burst of output shows a row.
    static let entryDelay: TimeInterval = 5
    /// How long a row stays after its run ended. Longer than the 6 s between
    /// the end of Claude Code's progress and its question.
    static let exitDelay: TimeInterval = 10
    /// How soon to try again while the pointer holds the rows in place.
    static let holdRetry: TimeInterval = 1

    /// The status of one tab at the time of an update.
    struct Observation: Equatable {
        let projectID: UUID
        let tabID: UUID
        let status: TabStatus
    }

    struct Entry: Equatable, Identifiable {
        let tabID: UUID
        var projectID: UUID
        /// What the row shows. `.running`, `.needsYou`, or how the run ended:
        /// `.done` or `.failed`. `.idle` is a question that the user is
        /// answering: the flag is gone and the next run has not started.
        var status: TabStatus
        /// The start of the run. A question does not start it again, because
        /// the answer continues the same work.
        var since: Date
        /// When the run ended. Nil while the tab runs or needs the user.
        var endedAt: Date?
        /// Whether the tab asked a question since it last ran.
        fileprivate var hasAsked = false

        var id: UUID { tabID }
    }

    private(set) var entries: [Entry] = []
    /// The start of each run that is not `entryDelay` old yet.
    private var pendingSince: [UUID: Date] = [:]

    /// Apply the current statuses. `isHeld` means that the user moves the
    /// pointer in the sidebar: no row comes or goes then, so no row moves
    /// under a click. Returns when to update again if no status changes.
    mutating func update(_ observations: [Observation], now: Date, isHeld: Bool = false) -> Date? {
        let current = Dictionary(observations.map { ($0.tabID, $0) }, uniquingKeysWith: { first, _ in first })
        entries.removeAll { current[$0.tabID] == nil }
        pendingSince = pendingSince.filter { current[$0.key] != nil }

        for index in entries.indices {
            guard let observation = current[entries[index].tabID] else { continue }
            entries[index].projectID = observation.projectID
            entries[index].apply(observation.status, now: now)
        }

        let members = Set(entries.map(\.tabID))
        for observation in observations where !members.contains(observation.tabID) {
            enter(observation, now: now, isHeld: isHeld)
        }
        if !isHeld {
            entries.removeAll { entry in entry.exitDate.map { $0 <= now } ?? false }
        }
        return nextUpdate(now: now, observations: observations)
    }

    private mutating func enter(_ observation: Observation, now: Date, isHeld: Bool) {
        let tabID = observation.tabID
        guard observation.status == .running || observation.status == .needsYou else {
            pendingSince[tabID] = nil
            return
        }
        let since = pendingSince[tabID] ?? now
        pendingSince[tabID] = since
        let isDue = observation.status == .needsYou || now >= since.addingTimeInterval(Self.entryDelay)
        guard isDue, !isHeld else { return }
        pendingSince[tabID] = nil
        var entry = Entry(tabID: tabID, projectID: observation.projectID, status: observation.status, since: since)
        entry.apply(observation.status, now: now)
        entries.append(entry)
    }

    private func nextUpdate(now: Date, observations: [Observation]) -> Date? {
        let waiting = Set(observations.lazy.filter { $0.status == .needsYou }.map(\.tabID))
        let entryDates = pendingSince.map { tabID, since in
            waiting.contains(tabID) ? now : since.addingTimeInterval(Self.entryDelay)
        }
        guard let next = (entryDates + entries.compactMap(\.exitDate)).min() else { return nil }
        // A date that is due already means that the pointer holds the rows.
        return next <= now ? now.addingTimeInterval(Self.holdRetry) : next
    }
}

private extension RunningTabs.Entry {
    var exitDate: Date? { endedAt?.addingTimeInterval(RunningTabs.exitDelay) }

    mutating func apply(_ newStatus: TabStatus, now: Date) {
        switch newStatus {
        case .running:
            // A new prompt after a turn that ended is a new run. The run
            // after a question is the same one.
            if endedAt != nil, !hasAsked { since = now }
            status = .running
            endedAt = nil
            hasAsked = false
        case .needsYou:
            status = .needsYou
            endedAt = nil
            hasAsked = true
        case .failed,
             .done:
            status = newStatus
            endedAt = endedAt ?? now
        case .idle:
            // Looking at a tab clears its Done or Failed. The row keeps it.
            if status == .running { status = .done }
            if status == .needsYou { status = .idle }
            endedAt = endedAt ?? now
        }
    }
}
