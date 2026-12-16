import Foundation

/// Read the user settings of the local CLIs. Never promote a project tool to user scope.
/// One actor serializes reviews and writes from different windows.
actor AgentTools {
    typealias Agent = ResumableAgentKind

    static let shared = AgentTools(home: URL(fileURLWithPath: ProjectPath.currentHome))

    enum Tool: Equatable {
        case server(AgentMCP.Server)
        case skill(URL)

        var needsReview: Bool {
            if case let .server(server) = self { return server.needsReview }
            return false
        }
    }

    struct Item: Identifiable, Equatable {
        let name: String
        let isSkill: Bool
        var definitions: [Agent: Tool] = [:]
        var disabled: [Agent] = []
        var unsupported: [Agent] = []

        var id: String { (isSkill ? "skill:" : "mcp:") + name }
        var sources: [Agent] { Agent.allCases.filter { definitions[$0] != nil } }
        var targets: [Agent] { Agent.allCases.filter { lacks($0) && !disabled.contains($0) && !unsupported.contains($0) } }
        var canShare: Bool { !definitions.isEmpty && !targets.isEmpty }
        var conflict: Bool { definitions.values.contains { $0 != definitions.values.first } }
        var needsReview: Bool { definitions.values.contains(where: \.needsReview) }

        var suggestedSource: Agent? {
            guard canShare, !conflict, !needsReview, disabled.isEmpty, unsupported.isEmpty else { return nil }
            return sources.first
        }

        func lacks(_ agent: Agent) -> Bool {
            definitions[agent] == nil
        }
    }

    struct Review {
        let items: [Item]
        let unreadable: [Agent]

        var suggested: [String: Agent] {
            Dictionary(uniqueKeysWithValues: items.compactMap { item in item.suggestedSource.map { (item.id, $0) } })
        }

        func missing(from source: Agent, in target: Agent) -> [String] {
            items.filter { !$0.lacks(source) && $0.lacks(target) }.map(\.name)
        }
    }

    private enum Failure: Error { case changed, unsafePath }
    private let home: URL
    private let files = FileManager.default

    init(home: URL) {
        self.home = home.resolvingSymlinksInPath()
    }

    private func config(_ agent: Agent) -> URL {
        switch agent {
        case .antigravity: home.appendingPathComponent(".gemini/config/mcp_config.json")
        case .codex: home.appendingPathComponent(".codex/config.toml")
        case .claude: home.appendingPathComponent(".claude.json")
        }
    }

    private var skillFolders: [(String, [Agent])] {
        [
            (".claude/skills", [.claude]),
            (".gemini/config/skills", [.antigravity]),
            (".gemini/antigravity-cli/skills", [.antigravity]),
            (".gemini/skills", [.antigravity]),
            (".agents/skills", [.codex, .antigravity]),
            (".codex/skills", [.codex]),
        ]
    }

    func review() -> Review {
        var servers: [String: Item] = [:]
        var unreadable: [Agent] = []
        for agent in Agent.allCases {
            do {
                let data = try read(config(agent)) ?? Data()
                for (name, entry) in try AgentMCP.entries(in: data, for: agent) {
                    var item = servers[name] ?? Item(name: name, isSkill: false)
                    switch entry {
                    case let .portable(server): item.definitions[agent] = .server(server)
                    case .disabled: item.disabled.append(agent)
                    case .unsupported: item.unsupported.append(agent)
                    }
                    servers[name] = item
                }
            } catch {
                unreadable.append(agent)
            }
        }
        for name in servers.keys {
            servers[name]?.unsupported += unreadable
        }

        var skills: [String: Item] = [:]
        for (folder, agents) in skillFolders {
            let directory = home.appendingPathComponent(folder)
            guard let entries = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            else { continue }
            for url in entries {
                let source = url.resolvingSymlinksInPath()
                let manifest = source.appendingPathComponent("SKILL.md")
                guard (try? manifest.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let name = url.lastPathComponent
                var item = skills[name] ?? Item(name: name, isSkill: true)
                for agent in agents where item.lacks(agent) {
                    item.definitions[agent] = .skill(source)
                }
                skills[name] = item
            }
        }
        let items = [servers, skills].flatMap { $0.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        return Review(items: items, unreadable: unreadable)
    }

    /// Refresh the selected names before a write. Claude Code frequently changes unrelated keys.
    func share(_ selected: [String: Agent], from reviewed: Review) throws {
        guard !selected.isEmpty else { return }
        let current = Dictionary(uniqueKeysWithValues: review().items.map { ($0.id, $0) })
        var additions: [Agent: [String: AgentMCP.Server]] = [:]
        var links: [URL: URL] = [:]
        for (id, agent) in selected {
            guard let item = current[id], item.canShare, reviewed.items.contains(item), let tool = item.definitions[agent]
            else { throw Failure.changed }
            switch tool {
            case let .server(server):
                for target in item.targets {
                    additions[target, default: [:]][item.name] = server
                }
            case let .skill(source):
                for target in item.targets {
                    let folder = switch target {
                    case .claude: ".claude/skills"
                    case .antigravity: ".gemini/config/skills"
                    case .codex: ".codex/skills"
                    }
                    let common = target != .claude && item.lacks(.antigravity) && item.lacks(.codex)
                    let url = home.appendingPathComponent(common ? ".agents/skills" : folder).appendingPathComponent(item.name)
                    guard try fileType(url) == nil else { throw Failure.changed }
                    links[url] = source
                }
            }
        }

        struct Change {
            let url: URL
            let original: Data?
            let updated: Data
        }
        var changes: [Change] = []
        for (target, servers) in additions {
            let url = config(target)
            let old = try read(url)
            let data = old ?? Data()
            let entries = try AgentMCP.entries(in: data, for: target)
            guard servers.keys.allSatisfy({ entries[$0] == nil }) else { throw Failure.changed }
            let new = try AgentMCP.adding(servers, to: data, for: target)
            changes.append(Change(url: url, original: old, updated: new))
        }
        for change in changes {
            try write(change.updated, to: change.url, replacing: change.original)
        }
        for (url, source) in links {
            try prepareParent(of: url)
            try files.createSymbolicLink(at: url, withDestinationURL: source)
        }
    }

    /// Keep a record of names only. A deliberate removal or a skipped item must not appear again.
    func shareNew(since known: Set<String>) throws -> Set<String> {
        let current = review()
        guard current.unreadable.isEmpty else { throw Failure.unsafePath }
        let selected = current.suggested.filter { !known.contains($0.key) }
        try share(selected, from: current)
        return known.union(current.items.map(\.id))
    }

    private func fileType(_ url: URL) throws -> FileAttributeType? {
        do {
            return try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func read(_ url: URL) throws -> Data? {
        guard let type = try fileType(url) else { return nil }
        guard type == .typeRegular, url.resolvingSymlinksInPath().path == url.path else { throw Failure.unsafePath }
        return try Data(contentsOf: url)
    }

    private func prepareParent(of url: URL) throws {
        let parent = url.deletingLastPathComponent()
        guard parent.path.hasPrefix(home.path + "/") || parent.path == home.path else { throw Failure.unsafePath }
        var directory = home
        for component in parent.pathComponents.dropFirst(home.pathComponents.count) {
            directory.appendPathComponent(component)
            if let type = try fileType(directory) {
                guard type == .typeDirectory else { throw Failure.unsafePath }
            } else {
                try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
    }

    /// A new config can contain private headers. Set its permissions before the first byte.
    private func write(_ data: Data, to url: URL, replacing original: Data?) throws {
        try prepareParent(of: url)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".hermit-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Failure.unsafePath }
        defer { _ = unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard try read(url) == original else { throw Failure.changed }
        let flags = original == nil ? UInt32(RENAME_EXCL) : 0
        guard renamex_np(temporary.path, url.path, flags) == 0 else { throw Failure.changed }
    }
}
