import Foundation

/// Only the name of a private file goes to the shell. The user reviews the
/// instructions and file references before starting the task.
struct AgentTaskLaunch {
    let project: Project
    let agent: ResumableAgentKind
    let prompt: String
    let references: [String]
    let isolated: Bool
    var suffix = String(UUID().uuidString.prefix(8)).lowercased()

    var branch: String { "hermit/\(suffix)" }

    var directory: String {
        guard isolated else { return project.path }
        let root = URL(fileURLWithPath: project.path)
        return root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-\(suffix)").path
    }

    var brief: String {
        guard !references.isEmpty else { return prompt }
        let files = references.map(\.debugDescription).joined(separator: "\n")
        return "\(prompt)\n\nProject files to read if needed\n\(files)"
    }

    var command: String {
        let program = agent == .antigravity ? "agy --prompt-interactive" : agent.defaultDisplayName
        return #" sh -c 'exec \#(program) "Read $HERMIT_HANDOFF and do the task in this folder. If you cannot read it, tell me."'"#
    }

    static func reference(_ url: URL, root: String) -> String? {
        let folder = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let path = url.resolvingSymlinksInPath().path
        let prefix = folder == "/" ? "/" : folder + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    func prepare() async -> Bool {
        guard project.path.hasPrefix("/"), !Project.isSynthetic(project.id) else { return false }
        guard isolated else { return FileManager.default.isExecutableFile(atPath: directory) }
        guard GitWorktrees.gitDir(atRoot: project.path) != nil, let git = ProjectGit.resolvedExecutable,
              !FileManager.default.fileExists(atPath: directory)
        else { return false }
        let args = ["-C", project.path] + ProjectGit.gitOptions
            + ["-c", "core.hooksPath=/dev/null", "worktree", "add", "-b", branch, "--", directory, "HEAD"]
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            .merging(["GIT_TERMINAL_PROMPT": "0"]) { _, new in new }
        let result = await ProcessRunner.run(git, args, environment: environment, timeout: .seconds(60))
        return result?.status == 0
    }
}
