import Foundation

/// Active inline popover trigger detected at the composer caret.
enum AgentComposerTrigger: Equatable {
    /// Leading or whitespace-prefixed `/` slash command or skill query.
    case slash(query: String, replacementRange: Range<String.Index>)
    /// `@` workspace file mention query.
    case fileMention(query: String, replacementRange: Range<String.Index>)

    var query: String {
        switch self {
        case let .slash(query, _),
             let .fileMention(query, _):
            query
        }
    }
}

/// One candidate row inside the composer's inline `/` command and skill menu.
struct AgentComposerSlashCandidate: Identifiable, Equatable {
    enum Kind: String {
        case slashCommand
        case skill
    }

    let id: String
    let insertText: String
    let title: String
    let description: String
    let badge: String?
    let isRecommended: Bool
    let kind: Kind
}

/// One candidate file row inside the composer's inline `@` mention menu.
struct AgentComposerFileCandidate: Identifiable, Equatable {
    let id: String
    let relativePath: String
    let fullPath: String
    let filename: String
}

/// Pure autocomplete logic for the Agent Composer (`/` commands/skills and `@` file mentions).
enum AgentComposerAutocomplete {
    /// Detects whether the text immediately before `cursorOffset` (UTF-16 or Character index)
    /// forms an active `/` command or `@` file mention trigger.
    static func detectTrigger(in text: String, cursorIndex: String.Index) -> AgentComposerTrigger? {
        guard cursorIndex <= text.endIndex else { return nil }
        let prefix = text[..<cursorIndex]
        guard !prefix.isEmpty else { return nil }

        // Walk back to the start of the current whitespace-delimited token.
        var tokenStart = cursorIndex
        while tokenStart > text.startIndex {
            let prev = text.index(before: tokenStart)
            if text[prev].isWhitespace || text[prev].isNewline {
                break
            }
            tokenStart = prev
        }

        let token = text[tokenStart ..< cursorIndex]
        guard let first = token.first else { return nil }

        if first == "/" {
            // Only trigger `/` at the start of the message or start of a line so URLs and paths do not trigger it.
            let atLineStart = tokenStart == text.startIndex || text[text.index(before: tokenStart)].isNewline
            guard atLineStart else { return nil }
            let query = String(token.dropFirst())
            guard !query.contains("/") else { return nil }
            return .slash(query: query, replacementRange: tokenStart ..< cursorIndex)
        }

        if first == "@" {
            let query = String(token.dropFirst())
            return .fileMention(query: query, replacementRange: tokenStart ..< cursorIndex)
        }

        return nil
    }

