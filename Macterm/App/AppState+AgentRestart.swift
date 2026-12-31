import AppKit
import os

private let logger = Logger(subsystem: appBundleID, category: "AgentRestart")

/// Restarts of coding agents that wait for the end of a turn.
///
/// A process keeps the environment that it started with, so only a restart
/// can give a running agent its color back. The agent often asks for its own
/// restart (`macterm color restore`), and it is then in the middle of a turn.
struct AgentRestartQueue {
    struct Entry: Equatable {
        let pid: pid_t
        let agent: ResumableAgentSession
        let requestedAt: Date
        /// The last time that the agent worked or waited for an answer.
        var lastBusyAt: Date
    }

    enum Step: Equatable {
        case wait
        case restart
        case drop
    }

    /// Longer than one poll, so that a turn has time to print its last line.
    static let quietInterval: TimeInterval = 3
    /// A user who typed a moment ago is writing the next prompt.
    static let typingInterval: TimeInterval = 20
    static let expiry: TimeInterval = 3600

    var entries: [UUID: Entry] = [:] {
        didSet {
            // App Nap can suspend an app that is behind other windows, and the
            // poll then does not see the end of the turn. A scripted run holds
            // an activity of its own (`BenchmarkControl`), so no test shows this.
            if entries.isEmpty {
                activity.map(ProcessInfo.processInfo.endActivity)
                activity = nil
            } else if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep,
                    reason: "An agent restarts when its turn ends"
                )
            }
        }
    }

    private var activity: (any NSObjectProtocol)?

    /// Panes whose session Macterm ends for a restart. Their exit must not
    /// close them. The value says if the exit came.
    var restarting: [UUID: Bool] = [:]

    /// What to do with `entry` now. Another pid means that the user stopped or
    /// restarted the agent, so the request is void. Pure.
    static func step(_ entry: Entry, pid: pid_t?, lastTypedAt: Date?, now: Date) -> Step {
        guard pid == entry.pid, now.timeIntervalSince(entry.requestedAt) < expiry else { return .drop }
        guard now.timeIntervalSince(entry.lastBusyAt) >= quietInterval else { return .wait }
        if let lastTypedAt, lastTypedAt > entry.requestedAt, now.timeIntervalSince(lastTypedAt) < typingInterval {
            return .wait
        }
        return .restart
    }
}

extension AppState {
    /// Read the sessions and the foreground of each pane now. The poll stops
    /// while no window is visible, and the session list is up to 30 s old, but
    /// a CLI reply must say what runs now.
    func refreshAgentsNow() async {
        if zmx.isBundled(), let sessions = await zmx.listSessions() { ZmxForegroundResolver.updateCache(sessions) }
        for pane in workspaces.values.flatMap(\.tabs).flatMap({ $0.splitRoot.allPanes() })
            where !pane.isRemote && pane.nsView?.surface != nil
        {
            pane.refreshForegroundProcess()
            pane.settleTerminalActivityIfQuiet()
        }
        refreshResumableAgentSessions()
    }

    /// Why Macterm cannot restart the agent of `pane`, in English for the CLI,
    /// or nil when it can.
    func agentRestartProblem(_ pane: Pane) -> String? {
        if pane.isRemote { return "the agent runs on another host" }
        if isMirrored(pane) { return "a second pane shows the same session" }
        guard pane.agentIcon != nil, pane.liveForegroundPID != nil else { return "no coding agent runs in the pane" }
        guard pane.resumableAgent?.resumeCommand != nil else { return "Macterm does not know the conversation of the agent" }
        return nil
    }

    /// Restart the agent of `pane` at the end of its turn, and resume the same
    /// conversation. Check `agentRestartProblem` first.
    func queueAgentRestart(_ pane: Pane, now: Date = Date()) {
        guard agentRestartProblem(pane) == nil, let pid = pane.liveForegroundPID, let agent = pane.resumableAgent else { return }
        agentRestarts.entries[pane.id] = .init(pid: pid, agent: agent, requestedAt: now, lastBusyAt: now)
        // The poll is off while no window is visible. This starts it again.
        NotificationCenter.default.post(name: .terminalPollEvent, object: nil)
        logger.info("queued a restart of \(agent.kind.rawValue, privacy: .public) in \(pane.sessionName, privacy: .public)")
    }

