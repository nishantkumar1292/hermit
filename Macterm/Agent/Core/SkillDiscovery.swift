import Foundation

/// Discovers workspace and user skills, builds harness slash command lists,
/// and detects live skill recommendations in model or system output.
enum SkillDiscovery {
    /// Result bundle returned by `discover`.
    struct DiscoveryResult: Hashable {
        var skills: [AgentSessionSkill]
        var slashCommands: [AgentSlashCommand]
    }

    /// Scans workspace and global harness directories for skills and builds the combined slash command list.
    static func discover(
        workingDirectory: String,
        harnessKind: AgentHarnessKind,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> DiscoveryResult {
        var skillsByName: [String: AgentSessionSkill] = [:]

        let scanLocations: [(path: String, source: AgentSkillSource)] = [
            ("\(homeDirectory)/.gemini/antigravity-cli/builtin/skills", .antigravityBuiltin),
            ("\(homeDirectory)/.gemini/antigravity-cli/skills", .antigravityUser),
            ("\(homeDirectory)/.gemini/skills", .antigravityUser),
            ("\(homeDirectory)/.codex/skills", .userCodex),
            ("\(homeDirectory)/.codex/prompts", .userCodex),
            ("\(homeDirectory)/.claude/skills", .userClaude),
            ("\(homeDirectory)/.claude/commands", .userClaude),
            ("\(workingDirectory)/.agent/skills", .project),
            ("\(workingDirectory)/.gemini/skills", .project),
            ("\(workingDirectory)/.agents/skills", .project),
            ("\(workingDirectory)/.codex/skills", .project),
            ("\(workingDirectory)/.claude/skills", .project),
            ("\(workingDirectory)/.claude/commands", .project),
        ]

        // Later entries override earlier entries of the same skill name so project skills win.
        for location in scanLocations {
            for skill in scanSkillDirectory(location.path, source: location.source, fileManager: fileManager) {
                skillsByName[skill.name.lowercased()] = skill
            }
        }

        // Also surface workspace AGENTS.md / CLAUDE.md guides when present.
        for guideName in ["AGENTS.md", "CLAUDE.md"] {
            let guidePath = (workingDirectory as NSString).appendingPathComponent(guideName)
            if fileManager.fileExists(atPath: guidePath),
               skillsByName[guideName.lowercased()] == nil
            {
                let summary = extractMarkdownSummary(at: guidePath) ?? "Repository instructions for coding agents."
                skillsByName[guideName.lowercased()] = AgentSessionSkill(
                    name: guideName,
                    description: summary,
                    sourcePath: guidePath,
                    source: .agentsGuide
                )
            }
        }

        let sortedSkills = skillsByName.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        var commandsByName: [String: AgentSlashCommand] = [:]
        for command in builtinSlashCommands(for: harnessKind) {
            commandsByName[command.name.lowercased()] = command
        }
        for skill in sortedSkills where skill.source != .agentsGuide {
            let commandName = "/\(skill.name)"
            if commandsByName[commandName.lowercased()] == nil {
                commandsByName[commandName.lowercased()] = AgentSlashCommand(
                    name: commandName,
                    description: skill.description,
                    harnessKind: harnessKind,
                    source: .skill
                )
            }
        }

        let sortedCommands = commandsByName.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        return DiscoveryResult(skills: sortedSkills, slashCommands: sortedCommands)
    }

    /// Built-in slash commands supported by each harness.
    static func builtinSlashCommands(for harnessKind: AgentHarnessKind) -> [AgentSlashCommand] {
        switch harnessKind {
        case .codex:
            [
                AgentSlashCommand(name: "/model", description: "Switch active model or reasoning effort", harnessKind: .codex),
                AgentSlashCommand(name: "/plan", description: "Create a step-by-step execution plan", harnessKind: .codex),
                AgentSlashCommand(name: "/review", description: "Review local changes and diffs", harnessKind: .codex),
                AgentSlashCommand(name: "/diff", description: "Inspect current Git diff", harnessKind: .codex),
                AgentSlashCommand(name: "/compact", description: "Summarize history to free context", harnessKind: .codex),
                AgentSlashCommand(name: "/status", description: "Show session status, model, and usage", harnessKind: .codex),
                AgentSlashCommand(name: "/new", description: "Start a fresh thread", harnessKind: .codex),
            ]
        case .claude:
            [
                AgentSlashCommand(name: "/model", description: "Switch Claude model", harnessKind: .claude),
                AgentSlashCommand(name: "/plan", description: "Enter planning mode before edits", harnessKind: .claude),
                AgentSlashCommand(name: "/compact", description: "Compact conversation context", harnessKind: .claude),
                AgentSlashCommand(name: "/clear", description: "Clear current conversation", harnessKind: .claude),
                AgentSlashCommand(name: "/cost", description: "Show token and cost summary", harnessKind: .claude),
                AgentSlashCommand(name: "/review", description: "Review code changes", harnessKind: .claude),
                AgentSlashCommand(name: "/agents", description: "Inspect or configure subagents", harnessKind: .claude),
                AgentSlashCommand(name: "/mcp", description: "Inspect connected MCP servers", harnessKind: .claude),
            ]
        case .antigravity:
            [
                AgentSlashCommand(name: "/plan", description: "Plan complex work step by step", harnessKind: .antigravity),
                AgentSlashCommand(name: "/swarm", description: "Launch a multi-agent swarm", harnessKind: .antigravity),
                AgentSlashCommand(name: "/grill-me", description: "Interview to resolve design decisions", harnessKind: .antigravity),
                AgentSlashCommand(name: "/goal", description: "Run an autonomous goal until completion", harnessKind: .antigravity),
                AgentSlashCommand(name: "/compact", description: "Compact conversation history", harnessKind: .antigravity),
                AgentSlashCommand(name: "/schedule", description: "Create a timer or recurring schedule", harnessKind: .antigravity),
                AgentSlashCommand(name: "/learn", description: "Persist a rule or workflow lesson", harnessKind: .antigravity),
            ]
        case .acp,
             .genericPTY:
            [
                AgentSlashCommand(name: "/plan", description: "Ask the agent to plan before editing", harnessKind: harnessKind),
                AgentSlashCommand(name: "/compact", description: "Ask the agent to summarize context", harnessKind: harnessKind),
                AgentSlashCommand(name: "/help", description: "Show available commands", harnessKind: harnessKind),
            ]
        }
    }

    /// Scans model or system text for references recommending known skills.
    /// Returns a map from skill `name` to a short reason string.
    static func matchRecommendedSkills(in text: String, knownSkills: [AgentSessionSkill]) -> [String: String] {
        guard !text.isEmpty, !knownSkills.isEmpty else { return [:] }
        let lower = text.lowercased()
        let hasRecommendationCue = [
            "skill",
            "recommend",
            "suggest",
            "use /",
            "invoke",
            "available skills",
            "you can use",
        ].contains { lower.contains($0) }
        guard hasRecommendationCue else { return [:] }

        var matches: [String: String] = [:]
        for skill in knownSkills where skill.source != .agentsGuide {
            let nameLower = skill.name.lowercased()
            guard nameLower.count >= 2 else { continue }
            let patterns = [
                "/\(nameLower)",
                "`\(nameLower)`",
                "\(nameLower) skill",
                "skill \(nameLower)",
                "skill: \(nameLower)",
            ]
            if patterns.contains(where: { lower.contains($0) }) {
                matches[skill.name] = "Referenced in active session context"
            }
        }
        return matches
    }

    /// Parses `name` and `description` from a `SKILL.md` file with YAML frontmatter.
    static func parseSkillMarkdown(_ content: String, fallbackName: String) -> (name: String, description: String) {
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var name = fallbackName
        var description = ""

        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            var index = 1
            while index < lines.count {
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == "---" {
                    break
                }
                if let colon = trimmed.firstIndex(of: ":") {
                    let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    var value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    value = trimQuotes(value)
                    if key == "name", !value.isEmpty {
                        name = value
                    } else if key == "description", !value.isEmpty, value != "|", value != ">" {
                        description = value
                    } else if key == "description", value == "|" || value == ">" {
                        var blockLines: [String] = []
                        var next = index + 1
                        while next < lines.count, lines[next].hasPrefix(" ") || lines[next].hasPrefix("\t") {
                            blockLines.append(lines[next].trimmingCharacters(in: .whitespaces))
                            next += 1
                        }
                        description = blockLines.joined(separator: " ")
                        index = next - 1
                    }
                }
                index += 1
            }
        }

        if description.isEmpty {
            description = firstBodyParagraph(lines: lines) ?? "Skill loaded from \(fallbackName)"
        }
        return (name, description)
    }