    /// Ranks and filters slash commands and skills against `query`.
    static func slashCandidates(
        query: String,
        commands: [AgentSlashCommand],
        skills: [AgentSessionSkill],
        limit: Int = 12
    ) -> [AgentComposerSlashCandidate] {
        var seen: Set<String> = []
        var items: [(score: Int, candidate: AgentComposerSlashCandidate)] = []
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        for command in commands {
            let cleanName = command.name.hasPrefix("/") ? String(command.name.dropFirst()) : command.name
            guard let score = fuzzyScore(query: trimmed, target: cleanName, secondary: command.description) else {
                continue
            }
            let key = cleanName.lowercased()
            guard seen.insert(key).inserted else { continue }
            items.append((
                score: score + 20,
                candidate: AgentComposerSlashCandidate(
                    id: "cmd:\(key)",
                    insertText: "/\(cleanName) ",
                    title: "/\(cleanName)",
                    description: command.description,
                    badge: command.argumentHint,
                    isRecommended: false,
                    kind: .slashCommand
                )
            ))
        }

        for skill in skills {
            guard let score = fuzzyScore(query: trimmed, target: skill.name, secondary: skill.description) else {
                continue
            }
            let key = skill.name.lowercased()
            guard seen.insert(key).inserted else { continue }
            items.append((
                score: score + (skill.isRecommended ? 150 : 0),
                candidate: AgentComposerSlashCandidate(
                    id: "skill:\(skill.id)",
                    insertText: "/\(skill.name) ",
                    title: "/\(skill.name)",
                    description: skill.description,
                    badge: skill.isRecommended ? "Recommended" : nil,
                    isRecommended: skill.isRecommended,
                    kind: .skill
                )
            ))
        }

        return items
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.candidate.title.localizedCaseInsensitiveCompare(rhs.candidate.title) == .orderedAscending
            }
            .prefix(limit)
            .map(\.candidate)
    }

    /// Ranks and filters workspace file paths against `query`.
    static func fileCandidates(
        query: String,
        relativePaths: [String],
        workingDirectory: String,
        limit: Int = 12
    ) -> [AgentComposerFileCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var scored: [(score: Int, candidate: AgentComposerFileCandidate)] = []
        scored.reserveCapacity(min(relativePaths.count, limit * 4))

        for relative in relativePaths {
            let filename = (relative as NSString).lastPathComponent
            guard let score = fuzzyScore(query: trimmed, target: filename, secondary: relative) else {
                continue
            }
            let full = (workingDirectory as NSString).appendingPathComponent(relative)
            scored.append((
                score: score - min(relative.count, 120) / 8,
                candidate: AgentComposerFileCandidate(
                    id: relative,
                    relativePath: relative,
                    fullPath: full,
                    filename: filename
                )
            ))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.candidate.relativePath.localizedCaseInsensitiveCompare(rhs.candidate.relativePath) == .orderedAscending
            }
            .prefix(limit)
            .map(\.candidate)
    }

    /// Replaces `range` in `text` with `replacement` and returns the updated string and new cursor offset.
    static func applyingReplacement(
        _ replacement: String,
        to text: String,
        range: Range<String.Index>
    ) -> (text: String, cursorIndex: String.Index) {
        var updated = text
        updated.replaceSubrange(range, with: replacement)
        let offset = text.distance(from: text.startIndex, to: range.lowerBound) + replacement.count
        let clamped = min(offset, updated.count)
        let cursor = updated.index(updated.startIndex, offsetBy: clamped)
        return (updated, cursor)
    }

    /// Collects workspace relative file paths asynchronously on a background thread,
    /// skipping heavy VCS and build output directories.
    nonisolated static func indexWorkspaceFiles(at rootPath: String, maxFiles: Int = 2000) -> [String] {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
        guard fm.fileExists(atPath: rootURL.path) else { return [] }

        let ignoredDirs: Set = [
            ".git", ".build", ".swiftpm", "node_modules", "DerivedData",
            "Pods", "target", ".next", ".venv", "__pycache__", "dist",
        ]

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        )
        else { return [] }

        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var results: [String] = []
        results.reserveCapacity(256)

        for case let fileURL as URL in enumerator {
            if results.count >= maxFiles {
                break
            }
            let name = fileURL.lastPathComponent
            if ignoredDirs.contains(name) {
                enumerator.skipDescendants()
                continue
            }
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
               values.isRegularFile == true
            {
                let path = fileURL.standardizedFileURL.path
                if path.hasPrefix(rootPrefix) {
                    results.append(String(path.dropFirst(rootPrefix.count)))
                }
            }
        }
        return results
    }

    /// Builds an `AgentAttachment` for a dropped or picked local file URL.
    static func attachment(for url: URL) -> AgentAttachment? {
        guard url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        let ext = url.pathExtension.lowercased()
        let kind: AgentAttachment.Kind = switch ext {
        case "png",
             "jpg",
             "jpeg",
             "gif",
             "webp",
             "heic",
             "tiff",
             "svg":
            .image
        case "mp4",
             "mov",
             "webm",
             "m4v",
             "mp3",
             "wav",
             "m4a",
             "aac",
             "ogg",
             "flac":
            .media
        default:
            .file
        }
        return AgentAttachment(kind: kind, path: path, displayName: url.lastPathComponent)
    }

    /// Lightweight fuzzy scorer matching prefix, word-boundary, substring, and subsequence hits.
    static func fuzzyScore(query: String, target: String, secondary: String = "") -> Int? {
        if query.isEmpty {
            return 100
        }
        let q = query.lowercased()
        let t = target.lowercased()
        let s = secondary.lowercased()

        if t == q {
            return 1000
        }
        if t.hasPrefix(q) {
            return 800 - (t.count - q.count)
        }
        if t.contains(q) {
            return 600 - (t.count - q.count)
        }
        if let subseq = subsequenceScore(query: q, candidate: t) {
            return 400 + subseq
        }
        if s.contains(q) {
            return 300
        }
        if let subseq = subsequenceScore(query: q, candidate: s) {
            return 150 + subseq
        }
        return nil
    }

    private static func subsequenceScore(query: String, candidate: String) -> Int? {
        var qIndex = query.startIndex
        var cIndex = candidate.startIndex
        var consecutive = 0
        var score = 0

        while qIndex < query.endIndex, cIndex < candidate.endIndex {
            if query[qIndex] == candidate[cIndex] {
                consecutive += 1
                score += 10 + consecutive * 4
                qIndex = query.index(after: qIndex)
            } else {
                consecutive = 0
            }
            cIndex = candidate.index(after: cIndex)
        }
        return qIndex == query.endIndex ? score : nil
    }
}
