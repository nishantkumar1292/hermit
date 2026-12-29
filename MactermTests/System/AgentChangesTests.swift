import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentChangesTests {
    @Test
    func lineNumbersTrackBothSidesAcrossHunks() throws {
        let patch = """
        --- a/file
        +++ b/file
        @@ -7,3 +7,4 @@ name
         keep
        -remove
        +++new\r
        +more
         tail
        @@ -71 +72 @@
        ---old
        +new
        \\ No newline at end of file
        """
        let lines = try AgentChanges.parse(patch)
        #expect(lines.map(\.number) == [7, 8, 8, 9, 10, 71, 72])
        #expect(lines.filter(\.startsHunk).map(\.id) == [5])
        #expect(lines.map(\.text) == ["keep", "remove", "++new", "more", "tail", "--old", "new"])
        let file = AgentChanges.File(root: "/repo", path: "a file.swift", scope: .staged)
        #expect(lines[5].location(in: file) == #""a file.swift":71 (staged, removed)"#)
        #expect(file.matches("a file.swift"))
        #expect(file.matches("/repo/a file.swift"))
        #expect(!file.matches("/elsewhere/a file.swift"))
        let temp = AgentChanges.File(root: "/private/tmp/project", path: "Runner.swift", scope: .untracked)
        #expect(temp.matches("/tmp/project/Runner.swift"))
        #expect(!temp.matches("/tmp/other/Runner.swift"))
    }

    @Test
    func newFileKeepsEmptyLinesAndDoesNotParseContentAsPatchHeaders() throws {
        let lines = try AgentChanges.parse("\n@@ -1 +9 @@\r\n+++ text\n", isNew: true)
        #expect(lines.map(\.text) == ["", "@@ -1 +9 @@", "+++ text"])
        #expect(lines.map(\.number) == [1, 2, 3])
        #expect(throws: AgentChanges.Failure.tooLarge) {
            try AgentChanges.parse(String(repeating: "a", count: 4097), isNew: true)
        }
    }

    @Test(.enabled(if: ProjectGit.resolvedExecutable != nil))
    func gitReadsEachSideSeparatelyAndSkipsUnsafeFiles() async throws {
        let git = try #require(ProjectGit.resolvedExecutable)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("a folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func run(_ commands: String...) async throws {
            let result = await ProcessRunner.run(
                git, ["-C", root.path] + commands,
                environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"],
                timeout: .seconds(5)
            )
            try #require(result?.status == 0)
        }
        try await run("init", "-q")
        let file = root.appendingPathComponent("file [1].txt")
        try Data("staged\n".utf8).write(to: file)
        try await run("add", "--", ":(literal)file [1].txt")
        try Data("edited\n".utf8).write(to: file)
        try await run("config", "diff.external", "/usr/bin/false")
        try await run("config", "diff.test.textconv", "/usr/bin/false")
        try Data("*.txt diff=test\n".utf8).write(to: root.appendingPathComponent(".gitattributes"))
        try Data("user\n".utf8).write(to: folder.appendingPathComponent("draft"))
        try Data("hidden".utf8).write(to: root.appendingPathComponent(".env.test"))
        try Data([0, 1, 2]).write(to: root.appendingPathComponent("blob"))
        try Data("hidden".utf8).write(to: root.appendingPathComponent("new\nline"))
        try Data("PRIVATE KEY".utf8).write(to: root.appendingPathComponent("private.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: file)

        let files = try await AgentChanges.files(in: folder.path)
        let staged = try #require(files.first { $0.scope == .staged })
        let working = try #require(files.first { $0.scope == .unstaged })
        let added = try #require(files.first { $0.path == "a folder/draft" })
        #expect(try await AgentChanges.lines(for: staged).map(\.text) == ["staged"])
        #expect(try await AgentChanges.lines(for: working).map(\.text) == ["staged", "edited"])
        for path in [".env.test", "blob", "link", "new\nline", "private.txt"] {
            let rejected = try #require(files.first { $0.path == path })
            await #expect(throws: AgentChanges.Failure.noPreview) { try await AgentChanges.lines(for: rejected) }
        }
        #expect(try await AgentChanges.lines(for: added).map(\.text) == ["user"])
    }
}
