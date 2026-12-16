import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentHandoffFileTests {
    @Test
    func onlyExpiredBriefsAreRemoved() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let file = try AgentHandoffFile.write("Review this change", in: root)
        let other = root.appendingPathComponent("other.txt")
        try Data().write(to: other)
        #expect(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        AgentHandoffFile.removeExpired(in: root)
        #expect(try String(contentsOf: file, encoding: .utf8) == "Review this change")
        AgentHandoffFile.removeExpired(in: root, now: Date().addingTimeInterval(3601))
        #expect(!manager.fileExists(atPath: file.path))
        #expect(manager.fileExists(atPath: other.path))
    }
}
