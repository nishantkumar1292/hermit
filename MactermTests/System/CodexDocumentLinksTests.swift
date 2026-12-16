import Foundation
@testable import Macterm
import SQLite3
import Testing

@MainActor
struct CodexDocumentLinksTests {
    @Test
    func matchesOnlyCellsInTheLabel() {
        var links = CodexDocumentLinks()
        links.add(markdown: "[**Open the interactive report**](</tmp/Sample report.html>)", directory: "/project")
        let row = "• Open the interactive report"
        let expected = "file:///tmp/Sample%20report.html"
        #expect(links.destination(row: row, suffix: "Open the interactive report")?.absoluteString == expected)
        #expect(links.destination(row: row, suffix: "interactive report")?.absoluteString == expected)
        #expect(links.destination(row: row, suffix: "t")?.absoluteString == expected)
        #expect(links.destination(row: row, suffix: row) == nil)
        #expect(links.destination(row: row, suffix: "") == nil)
        #expect(links.destination(row: row, suffix: "different row") == nil)
        #expect(links.destination(row: "No report here", suffix: "report here") == nil)
    }

    @Test
    func resolvesPathsAgainstTheConversationDirectory() {
        var links = CodexDocumentLinks()
        links.add(markdown: "See [the guide](notes/guide.md) or [the report](file:///tmp/report%201.htm).", directory: "/project")
        let row = "  See the guide or the report."
        #expect(links.destination(row: row, suffix: "guide or the report.")?.absoluteString == "file:///project/notes/guide.md")
        #expect(links.destination(row: row, suffix: "report.")?.absoluteString == "file:///tmp/report%201.htm")
        #expect(links.destination(row: row, suffix: "or the report.") == nil)
    }

    @Test
    func requiresMatchingTextAroundTheLink() {
        var links = CodexDocumentLinks()
        links.add(markdown: "[Read the report](/tmp/report.html)", directory: "/project")
        #expect(links.destination(row: "› Read the report", suffix: "the report") == nil)
        #expect(links.destination(row: "  Read the report later", suffix: "the report later") == nil)
        #expect(links.destination(row: "• Read the report   │ more", suffix: "the report   │ more")?.path == "/tmp/report.html")
        #expect(links.destination(row: "  the report", suffix: "report")?.path == "/tmp/report.html")
        #expect(links.destination(row: "  the report", suffix: "port")?.path == "/tmp/report.html")
    }

    @Test
    func readsOnlyAssistantLinksFromTheBoundThread() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let codex = home.appendingPathComponent(".codex")
        let sessions = codex.appendingPathComponent("sessions/2026/12/16")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let path = sessions.appendingPathComponent("rollout-2026-12-16T19-58-12-\(id).jsonl")
        let messages = """
        {"type":"event_msg","payload":{"type":"user_message","message":"[Report](/tmp/user.html)"}}
        {"type":"response_item","payload":{"type":"function_call_output","output":"[Report](/tmp/tool.html)"}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[
        {"type":"Text","text":"[**Report**](<summary page.html>)"}]}}}
        """.replacingOccurrences(of: "[\n", with: "[")
        try messages.write(to: path, atomically: true, encoding: .utf8)
        var db: OpaquePointer?
        try #require(sqlite3_open(codex.appendingPathComponent("state_5.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE threads(id TEXT, rollout_path TEXT, cwd TEXT, archived INTEGER);
        INSERT INTO threads VALUES('\(id)', '\(path.path)', '/work', 0);
        """
        try #require(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        let links = CodexDocumentLinks.load(threadID: id, previous: CodexDocumentLinks(), home: home.path)
        #expect(links.destination(row: "• Report", suffix: "port")?.absoluteString == "file:///work/summary%20page.html")
        #expect(CodexDocumentLinks.load(threadID: UUID().uuidString, previous: links, home: home.path).isEmpty)
    }

    @Test
    func ignoresCodeAndAmbiguousLabels() {
        var links = CodexDocumentLinks()
        links.add(markdown: "`[code](/tmp/code.html)`", directory: "/project")
        links.add(markdown: "[Read](/tmp/first.html)", directory: "/project")
        links.add(markdown: "[Read](/tmp/second.html)", directory: "/project")
        links.add(markdown: "[Open](/tmp/a.html) or [Open](/tmp/b.html)", directory: "/project")
        #expect(links.destination(row: "  code", suffix: "code") == nil)
        #expect(links.destination(row: "• Read", suffix: "Read") == nil)
        #expect(links.destination(row: "  Open", suffix: "Open") == nil)
        #expect(links.destination(row: "  Open or Open", suffix: "Open")?.path == "/tmp/b.html")
    }

    @Test(arguments: ["https://example.com", "file://remote/path.html", "vscode://file/tmp/example", "/tmp/r.html?q", "/tmp/r.html#id"])
    func leavesOtherTargetsToTheProgram(_ target: String) {
        var links = CodexDocumentLinks()
        links.add(markdown: "[Read](\(target))", directory: "/project")
        #expect(links.destination(row: "• Read", suffix: "Read") == nil)
    }

    @Test
    func opensOnlyRegularNonExecutableHTMLFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "report.HTM")
        #expect(CodexDocumentLinks.report(file) == nil)
        try "<p>Report</p>".write(to: file, atomically: true, encoding: .utf8)
        #expect(CodexDocumentLinks.report(file) == file.resolvingSymlinksInPath())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        #expect(CodexDocumentLinks.report(file) == nil)
        let text = root.appending(path: "notes.md")
        try "notes".write(to: text, atomically: true, encoding: .utf8)
        let alias = root.appending(path: "notes.html")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: text)
        #expect(CodexDocumentLinks.report(text) == nil)
        #expect(CodexDocumentLinks.report(alias) == nil)
    }
}
