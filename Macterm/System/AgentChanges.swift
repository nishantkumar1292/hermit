import Foundation

/// Each entry compares one side of the index. A partially staged file has two entries.
enum AgentChanges {
    enum Scope: CaseIterable {
        case unstaged
        case staged
        case untracked
        case conflict
    }

    struct File: Hashable {
        let root: String
        let path: String
        let scope: Scope

        func matches(_ reference: String) -> Bool {
            if reference == path { return true }
            guard reference.hasPrefix("/") else { return false }
            return ProjectPath.physicalTemporaryPath(reference) == ProjectPath.physicalTemporaryPath(root + "/" + path)
        }
    }

    struct Line: Identifiable {
        let id: Int
        let number: Int
        let text: String
        let kind: Character
        let startsHunk: Bool

        func location(in file: File) -> String {
            let side = kind == "-" ? "removed" : "current"
            return "\(file.path.debugDescription):\(number) (\(file.scope), \(side))"
        }
    }

    enum Failure: Error {
        case unavailable
        case noPreview
        case tooLarge
    }

    private static let limit = 1_048_576

    static func files(in directory: String) async throws -> [File] {
        let top = try await git(["rev-parse", "--show-toplevel"], in: directory)
        guard top.first == "/", top.last == "\n" else { throw Failure.unavailable }
        let root = String(top.dropLast())
        let status = try await git([
            "status", "--porcelain=v1", "-z", "--no-renames", "--ignore-submodules=all", "--untracked-files=all",
        ], in: root)
        // Read the two status columns and the space as scalars. A path can start with a combining mark.
        let entries = status.unicodeScalars.split(separator: "\0", maxSplits: 2000)
        guard entries.count <= 2000 else { throw Failure.tooLarge }
        let files = entries.flatMap { entry -> [File] in
            let path = String(entry.dropFirst(3))
            let code = String(entry.prefix(2))
            let staged = File(root: root, path: path, scope: .staged)
            let unstaged = File(root: root, path: path, scope: .unstaged)
            if code == "??" {
                return [File(root: root, path: path, scope: .untracked)]
            }
            if code.contains("U") || code == "AA" || code == "DD" {
                return [File(root: root, path: path, scope: .conflict)]
            }
            if code.last == " " {
                return [staged]
            }
            return code.first == " " ? [unstaged] : [unstaged, staged]
        }
        return Scope.allCases.flatMap { scope in files.filter { $0.scope == scope } }
    }

    static func lines(for file: File) async throws -> [Line] {
        let path = file.path
        guard !path.contains("\u{FFFD}"), !path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !GitStatusParser.isLeftOutOfDiff(path), file.scope != .conflict
        else { throw Failure.noPreview }
        let isNew = file.scope == .untracked
        let text: String
        if isNew {
            text = try untracked(file)
        } else {
            let args = ["diff", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=all", "-U3"]
            let staged = file.scope == .staged ? ["--cached"] : []
            text = try await git(args + staged + ["--", ":(top,literal)" + path], in: file.root)
        }
        guard !text.contains("PRIVATE KEY"), !text.contains("\0"), !text.contains("\u{FFFD}") else { throw Failure.noPreview }
        return try parse(text, isNew: isNew)
    }

    static func parse(_ text: String, isNew: Bool = false) throws -> [Line] {
        var lines: [Line] = []
        var old = 0
        var new = isNew ? 1 : 0
        var startsHunk = false
        let rows = text.unicodeScalars.split(separator: "\n", maxSplits: 12000, omittingEmptySubsequences: false)
        guard rows.count <= 12000 else { throw Failure.tooLarge }
        for var row in rows {
            if row.endIndex == text.endIndex, row.isEmpty {
                break
            }
            if row.last == "\r" {
                row = row.dropLast()
            }
            guard row.count <= 4096, lines.count < 10000 else { throw Failure.tooLarge }
            let content = String(row)
            if !isNew, content.hasPrefix("@@ ") {
                let starts = content.split(separator: " ", maxSplits: 3)
                guard starts.count == 4, let before = Int(starts[1].dropFirst().prefix { $0 != "," }),
                      let after = Int(starts[2].dropFirst().prefix { $0 != "," }),
                      before >= 0, before <= Int32.max, after >= 0, after <= Int32.max
                else { throw Failure.noPreview }
                old = before
                new = after
                startsHunk = !lines.isEmpty
                continue
            }
            guard old > 0 || new > 0 else { continue }
            let kind: Character = isNew ? "+" : Character(row.first ?? "?")
            guard kind == "+" || kind == "-" || kind == " " else { continue }
            let body = isNew ? content : String(row.dropFirst())
            lines.append(Line(id: lines.count, number: kind == "-" ? old : new, text: body, kind: kind, startsHunk: startsHunk))
            startsHunk = false
            if kind != "+" {
                old += 1
            }
            if kind != "-" {
                new += 1
            }
        }
        guard !lines.isEmpty else { throw Failure.noPreview }
        return lines
    }

    /// A file or any of its parent folders can become a symlink after the status read.
    private static func untracked(_ file: File) throws -> String {
        let descriptor = open(file.root + "/" + file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw Failure.noPreview }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.noPreview }
        guard info.st_size <= limit else { throw Failure.tooLarge }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
              let text = String(data: data, encoding: .utf8)
        else { throw Failure.noPreview }
        return text
    }

    private static func git(_ arguments: [String], in directory: String) async throws -> String {
        try Task.checkCancellation()
        guard let executable = ProjectGit.resolvedExecutable, directory.hasPrefix("/") else { throw Failure.unavailable }
        // Bound both streams before ProcessRunner collects them. Keep all paths out of the script.
        let script = "set -o pipefail; \"$@\" 2>/dev/null | /usr/bin/head -c \(limit + 1)"
        let args = ["-c", script, "sh", executable, "-C", directory] + ProjectGit.gitOptions + arguments
        let environment = [
            "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "LC_ALL": "C",
        ]
        guard let result = await ProcessRunner.run("/bin/bash", args, environment: environment, timeout: ProjectGit.timeout)
        else { throw Failure.unavailable }
        guard result.stdout.utf8.count <= limit else { throw Failure.tooLarge }
        guard result.status == 0 else { throw Failure.unavailable }
        return result.stdout
    }
}
