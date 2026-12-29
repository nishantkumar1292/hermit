import Foundation

extension AgentHistory {
    struct Match: Hashable, Identifiable {
        let source: Source
        let turnID: Int
        let title: String
        let project: String
        var snippet: String
        let date: Date
        var id: String { "\(source.path):\(turnID)" }
    }

    static let fileLimit = 100
    static let resultLimit = 50

    /// Prepare only one excerpt at a time. Keep only the best matches in memory.
    static func search(
        query text: String,
        kinds: Set<ResumableAgentKind> = Set(ResumableAgentKind.allCases),
        home: String = ProjectPath.currentHome
    ) -> [Match] {
        guard !Task.isCancelled, text.unicodeScalars.count <= 128 else { return [] }
        let query = SearchQuery(text)
        guard !query.isEmpty else { return [] }
        let phrase = SearchText.foldedScalars(text)
        let scratch = SearchScratch()
        var results: [(score: Int32, match: Match)] = []
        var foundPhrase = false
        for (source, date) in recentFiles(kinds: kinds, home: home) {
            guard !Task.isCancelled else { return [] }
            guard let transcript = load(source) else { continue }
            for turn in transcript.turns.reversed() {
                guard !Task.isCancelled else { return [] }
                guard let best = excerpt(turn, query: query, phrase: phrase, scratch: scratch) else { continue }
                if best.exact, !foundPhrase {
                    foundPhrase = true
                    results.removeAll(keepingCapacity: true)
                }
                guard !foundPhrase || best.exact else { continue }
                let title = turn.prompt.isEmpty ? turn.answer : turn.prompt
                let match = Match(
                    source: source, turnID: turn.id, title: String(title.prefix(96)), project: transcript.project,
                    snippet: best.text, date: date
                )
                let position = results.firstIndex {
                    $0.score < best.score || ($0.score == best.score && $0.match.title.utf8.count > match.title.utf8.count)
                } ?? results.count
                if position < resultLimit {
                    results.insert((best.score, match), at: position)
                    if results.count > resultLimit { results.removeLast() }
                }
            }
        }
        guard !Task.isCancelled else { return [] }
        return results.map { result in
            var match = result.match
            let excerpt = match.snippet
            let field = SearchText(excerpt)
            let first = field.phraseOffset(phrase) ?? SearchIndex.highlights(query, in: field).first ?? 0
            let start = max(0, first - 32)
            let visible = String(excerpt.unicodeScalars.dropFirst(start))
            match.snippet = (start > 0 ? "…" : "") + visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return match
        }
    }

    private struct Excerpt {
        let score: Int32
        let text: String
        let exact: Bool
    }

    /// Overlap the windows so a phrase at the edge is still searchable.
    private static func excerpt(
        _ turn: Turn, query: SearchQuery, phrase: [UInt32], scratch: SearchScratch
    ) -> Excerpt? {
        var best: Excerpt?
        for message in [turn.prompt, turn.answer] {
            var remaining = message.unicodeScalars[...]
            while !remaining.isEmpty {
                guard !Task.isCancelled else { return nil }
                let window = remaining.prefix(256)
                let candidate = String(window)
                let field = SearchText(candidate)
                if let score = SearchIndex.score(query, fields: [field], scratch: scratch) {
                    if field.phraseOffset(phrase) != nil { return Excerpt(score: score, text: candidate, exact: true) }
                    if score > (best?.score ?? .min) { best = Excerpt(score: score, text: candidate, exact: false) }
                }
                if window.endIndex == remaining.endIndex { break }
                remaining = remaining.dropFirst(128)
            }
        }
        return best
    }

    private static func recentFiles(kinds: Set<ResumableAgentKind>, home: String) -> [(Source, Date)] {
        let root = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let files = FileManager.default
        var recent: [(Source, Date)] = []

        func entries(_ directory: String) -> [String] {
            guard !Task.isCancelled, URL(fileURLWithPath: directory).resolvingSymlinksInPath().path == directory else { return [] }
            return (try? files.contentsOfDirectory(atPath: directory)) ?? []
        }

        func include(_ kind: ResumableAgentKind, _ path: String) {
            guard !Task.isCancelled,
                  let attributes = try? files.attributesOfItem(atPath: path), attributes[.type] as? FileAttributeType == .typeRegular,
                  let date = attributes[.modificationDate] as? Date
            else { return }
            recent.append((Source(kind: kind, path: path), date))
        }

        if kinds.contains(.claude) {
            let projects = root + "/.claude/projects"
            for project in entries(projects) where !project.hasPrefix(".") {
                let directory = projects + "/" + project
                for name in entries(directory) where name.hasSuffix(".jsonl") && !name.hasPrefix("agent-") && !name.hasPrefix(".") {
                    include(.claude, directory + "/" + name)
                }
            }
        }
        if kinds.contains(.codex) {
            func scan(_ directory: String, depth: Int) {
                for name in entries(directory) {
                    if Task.isCancelled { return }
                    if depth > 0 {
                        if name.allSatisfy(\.isNumber) { scan(directory + "/" + name, depth: depth - 1) }
                    } else if name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") {
                        include(.codex, directory + "/" + name)
                    }
                }
            }
            scan(root + "/.codex/sessions", depth: 3)
        }
        if kinds.contains(.antigravity) {
            let brain = root + "/.gemini/antigravity-cli/brain"
            let ids = entries(brain).filter(ResumableAgentSession.isValidSessionID)
            let children = AgentSessionDiscovery.collectAntigravityChildIDs(brainRoot: brain, candidateIDs: ids, fileManager: files)
            for id in ids where !children.contains(id) {
                include(.antigravity, "\(brain)/\(id)/.system_generated/logs/transcript.jsonl")
            }
        }
        guard !Task.isCancelled else { return [] }
        return Array(recent.sorted { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }.prefix(fileLimit))
    }
}
