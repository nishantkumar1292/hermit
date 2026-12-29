import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentTranscriptUpdatesTests {
    @Test
    func aWriteRefreshesChatWithThePollOff() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try FileHandle(forWritingTo: url)
        defer { try? writer.close() }
        var reads = 0
        let task = Task {
            await AgentTranscriptUpdates.observe(path: url.path, poll: nil) {
                reads += 1
                if reads == 1 { try? writer.write(contentsOf: Data("update".utf8)) }
            }
        }
        defer { task.cancel() }
        for _ in 0 ..< 100 where reads < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reads >= 2)
        task.cancel()
        await task.value
    }
}