    // MARK: - Private helpers

    private static func scanSkillDirectory(
        _ directoryPath: String,
        source: AgentSkillSource,
        fileManager: FileManager
    ) -> [AgentSessionSkill] {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: directoryPath) else { return [] }
        var discovered: [AgentSessionSkill] = []
        for entry in entries where !entry.hasPrefix(".") {
            let entryPath = (directoryPath as NSString).appendingPathComponent(entry)
            let skillFile = (entryPath as NSString).appendingPathComponent("SKILL.md")
            if fileManager.fileExists(atPath: skillFile),
               let content = try? String(contentsOfFile: skillFile, encoding: .utf8)
            {
                let parsed = parseSkillMarkdown(content, fallbackName: entry)
                discovered.append(
                    AgentSessionSkill(
                        name: parsed.name,
                        description: parsed.description,
                        sourcePath: skillFile,
                        source: source
                    )
                )
            } else if entry.hasSuffix(".md"),
                      let content = try? String(contentsOfFile: entryPath, encoding: .utf8)
            {
                let fallback = (entry as NSString).deletingPathExtension
                let parsed = parseSkillMarkdown(content, fallbackName: fallback)
                discovered.append(
                    AgentSessionSkill(
                        name: parsed.name,
                        description: parsed.description,
                        sourcePath: entryPath,
                        source: source
                    )
                )
            }
        }
        return discovered
    }

    private static func extractMarkdownSummary(at path: String) -> String? {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return firstBodyParagraph(lines: lines)
    }

    private static func firstBodyParagraph(lines: [String]) -> String? {
        var index = 0
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            index = 1
            while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces) != "---" {
                index += 1
            }
            index += 1
        }
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                return String(trimmed.prefix(180))
            }
            index += 1
        }
        return nil
    }

    private static func trimQuotes(_ value: String) -> String {
        if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")),
           value.count >= 2
        {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}
