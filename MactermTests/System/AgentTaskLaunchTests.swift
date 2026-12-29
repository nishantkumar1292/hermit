import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentTaskLaunchTests {
    @Test
    func instructionsAndFileNamesNeverEnterTheCommand() {
        let project = Project(name: "Example", path: "/tmp/example")
        for kind in ResumableAgentKind.allCases {
            let task = AgentTaskLaunch(
                project: project,
                agent: kind,
                prompt: "'$(echo prompt)'\n--extra",
                references: ["file $(echo text).md"],
                isolated: false
            )
            #expect(task.command.contains("exec " + kind.defaultDisplayName + " "))
            #expect(!task.command.contains("echo"))
            #expect(task.brief.contains("$(echo text)"))
            #expect(task.brief.hasPrefix(task.prompt))
            #expect(task.directory == project.path)
        }
        let root = "/tmp/example"
        #expect(AgentTaskLaunch.reference(URL(fileURLWithPath: "/tmp/example2/test"), root: root) == nil)
        #expect(AgentTaskLaunch.reference(URL(fileURLWithPath: "/tmp/example/Sources/test.swift"), root: root) == "Sources/test.swift")
    }

    @Test
    func allCommandsReadTheSelectedBriefInALocalShell() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Task \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(name: "Test", path: root.path)
        for agent in ResumableAgentKind.allCases {
            let task = AgentTaskLaunch(project: project, agent: agent, prompt: "Keep $(exit) '\n", references: ["file A"], isolated: false)
            let brief = try AgentHandoffFile.write(task.brief, in: root)
            let tool = root.appendingPathComponent(agent.defaultDisplayName)
            let script = """
            #!/bin/sh
            if [ "$1" = "--prompt-interactive" ]; then shift; fi
            test "$#" = 1 || exit 2
            case "$1" in *"$HERMIT_HANDOFF"*) /bin/cat "$HERMIT_HANDOFF" ;; *) exit 3 ;; esac
            """
            try script.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
            for command in [task.command, agent.handoffCommand] {
                let result = await ProcessRunner.run(
                    "/bin/sh",
                    ["-c", command],
                    environment: ["PATH": root.path + ":/bin", "HERMIT_HANDOFF": brief.path],
                    timeout: .seconds(3)
                )
                #expect(result?.status == 0)
                #expect(result?.stdout == task.brief)
            }
        }
    }

    @Test(.enabled(if: ProjectGit.resolvedExecutable != nil))
    func isolatedTaskLeavesOriginalEditsAlone() async throws {
        let git = try #require(ProjectGit.resolvedExecutable)
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = parent.appendingPathComponent("A project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        for args in [["init"], ["-c", "user.name=Test", "-c", "user.email=t@example.com", "commit", "--allow-empty", "-m", "test"]] {
            let result = await ProcessRunner.run(git, ["-C", root.path] + args, environment: environment, timeout: .seconds(5))
            try #require(result?.status == 0)
        }
        let newFile = root.appendingPathComponent("pending")
        try Data().write(to: newFile)
        let task = AgentTaskLaunch(
            project: Project(name: "project", path: root.path),
            agent: .codex,
            prompt: "test",
            references: [],
            isolated: true
        )
        try #require(await task.prepare())
        #expect(FileManager.default.fileExists(atPath: newFile.path))
        #expect(!FileManager.default.fileExists(atPath: task.directory + "/pending"))
        #expect(GitWorktrees.list(projectRoot: root.path).first?.head == .branch(task.branch))
        #expect(await !task.prepare())
    }
}
