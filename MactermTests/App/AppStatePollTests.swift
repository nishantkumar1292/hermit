import Foundation
@testable import Macterm
import Testing

@MainActor
struct AppStatePollTests {
    /// A one-shot timer is still valid in its own callback. `reschedulePoll`
    /// took it for the next tick, and the poll stopped until the next event.
    @Test
    func the_poll_goes_on_while_its_delay_stays_the_same() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macterm-poll-\(UUID().uuidString)")
        let app = AppState(
            workspaceStore: WorkspaceStore(fileURL: folder.appendingPathComponent("workspaces.json")),
            projectFiles: ProjectFileStore(directoryURL: folder.appendingPathComponent("projects", isDirectory: true))
        )
        var ticks = 0
        app.isAppActive = { false }
        app.isAnyWindowVisible = {
            ticks += 1
            return true
        }
        app.notePollEvent()
        // The panes of the test host post poll events too, and each of them
        // starts a stopped poll again.
        app.observerTokens.removeAllObservers()
        ticks = 0
        for _ in 0 ..< 100 where ticks < 5 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ticks >= 5)
    }
}
