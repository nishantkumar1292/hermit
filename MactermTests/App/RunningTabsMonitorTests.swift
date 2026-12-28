import Foundation
@testable import Macterm
import Observation
import Testing

@MainActor
struct RunningTabsMonitorTests {
    @MainActor @Observable
    final class Source {
        var status = TabStatus.idle
        let tabID = UUID()
        @ObservationIgnored
        var now = Date(timeIntervalSinceReferenceDate: 0)
        @ObservationIgnored
        var isPointerBusy = true
    }

    private func monitor(_ source: Source) -> RunningTabsMonitor {
        RunningTabsMonitor(
            observe: { [.init(projectID: UUID(), tabID: source.tabID, status: source.status)] },
            isPointerBusy: { source.isPointerBusy },
            now: { source.now }
        )
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test
    func it_follows_each_status_change_with_no_poll() async {
        let source = Source()
        let monitor = monitor(source)
        monitor.start()
        source.status = .needsYou
        await waitUntil { !monitor.entries.isEmpty }
        #expect(monitor.entries.map(\.status) == [.needsYou])
        // The second change: the observation arms itself again.
        source.status = .running
        await waitUntil { monitor.entries.first?.status == .running }
        #expect(monitor.entries.map(\.status) == [.running])
    }

    @Test
    func only_a_pointer_that_moves_over_a_sidebar_holds_the_rows() {
        let source = Source()
        let monitor = monitor(source)
        source.status = .needsYou
        let (native, overlay) = (UUID(), UUID())
        monitor.setPointer(isOver: true, sidebar: native)
        monitor.setPointer(isOver: true, sidebar: overlay)
        monitor.setPointer(isOver: false, sidebar: overlay)
        monitor.refresh()
        #expect(monitor.entries.isEmpty)
        // It rests there, as after a click on a tab.
        source.isPointerBusy = false
        monitor.refresh()
        #expect(monitor.entries.count == 1)
    }
}
