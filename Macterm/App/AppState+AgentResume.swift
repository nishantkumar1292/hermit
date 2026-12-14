import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "AgentResume")

/// Parameters for one background zero-config agent session probe.
struct AgentSessionProbeRequest {
    var kind: ResumableAgentKind
    var foregroundPID: pid_t
    var workingDirectory: String?
    var claimedSessionIDs: Set<String>
    var exactOnly: Bool
}

/// Bookkeeping for zero-config coding-agent session tracking on `AppState`.
/// Kept as one `@ObservationIgnored` value so polling and probe state never
/// invalidate SwiftUI views.
struct AgentResumeTracker {
    struct ProbeRecord {
        var pid: pid_t
        var kind: ResumableAgentKind
        var firstSeenAt: Date
        var lastProbeAt: Date
        var inFlight: Bool
    }

    var probeRecords: [UUID: ProbeRecord] = [:]
    var lastObservedSessions: [UUID: ResumableAgentSession] = [:]

    /// Fast retry cadence right after an agent starts (before its first turn
    /// writes a transcript file).
    static let initialRetryInterval: TimeInterval = 3
    static let initialRetryWindow: TimeInterval = 30
    /// Steady-state cadence for unbound agents sitting at a welcome screen.
    static let slowRetryInterval: TimeInterval = 15
    /// Periodic exact-only refresh for already-bound agents (catches `/clear`
    /// and `/resume` inside the same PID without heuristic drift).
    static let exactRefreshInterval: TimeInterval = 20
}

extension AppState {
    /// All local panes eligible for coding-agent session tracking: ordinary
    /// project workspaces, scratch tabs and an adopted quick terminal.
    private func agentTrackedPanes() -> [Pane] {
        var panes: [Pane] = []
        for (projectID, ws) in workspaces where projectID != PinnedTabs.projectID {
            for tab in ws.tabs {
                for pane in tab.splitRoot.allPanes() where !pane.isRemote && !pane.isMirror {
                    panes.append(pane)
                }
            }
        }
        if let qt = adoptedQuickTerminal {
            for pane in qt.tab.splitRoot.allPanes() where !pane.isRemote && !pane.isMirror {
                panes.append(pane)
            }
        }
        return panes
    }

    /// Collect session IDs already owned by sibling panes of `kind` (including
    /// parked lazy-resume panes) so heuristic discovery never hijacks them.
    private func claimedAgentSessionIDs(
        for kind: ResumableAgentKind,
        excluding paneID: UUID,
        in panes: [Pane]
    ) -> Set<String> {
        var claimed: Set<String> = []
        for other in panes where other.id != paneID {
            if let agent = other.resumableAgent, agent.kind == kind {
                claimed.insert(agent.sessionID)
            }
        }
        return claimed
    }

    /// Poll hook: keep each local pane's `resumableAgent` synchronized with its
    /// foreground agent process. All filesystem and SQLite discovery runs off
    /// the main thread; only changed bindings trigger a debounced snapshot save.
    func refreshResumableAgentSessions(now: Date = Date()) {
        let panes = agentTrackedPanes()
        let liveIDs = Set(panes.map(\.id))

        agentResumeTracker.probeRecords = agentResumeTracker.probeRecords.filter { liveIDs.contains($0.key) }
        agentResumeTracker.lastObservedSessions = agentResumeTracker.lastObservedSessions.filter {
            liveIDs.contains($0.key)
        }

        var didChangePersistedState = false
        for pane in panes {
            if agentResumeTracker.lastObservedSessions[pane.id] != pane.resumableAgent {
                if let current = pane.resumableAgent {
                    agentResumeTracker.lastObservedSessions[pane.id] = current
                } else {
                    agentResumeTracker.lastObservedSessions.removeValue(forKey: pane.id)
                }
                didChangePersistedState = true
            }

            guard !pane.isPendingAgentResume,
                  let kind = ResumableAgentKind(agentIcon: pane.agentIcon),
                  let pid = pane.liveForegroundPID
            else {
                agentResumeTracker.probeRecords.removeValue(forKey: pane.id)
                continue
            }

            let existingRecord = agentResumeTracker.probeRecords[pane.id]
            let sameProcess = existingRecord?.pid == pid && existingRecord?.kind == kind
            if sameProcess, existingRecord?.inFlight == true {
                continue
            }

            let isBoundForProcess = sameProcess && pane.resumableAgent?.kind == kind
            let shouldProbe: Bool
            let exactOnly: Bool
            if !sameProcess {
                shouldProbe = true
                exactOnly = false
            } else if isBoundForProcess {
                let elapsed = now.timeIntervalSince(existingRecord?.lastProbeAt ?? .distantPast)
                shouldProbe = elapsed >= AgentResumeTracker.exactRefreshInterval
                exactOnly = true
            } else {
                let firstSeen = existingRecord?.firstSeenAt ?? now
                let interval = now.timeIntervalSince(firstSeen) < AgentResumeTracker.initialRetryWindow
                    ? AgentResumeTracker.initialRetryInterval
                    : AgentResumeTracker.slowRetryInterval
                let elapsed = now.timeIntervalSince(existingRecord?.lastProbeAt ?? .distantPast)
                shouldProbe = elapsed >= interval
                exactOnly = false
            }

            guard shouldProbe else { continue }

            let firstSeen = sameProcess ? (existingRecord?.firstSeenAt ?? now) : now
            agentResumeTracker.probeRecords[pane.id] = AgentResumeTracker.ProbeRecord(
                pid: pid,
                kind: kind,
                firstSeenAt: firstSeen,
                lastProbeAt: now,
                inFlight: true
            )

            let request = AgentSessionProbeRequest(
                kind: kind,
                foregroundPID: pid,
                workingDirectory: pane.liveLocalWorkingDirectory() ?? pane.projectPath,
                claimedSessionIDs: claimedAgentSessionIDs(for: kind, excluding: pane.id, in: panes),
                exactOnly: exactOnly
            )
            let paneID = pane.id
            let probe = discoverAgentSession
            Task.detached(priority: .utility) {
                let match = probe(request)
                await MainActor.run { [weak self] in
                    self?.applyAgentSessionProbeResult(match, paneID: paneID, request: request)
                }
            }
        }

        if didChangePersistedState, hasRestoredSelection {
            persistWindows()
        }
    }

