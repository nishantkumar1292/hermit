import Foundation
@testable import Macterm
import Testing

@MainActor
struct SkillDiscoveryTests {
    @Test
    func parses_skill_markdown_frontmatter_and_multiline_description() {
        let md = """
        ---
        name: grill-me
        description: |
          Interview the user relentlessly about every branch of a design plan.
          Use before major architecture work.
        ---
        # Grill Me
        """
        let parsed = SkillDiscovery.parseSkillMarkdown(md, fallbackName: "fallback")
        #expect(parsed.name == "grill-me")
        #expect(parsed.description.contains("Interview the user"))
        #expect(parsed.description.contains("major architecture work."))
    }

    @Test
    func discovers_workspace_and_global_skills_with_project_precedence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hermit-skills-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let workspace = root.appendingPathComponent("repo")
        defer { try? FileManager.default.removeItem(at: root) }

        let userSkillDir = home.appendingPathComponent(".claude/skills/deploy")
        let projectSkillDir = workspace.appendingPathComponent(".claude/skills/deploy")
        let builtinSkillDir = home.appendingPathComponent(".gemini/antigravity-cli/builtin/skills/run-workflow")
        try FileManager.default.createDirectory(at: userSkillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectSkillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: builtinSkillDir, withIntermediateDirectories: true)

        try "---\nname: deploy\ndescription: Global deploy\n---\n".write(
            to: userSkillDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try "---\nname: deploy\ndescription: Project-specific deploy\n---\n".write(
            to: projectSkillDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try "---\nname: run-workflow\ndescription: Run parallel Python workflows\n---\n".write(
            to: builtinSkillDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try "# Repo Guide\nFollow Swift 6 rules.\n".write(
            to: workspace.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )

        let result = SkillDiscovery.discover(
            workingDirectory: workspace.path,
            harnessKind: .claude,
            homeDirectory: home.path
        )

        let deploy = try #require(result.skills.first { $0.name == "deploy" })
        #expect(deploy.source == .project)
        #expect(deploy.description == "Project-specific deploy")
        #expect(result.skills.contains { $0.name == "run-workflow" && $0.source == .antigravityBuiltin })
        #expect(result.skills.contains { $0.name == "AGENTS.md" && $0.source == .agentsGuide })
        #expect(result.slashCommands.contains { $0.name == "/deploy" && $0.source == .skill })
        #expect(result.slashCommands.contains { $0.name == "/compact" && $0.source == .builtin })
    }

    @Test
    func detects_live_skill_recommendations_in_model_output() {
        let skills = [
            AgentSessionSkill(name: "grill-me", description: "Design interview", sourcePath: "/a", source: .project),
            AgentSessionSkill(name: "asd-ste100", description: "STE writing", sourcePath: "/b", source: .project),
        ]
        let matches = SkillDiscovery.matchRecommendedSkills(
            in: "I recommend you use `/grill-me` before implementing this architecture.",
            knownSkills: skills
        )
        #expect(matches["grill-me"] != nil)
        #expect(matches["asd-ste100"] == nil)
    }
}
