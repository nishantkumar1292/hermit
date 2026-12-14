import Foundation
@testable import Macterm
import Testing

@MainActor
struct ProgramStatusMonitorTests {
    @Test
    func reconcile_opensWatchersDeliversStatusAndClosesRemovedSessions() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: PaneChannelEvent.self)
        let closed = LockedBox(false)
        var received: [(String, [MactermProtocol.ProgramRecord])] = []

        let monitor = ProgramStatusMonitor(
            openLocal: { _ in
                PaneStatusSubscription(
                    events: stream,
                    close: {
                        closed.mutate { $0 = true }
                        continuation.finish()
                    }
                )
            },
            openRemote: { _, _ in nil },
            onProgramStatus: { session, records in
                received.append((session, records))
            }
        )

        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        #expect(monitor.isWatching(session: "s1"))

        let working = MactermProtocol.ProgramRecord(state: .working, app: "antigravity")
        continuation.yield(.programStatus(.init(records: [working])))
        try await waitUntil { received.count == 1 }
        #expect(received[0].0 == "s1")
        #expect(received[0].1 == [working])

        monitor.reconcile(targets: [:])
        #expect(!monitor.isWatching(session: "s1"))
        try await waitUntil { closed.value }
    }

    @Test
    func exitEventClearsStatusWithoutUnexpectedDisconnectCallback() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: PaneChannelEvent.self)
        var received: [[MactermProtocol.ProgramRecord]] = []
        var disconnected: [String] = []

        let monitor = ProgramStatusMonitor(
            openLocal: { _ in PaneStatusSubscription(events: stream) },
            openRemote: { _, _ in nil },
            onProgramStatus: { _, records in received.append(records) },
            onUnexpectedDisconnect: { session, _ in disconnected.append(session) }
        )

        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        continuation.yield(.programStatus(.init(records: [.init(state: .working)])))
        continuation.yield(.exit(.init(code: 0, signal: nil)))
        continuation.finish()

        try await waitUntil { received.count == 2 && !monitor.isWatching(session: "s1") }
        #expect(received[0].first?.state == .working)
        #expect(received[1].isEmpty)
        #expect(disconnected.isEmpty)
    }

    @Test
    func unexpectedDisconnectTriggersCallbackAndBackoff() async throws {
        let nowBox = LockedBox(Date(timeIntervalSince1970: 100))
        let opens = LockedBox(0)
        var disconnected: [(String, Bool)] = []

        let monitor = ProgramStatusMonitor(
            openLocal: { _ in
                opens.mutate { $0 += 1 }
                let (stream, continuation) = AsyncStream.makeStream(of: PaneChannelEvent.self)
                continuation.finish()
                return PaneStatusSubscription(events: stream)
            },
            openRemote: { _, _ in nil },
            now: { nowBox.value },
            retryInterval: 5,
            reconnectInterval: 2,
            onProgramStatus: { _, _ in },
            onUnexpectedDisconnect: { session, isRemote in
                disconnected.append((session, isRemote))
            }
        )

        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        try await waitUntil { disconnected.count == 1 && !monitor.isWatching(session: "s1") }
        #expect(disconnected[0].0 == "s1")
        #expect(!disconnected[0].1)
        #expect(opens.value == 1)

        // Within reconnect backoff: reconcile does not immediately re-open.
        nowBox.mutate { $0 = Date(timeIntervalSince1970: 101) }
        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        #expect(!monitor.isWatching(session: "s1"))
        #expect(opens.value == 1)

        // Clearing backoff or passing the deadline allows re-opening.
        monitor.clearRetryBackoff()
        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        try await waitUntil { opens.value == 2 }
    }

    @Test
    func failedOpenRespectsRetryBackoffUntilElapsed() async throws {
        let nowBox = LockedBox(Date(timeIntervalSince1970: 200))
        let attempts = LockedBox(0)

        let monitor = ProgramStatusMonitor(
            openLocal: { _ in
                attempts.mutate { $0 += 1 }
                return nil
            },
            openRemote: { _, _ in nil },
            now: { nowBox.value },
            retryInterval: 5,
            onProgramStatus: { _, _ in }
        )

        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        try await waitUntil { attempts.value == 1 && !monitor.isWatching(session: "s1") }

        nowBox.mutate { $0 = Date(timeIntervalSince1970: 204) }
        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        #expect(!monitor.isWatching(session: "s1"))
        #expect(attempts.value == 1)

        nowBox.mutate { $0 = Date(timeIntervalSince1970: 205) }
        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        try await waitUntil { attempts.value == 2 }
    }

    @Test
    func cancelWhileOpeningClosesLateSubscription() async throws {
        let gate = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        let closed = LockedBox(false)

        let monitor = ProgramStatusMonitor(
            openLocal: { _ in
                await withCheckedContinuation { cont in
                    gate.mutate { $0 = cont }
                }
                let (stream, _) = AsyncStream.makeStream(of: PaneChannelEvent.self)
                return PaneStatusSubscription(
                    events: stream,
                    close: { closed.mutate { $0 = true } }
                )
            },
            openRemote: { _, _ in nil },
            onProgramStatus: { _, _ in }
        )

        monitor.reconcile(targets: ["s1": .local(session: "s1")])
        try await waitUntil { gate.value != nil }

        // Remove the session while `openLocal` is still suspended.
        monitor.reconcile(targets: [:])
        gate.value?.resume()

        try await waitUntil { closed.value }
        #expect(!monitor.isWatching(session: "s1"))
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ predicate: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !predicate() {
            if clock.now >= deadline {
                Issue.record("timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