    /// Poll hook: restart each queued agent whose turn ended.
    func runQueuedAgentRestarts(now: Date = Date()) {
        guard !agentRestarts.entries.isEmpty else { return }
        for (paneID, entry) in agentRestarts.entries where agentRestarts.restarting[paneID] == nil {
            guard let (tab, pane) = agentRestartTarget(paneID) else {
                agentRestarts.entries[paneID] = nil
                continue
            }
            var entry = entry
            if pane.executionState == .running || pane.awaitingInput { entry.lastBusyAt = now }
            agentRestarts.entries[paneID] = entry
            switch AgentRestartQueue.step(entry, pid: pane.liveForegroundPID, lastTypedAt: pane.lastTypedAt, now: now) {
            case .wait: continue
            case .drop:
                agentRestarts.entries[paneID] = nil
                logger.info("dropped the restart in \(pane.sessionName, privacy: .public): the agent ended, or the request is too old")
            case .restart:
                agentRestarts.entries[paneID] = nil
                // `/clear` or `/resume` can change the conversation while the
                // request waits, so the pane's own value is the newer one.
                restartAgent(pane.resumableAgent ?? entry.agent, in: pane, of: tab)
            }
        }
    }

    /// Whether the server lists no session `name` any more. It answers the kill
    /// before the session is gone. An unknown list (nil) is not an end.
    private static func sessionEnded(_ name: String, zmx: ZmxClient) async -> Bool {
        for _ in 0 ..< 100 {
            if let sessions = await zmx.listSessions(), !sessions.contains(where: { $0.name == name }) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private func agentRestartTarget(_ paneID: UUID) -> (TerminalTab, Pane)? {
        for tab in workspaces.values.flatMap(\.tabs) {
            if let pane = tab.splitRoot.findPane(id: paneID) { return (tab, pane) }
        }
        return nil
    }

    /// End the session of the pane and start it again under the same name.
    /// The new shell gets the environment of the app, so the agent and the
    /// commands after it have color.
    private func restartAgent(_ agent: ResumableAgentSession, in pane: Pane, of tab: TerminalTab) {
        let name = pane.sessionName
        // `claude --resume` finds a conversation only in the folder that it
        // started in, which `cd` can have moved away from the project.
        let directory = pane.liveForegroundPID.flatMap { ProcessInspector.workingDirectory(pid: $0) } ?? pane.liveLocalWorkingDirectory()
        logger.info("restarting \(agent.kind.rawValue, privacy: .public) in \(name, privacy: .public)")
        agentRestarts.restarting[pane.id] = false
        Task { [weak self, weak pane, zmx] in
            await zmx.killSession(name)
            let ended = await Self.sessionEnded(name, zmx: zmx)
            guard let self, let pane else { return }
            let clientExited = agentRestarts.restarting.removeValue(forKey: pane.id) ?? false
            guard let (tab, _) = agentRestartTarget(pane.id) else { return }
            guard ended else {
                // A new client would show the old session, and the resume
                // command would go to the agent in it as a prompt.
                logger.error("cannot restart in \(name, privacy: .public): the old session did not end")
                if clientExited { handleProcessExit(pane.id, projectID: pane.projectID) }
                return
            }
            pane.destroySurface()
            pane.prepareAgentRestart(agent, directory: directory)
            pane.requestSurfaceReattach()
            warmIfUnrendered(pane, in: tab)
            // The same name has a new shell now.
            noteSessionReplaced()
            saveWorkspaces()
            if tab.focusedPaneID == pane.id, activeProjectID == pane.projectID, NSApp.isActive {
                DispatchQueue.main.async { self.restoreFocusToActivePane() }
            }
        }
    }
}