    /// Synchronous quit hook: capture exact session IDs (and any newly started
    /// unbound agent) right before `saveWorkspaces` writes the final snapshot.
    func refreshResumableAgentSessionsForTermination() {
        let panes = agentTrackedPanes()
        for pane in panes {
            guard !pane.isPendingAgentResume,
                  let kind = ResumableAgentKind(agentIcon: pane.agentIcon),
                  let pid = pane.liveForegroundPID
            else { continue }

            let isAlreadyBound = pane.resumableAgent?.kind == kind
            let request = AgentSessionProbeRequest(
                kind: kind,
                foregroundPID: pid,
                workingDirectory: pane.liveLocalWorkingDirectory() ?? pane.projectPath,
                claimedSessionIDs: claimedAgentSessionIDs(for: kind, excluding: pane.id, in: panes),
                exactOnly: isAlreadyBound
            )
            if let match = discoverAgentSession(request) {
                applyDiscoveredMatch(match, to: pane, in: panes, shouldPersist: false)
            }
        }
    }

    private func applyAgentSessionProbeResult(
        _ match: AgentSessionDiscovery.Match?,
        paneID: UUID,
        request: AgentSessionProbeRequest
    ) {
        if var record = agentResumeTracker.probeRecords[paneID],
           record.pid == request.foregroundPID,
           record.kind == request.kind
        {
            record.inFlight = false
            agentResumeTracker.probeRecords[paneID] = record
        }

        guard let match else { return }
        let panes = agentTrackedPanes()
        guard let pane = panes.first(where: { $0.id == paneID }),
              !pane.isPendingAgentResume,
              pane.liveForegroundPID == request.foregroundPID,
              ResumableAgentKind(agentIcon: pane.agentIcon) == request.kind
        else { return }

        applyDiscoveredMatch(match, to: pane, in: panes, shouldPersist: hasRestoredSelection)
    }

    private func applyDiscoveredMatch(
        _ match: AgentSessionDiscovery.Match,
        to pane: Pane,
        in panes: [Pane],
        shouldPersist: Bool
    ) {
        if !match.isExact {
            let currentlyClaimed = claimedAgentSessionIDs(for: match.session.kind, excluding: pane.id, in: panes)
            guard !currentlyClaimed.contains(match.session.sessionID) else { return }
        }

        let liveTitle = ResumableAgentSession.normalizedTitle(pane.programTitle)
        let preservedTitle = (pane.resumableAgent?.sessionID == match.session.sessionID)
            ? pane.resumableAgent?.title
            : nil
        let resolved = ResumableAgentSession(
            kind: match.session.kind,
            sessionID: match.session.sessionID,
            title: liveTitle ?? match.session.title ?? preservedTitle,
            extraArguments: match.session.extraArguments
        )
        guard resolved.resumeCommand != nil else { return }

        if pane.updateResumableAgent(resolved) {
            agentResumeTracker.lastObservedSessions[pane.id] = resolved
            logger.info(
                "bound resumable \(resolved.kind.rawValue, privacy: .public) session \(resolved.sessionID, privacy: .public)"
            )
            if shouldPersist {
                persistWindows()
            }
        }
    }
}
