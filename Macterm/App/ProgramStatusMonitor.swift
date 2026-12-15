import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "ProgramStatusMonitor")

/// A session's unattached pane-channel event stream for observing OSC 7501
/// `program_status` messages without attaching as a terminal viewer.
struct PaneStatusSubscription {
    let events: AsyncStream<PaneChannelEvent>
    let close: @Sendable () async -> Void

    init(channel: PaneChannel) {
        events = channel.events
        close = { await channel.close() }
    }

    init(
        events: AsyncStream<PaneChannelEvent>,
        close: @escaping @Sendable () async -> Void = {}
    ) {
        self.events = events
        self.close = close
    }
}

/// Watches unattached v2 pane channels for live panes and delivers OSC 7501
/// `program_status` updates to `AppState`.
///
/// An unattached channel never sends `attach`, so the session delivers no raw
/// terminal output bytes, keeps its attached client count unchanged, and does
/// not wake for foreground polling. The session sends its current
/// `program_status` records immediately after handshake and pushes each later
/// change in real time.
@MainActor
final class ProgramStatusMonitor {
    enum Target: Equatable {
        case local(session: String)
        case remote(remote: ProjectPath, session: String)

        var isRemote: Bool {
            if case .remote = self { return true }
            return false
        }
    }

    private struct Watcher {
        let token: UUID
        let target: Target
        var subscription: PaneStatusSubscription?
        let task: Task<Void, Never>
    }

    private struct CleanupEntry {
        let task: Task<Void, Never>
        var close: (@Sendable () async -> Void)?
    }

    private let openLocal: @Sendable (String) async -> PaneStatusSubscription?
    private let openRemote: @Sendable (ProjectPath, String) async -> PaneStatusSubscription?
    private let now: () -> Date
    private let retryInterval: TimeInterval
    private let reconnectInterval: TimeInterval
    private let onProgramStatus: @MainActor (String, [MactermProtocol.ProgramRecord]) -> Void
    private let onUnexpectedDisconnect: @MainActor (String, Bool) -> Void

    private var watchers: [String: Watcher] = [:]
    private var retryAfter: [String: Date] = [:]
    /// Lock-protected task/close registry so `deinit` (which is nonisolated in
    /// Swift 6) can cancel every watcher and close open channels cleanly.
    private let cleanup = OSAllocatedUnfairLock<[UUID: CleanupEntry]>(initialState: [:])

    init(
        openLocal: @escaping @Sendable (String) async -> PaneStatusSubscription?,
        openRemote: @escaping @Sendable (ProjectPath, String) async -> PaneStatusSubscription?,
        now: @escaping () -> Date = Date.init,
        retryInterval: TimeInterval = 5,
        reconnectInterval: TimeInterval = 2,
        onProgramStatus: @escaping @MainActor (String, [MactermProtocol.ProgramRecord]) -> Void,
        onUnexpectedDisconnect: @escaping @MainActor (String, Bool) -> Void = { _, _ in }
    ) {
        self.openLocal = openLocal
        self.openRemote = openRemote
        self.now = now
        self.retryInterval = retryInterval
        self.reconnectInterval = reconnectInterval
        self.onProgramStatus = onProgramStatus
        self.onUnexpectedDisconnect = onUnexpectedDisconnect
    }

    deinit {
        stopAllCleanup()
    }

    /// True while a watcher task is active or opening for `session`.
    func isWatching(session: String) -> Bool {
        watchers[session] != nil
    }

    /// Clear retry backoffs so new or reconnected sessions open on the next
    /// `reconcile`.
    func clearRetryBackoff() {
        retryAfter.removeAll()
    }

    /// Align active watchers with `targets` (keyed by `sessionName`). Closes
    /// channels for removed sessions and opens channels for newly eligible ones.
    func reconcile(targets: [String: Target]) {
        for (session, watcher) in watchers where targets[session] != watcher.target {
            stopWatcher(session: session)
        }
        for session in Array(retryAfter.keys) where targets[session] == nil {
            retryAfter.removeValue(forKey: session)
        }
        let current = now()
        for (session, target) in targets {
            guard watchers[session] == nil else { continue }
            if let deadline = retryAfter[session], current < deadline { continue }
            startWatcher(session: session, target: target)
        }
    }

    /// Cancel every watcher task and close every open channel.
    func stopAll() {
        watchers.removeAll()
        retryAfter.removeAll()
        stopAllCleanup()
    }

    private func startWatcher(session: String, target: Target) {
        let token = UUID()
        let openLocal = openLocal
        let openRemote = openRemote
        let task = Task { [weak self] in
            let subscription: PaneStatusSubscription? = switch target {
            case let .local(name):
                await openLocal(name)
            case let .remote(remote, name):
                await openRemote(remote, name)
            }
            guard let self else {
                if let subscription { await subscription.close() }
                return
            }
            await self.runWatcher(
                session: session,
                target: target,
                token: token,
                subscription: subscription
            )
        }
        cleanup.withLock { $0[token] = CleanupEntry(task: task, close: nil) }
        watchers[session] = Watcher(token: token, target: target, subscription: nil, task: task)
    }

    private func runWatcher(
        session: String,
        target: Target,
        token: UUID,
        subscription: PaneStatusSubscription?
    ) async {
        guard !Task.isCancelled, watchers[session]?.token == token else {
            if let subscription { await subscription.close() }
            return
        }
        guard let subscription else {
            removeRegistry(session: session, token: token)
            retryAfter[session] = now().addingTimeInterval(retryInterval)
            return
        }
        watchers[session]?.subscription = subscription
        cleanup.withLock { $0[token]?.close = subscription.close }
        retryAfter.removeValue(forKey: session)

        var sawExit = false
        for await event in subscription.events {
            if Task.isCancelled { break }
            guard watchers[session]?.token == token else { break }
            switch event {
            case let .programStatus(status):
                onProgramStatus(session, status.records)
            case .exit:
                sawExit = true
                onProgramStatus(session, [])
            default:
                break
            }
        }

        let stillOwned = watchers[session]?.token == token
        let wasCancelled = Task.isCancelled
        removeRegistry(session: session, token: token)
        if wasCancelled {
            await subscription.close()
            return
        }
        if stillOwned, !sawExit {
            logger.debug("program status watcher disconnected for \(session, privacy: .public)")
            retryAfter[session] = now().addingTimeInterval(reconnectInterval)
            onUnexpectedDisconnect(session, target.isRemote)
        }
    }

    private func stopWatcher(session: String) {
        guard let watcher = watchers.removeValue(forKey: session) else { return }
        let entry = cleanup.withLock { $0.removeValue(forKey: watcher.token) }
        watcher.task.cancel()
        if let close = watcher.subscription?.close ?? entry?.close {
            Task { await close() }
        }
    }

    private func removeRegistry(session: String, token: UUID) {
        if watchers[session]?.token == token {
            watchers.removeValue(forKey: session)
        }
        cleanup.withLock { _ = $0.removeValue(forKey: token) }
    }

    nonisolated private func stopAllCleanup() {
        let entries = cleanup.withLock { map -> [CleanupEntry] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for entry in entries {
            entry.task.cancel()
            if let close = entry.close {
                Task { await close() }
            }
        }
    }
}
