import Foundation

/// Zero-config discovery of local coding-agent conversation IDs for Claude Code,
/// Codex and Antigravity (`agy`).
///
/// Discovery always prefers exact per-process signals before falling back to
/// workspace-scoped heuristics:
/// - **Claude Code**: `~/.claude/sessions/<pid>.json`, open project JSONL file
///   descriptors, explicit `--resume`/`--session-id` in `argv`, then project
///   JSONL discovery under `~/.claude/projects/`.
/// - **Codex**: open `rollout-*.jsonl` file descriptors, explicit `codex resume
///   <id>` in `argv`, then `~/.codex/state_5.sqlite` and `~/.codex/sessions/`.
/// - **Antigravity**: open files under `~/.gemini/antigravity-cli/brain/<id>/`,
///   explicit `--resume`/`--conversation`/`-r` in `argv`, then
///   `conversation_summaries.db` and `brain/` transcript discovery.
enum AgentSessionDiscovery {
    /// Local storage roots for the supported coding agents. Injectable for tests.
    struct Homes {
        var claude: String
        var codex: String
        var antigravity: String

        static var live: Homes {
            let home = ProjectPath.currentHome
            return Homes(
                claude: "\(home)/.claude",
                codex: "\(home)/.codex",
                antigravity: "\(home)/.gemini/antigravity-cli"
            )
        }
    }

    /// Snapshot of one live agent process tree inspected off the main thread.
    struct ProcessContext {
        var kind: ResumableAgentKind
        var pids: [pid_t]
        var argvByPID: [pid_t: [String]]
        var openFilePaths: [String]
        var workingDirectory: String?
        var processStartDate: Date?
        /// Session IDs already bound to sibling panes of the same kind, so a
        /// heuristic fallback never steals another tab's session.
        var claimedSessionIDs: Set<String>
        /// When true, check only deterministic per-process signals (PID files,
        /// open file descriptors and `argv`) and skip workspace heuristics.
        var exactOnly: Bool

        init(
            kind: ResumableAgentKind,
            pids: [pid_t],
            argvByPID: [pid_t: [String]] = [:],
            openFilePaths: [String] = [],
            workingDirectory: String? = nil,
            processStartDate: Date? = nil,
            claimedSessionIDs: Set<String> = [],
            exactOnly: Bool = false
        ) {
            self.kind = kind
            self.pids = pids
            self.argvByPID = argvByPID
            self.openFilePaths = openFilePaths
            self.workingDirectory = workingDirectory
            self.processStartDate = processStartDate
            self.claimedSessionIDs = claimedSessionIDs
            self.exactOnly = exactOnly
        }
    }

    /// Result of one discovery probe, distinguishing deterministic per-process
    /// matches from workspace-level heuristic matches.
    struct Match: Equatable {
        var session: ResumableAgentSession
        var isExact: Bool
    }

    /// Window before a process's launch timestamp allowed when matching newly
    /// created session files (accounts for filesystem timestamp granularity).
    private static let creationSkewAllowance: TimeInterval = 15

    /// Inspect a live foreground PID off the main thread and resolve its
    /// resumable agent session.
    nonisolated static func discoverLive(
        kind: ResumableAgentKind,
        foregroundPID: pid_t,
        workingDirectory: String?,
        claimedSessionIDs: Set<String>,
        exactOnly: Bool = false,
        homes: Homes = .live
    ) -> Match? {
        let pids = ProcessInspector.relatedPIDs(forForegroundPID: foregroundPID)
        guard !pids.isEmpty else { return nil }

        var argvByPID: [pid_t: [String]] = [:]
        var openFiles: [String] = []
        var seenFiles: Set<String> = []
        for pid in pids {
            if let args = ProcessInspector.argv(pid: pid), !args.isEmpty {
                argvByPID[pid] = args
            }
            for path in ProcessInspector.openFilePaths(pid: pid) where seenFiles.insert(path).inserted {
                openFiles.append(path)
            }
        }

        let resolvedCWD = workingDirectory ?? ProcessInspector.workingDirectory(pid: foregroundPID)
        let startDate = ProcessInspector.processStartDate(pid: foregroundPID)
        let context = ProcessContext(
            kind: kind,
            pids: pids,
            argvByPID: argvByPID,
            openFilePaths: openFiles,
            workingDirectory: resolvedCWD,
            processStartDate: startDate,
            claimedSessionIDs: claimedSessionIDs,
            exactOnly: exactOnly
        )
        return discover(context: context, homes: homes)
    }

    /// Pure discovery entry point over an already-collected `ProcessContext`.
    nonisolated static func discover(
        context: ProcessContext,
        homes: Homes = .live,
        fileManager: FileManager = .default
    ) -> Match? {
        let extraFlags = extractFlags(for: context)
        let match: Match? = switch context.kind {
        case .claude:
            discoverClaude(context: context, claudeHome: homes.claude, fileManager: fileManager)
        case .codex:
            discoverCodex(context: context, codexHome: homes.codex, fileManager: fileManager)
        case .antigravity:
            discoverAntigravity(context: context, antigravityHome: homes.antigravity, fileManager: fileManager)
        }
        guard var match else { return nil }
        if !extraFlags.isEmpty {
            match.session = ResumableAgentSession(
                kind: match.session.kind,
                sessionID: match.session.sessionID,
                title: match.session.title,
                extraArguments: extraFlags
            )
        }
        return match
    }

    // MARK: - Claude Code

    nonisolated private static func discoverClaude(
        context: ProcessContext,
        claudeHome: String,
        fileManager: FileManager
    ) -> Match? {
        // Tier 1: Exact PID-to-session file (`~/.claude/sessions/<pid>.json`).
        let sessionsDir = (claudeHome as NSString).appendingPathComponent("sessions")
        for pid in context.pids {
            let pidFile = (sessionsDir as NSString).appendingPathComponent("\(pid).json")
            if let data = try? Data(contentsOf: URL(fileURLWithPath: pidFile)),
               let obj = parseJSONObject(data),
               let sessionID = (obj["sessionId"] as? String) ?? (obj["session_id"] as? String),
               ResumableAgentSession.isValidSessionID(sessionID)
            {
                let title = ResumableAgentSession.normalizedTitle(obj["name"] as? String ?? obj["title"] as? String)
                return Match(
                    session: ResumableAgentSession(kind: .claude, sessionID: sessionID, title: title),
                    isExact: true
                )
            }
        }

        // Tier 2: Exact open transcript file under `~/.claude/projects/`.
        let projectsPrefixes = uniqueNormalizedPaths(
            (claudeHome as NSString).appendingPathComponent("projects")
        ).map { $0 + "/" }
        for rawPath in context.openFilePaths {
            let path = normalizePath(rawPath)
            guard projectsPrefixes.contains(where: { path.hasPrefix($0) }),
                  path.hasSuffix(".jsonl"),
                  !path.contains("/subagents/")
            else { continue }
            let fileName = (path as NSString).lastPathComponent
            guard !fileName.hasPrefix("agent-") else { continue }
            let stem = (fileName as NSString).deletingPathExtension
            if ResumableAgentSession.isValidSessionID(stem) {
                return Match(
                    session: ResumableAgentSession(kind: .claude, sessionID: stem),
                    isExact: true
                )
            }
        }

        // Tier 3: Explicit `--resume <id>`, `-r <id>` or `--session-id <id>` in argv.
        for pid in context.pids {
            if let args = context.argvByPID[pid], let sessionID = parseClaudeArgvSessionID(args) {
                return Match(
                    session: ResumableAgentSession(kind: .claude, sessionID: sessionID),
                    isExact: true
                )
            }
        }

        guard !context.exactOnly, let workingDirectory = context.workingDirectory, !workingDirectory.isEmpty else {
            return nil
        }

        // Tier 4: Workspace-scoped JSONL discovery under `~/.claude/projects/`.
        guard let found = findClaudeProjectJSONL(
            workingDirectory: workingDirectory,
            claudeHome: claudeHome,
            processStartDate: context.processStartDate,
            claimedSessionIDs: context.claimedSessionIDs,
            fileManager: fileManager
        )
        else {
            return nil
        }
        return Match(
            session: ResumableAgentSession(kind: .claude, sessionID: found.sessionID),
            isExact: false
        )
    }

    nonisolated static func parseClaudeArgvSessionID(_ argv: [String]) -> String? {
        guard argv.count > 1 else { return nil }
        var index = 1
        while index < argv.count {
            let arg = argv[index]
            if arg == "--" {
                break
            }
            if arg == "--resume" || arg == "-r" || arg == "--session-id" {
                if index + 1 < argv.count {
                    let candidate = argv[index + 1]
                    if !candidate.hasPrefix("-"), ResumableAgentSession.isValidSessionID(candidate) {
                        return candidate
                    }
                }
            } else if arg.hasPrefix("--resume=") {
                let candidate = String(arg.dropFirst("--resume=".count))
                if ResumableAgentSession.isValidSessionID(candidate) {
                    return candidate
                }
            } else if arg.hasPrefix("--session-id=") {
                let candidate = String(arg.dropFirst("--session-id=".count))
                if ResumableAgentSession.isValidSessionID(candidate) {
                    return candidate
                }
            }
            index += 1
        }
        return nil
    }

    /// Encode a folder path into Claude Code's project folder name.
    nonisolated static func encodeClaudeProjectPath(_ workingDirectory: String) -> String {
        let normalized = normalizePath(workingDirectory)
        return String(normalized.map { char in
            (char == "/" || char == "_" || char == "." || char == " ") ? "-" : char
        })
    }

    private struct FileCandidate {
        let sessionID: String
        let path: String
        let createdAt: Date
        let modifiedAt: Date
        let title: String?
    }

    nonisolated private static func findClaudeProjectJSONL(
        workingDirectory: String,
        claudeHome: String,
        processStartDate: Date?,
        claimedSessionIDs: Set<String>,
        fileManager: FileManager
    ) -> FileCandidate? {
        let projectsRoot = (claudeHome as NSString).appendingPathComponent("projects")
        let normalizedCWD = normalizePath(workingDirectory)
        let resolvedCWD = resolvePath(workingDirectory)
        var candidateDirs: [String] = []

        for path in [normalizedCWD, resolvedCWD] {
            let encoded = encodeClaudeProjectPath(path)
            let exactDir = (projectsRoot as NSString).appendingPathComponent(encoded)
            if !candidateDirs.contains(exactDir) {
                candidateDirs.append(exactDir)
            }

            let slashOnly = path.replacingOccurrences(of: "/", with: "-")
            let slashDir = (projectsRoot as NSString).appendingPathComponent(slashOnly)
            if !candidateDirs.contains(slashDir) {
                candidateDirs.append(slashDir)
            }
        }

        var directCandidates: [FileCandidate] = []
        for dir in candidateDirs {
            directCandidates.append(contentsOf: claudeJSONLCandidates(
                in: dir,
                claimedSessionIDs: claimedSessionIDs,
                fileManager: fileManager
            ))
        }
        if let picked = selectBestCandidate(directCandidates, processStartDate: processStartDate) {
            return picked
        }

        // Last resort: scan other project folders whose recent JSONLs carry a matching `cwd`.
        guard let projectDirs = try? fileManager.contentsOfDirectory(atPath: projectsRoot) else { return nil }
        let expectedCWDs = Set([normalizedCWD, resolvedCWD])
        var fallbackCandidates: [FileCandidate] = []
        for dirName in projectDirs where !dirName.hasPrefix(".") {
            let fullDir = (projectsRoot as NSString).appendingPathComponent(dirName)
            if candidateDirs.contains(fullDir) {
                continue
            }
            let entries = claudeJSONLCandidates(
                in: fullDir,
                claimedSessionIDs: claimedSessionIDs,
                fileManager: fileManager
            )
            for candidate in entries where claudeJSONLMatchesCWD(candidate.path, expectedCWDs: expectedCWDs) {
                fallbackCandidates.append(candidate)
            }
        }
        return selectBestCandidate(fallbackCandidates, processStartDate: processStartDate)
    }

    nonisolated private static func claudeJSONLCandidates(
        in directory: String,
        claimedSessionIDs: Set<String>,
        fileManager: FileManager
    ) -> [FileCandidate] {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: directory) else { return [] }
        var results: [FileCandidate] = []
        for entry in entries where entry.hasSuffix(".jsonl") && !entry.hasPrefix("agent-") {
            let stem = (entry as NSString).deletingPathExtension
            guard ResumableAgentSession.isValidSessionID(stem), !claimedSessionIDs.contains(stem) else { continue }
            let fullPath = (directory as NSString).appendingPathComponent(entry)
            guard let attrs = try? fileManager.attributesOfItem(atPath: fullPath),
                  let mtime = attrs[.modificationDate] as? Date
            else { continue }
            let created = (attrs[.creationDate] as? Date) ?? mtime
            results.append(FileCandidate(
                sessionID: stem,
                path: fullPath,
                createdAt: created,
                modifiedAt: mtime,
                title: nil
            ))
        }
        return results
    }

    nonisolated private static func claudeJSONLMatchesCWD(_ path: String, expectedCWDs: Set<String>) -> Bool {
        guard let head = readHeadString(atPath: path, maxBytes: 16384) else { return false }
        for line in head.split(separator: "\n").prefix(12) {
            guard let data = line.data(using: .utf8),
                  let obj = parseJSONObject(data),
                  let cwd = obj["cwd"] as? String
            else { continue }
            let norm = normalizePath(cwd)
            if expectedCWDs.contains(norm) || expectedCWDs.contains(resolvePath(cwd)) {
                return true
            }
        }
        return false
    }

    // MARK: - Codex

    nonisolated private static func discoverCodex(
        context: ProcessContext,
        codexHome: String,
        fileManager: FileManager
    ) -> Match? {
        // Tier 1: Exact open rollout JSONL file descriptor. When more than one
        // rollout is open in the process tree, prefer one matching `cwd`, then
        // unclaimed, then most recently modified.
        let sessionsPrefixes = uniqueNormalizedPaths(
            (codexHome as NSString).appendingPathComponent("sessions")
        ).map { $0 + "/" }
        let expectedCWDs = context.workingDirectory.map { Set(uniqueNormalizedPaths($0)) } ?? []
        struct OpenRollout {
            let threadID: String
            let matchesCWD: Bool
            let isUnclaimed: Bool
            let mtime: Date
        }
        var openRollouts: [OpenRollout] = []
        var seenOpenIDs: Set<String> = []
        for rawPath in context.openFilePaths {
            let path = normalizePath(rawPath)
            let fileName = (path as NSString).lastPathComponent
            guard sessionsPrefixes.contains(where: { path.hasPrefix($0) }),
                  fileName.hasPrefix("rollout-"),
                  fileName.hasSuffix(".jsonl")
            else { continue }
            let threadID: String
            let matchesCWD: Bool
            if let meta = parseCodexRolloutMeta(atPath: path) {
                if meta.isSubagent { continue }
                guard ResumableAgentSession.isValidSessionID(meta.threadID) else { continue }
                threadID = meta.threadID
                if let cwd = meta.cwd, !expectedCWDs.isEmpty {
                    matchesCWD = expectedCWDs.contains(normalizePath(cwd))
                        || expectedCWDs.contains(resolvePath(cwd))
                } else {
                    matchesCWD = false
                }
            } else if let fallbackID = parseCodexRolloutFilenameID(fileName),
                      ResumableAgentSession.isValidSessionID(fallbackID)
            {
                threadID = fallbackID
                matchesCWD = false
            } else {
                continue
            }
            guard seenOpenIDs.insert(threadID).inserted else { continue }
            let attrs = try? fileManager.attributesOfItem(atPath: path)
            let mtime = (attrs?[.modificationDate] as? Date) ?? .distantPast
            openRollouts.append(OpenRollout(
                threadID: threadID,
                matchesCWD: matchesCWD,
                isUnclaimed: !context.claimedSessionIDs.contains(threadID),
                mtime: mtime
            ))
        }
        if let best = openRollouts.max(by: { lhs, rhs in
            if lhs.matchesCWD != rhs.matchesCWD { return !lhs.matchesCWD && rhs.matchesCWD }
            if openRollouts.count > 1, lhs.isUnclaimed != rhs.isUnclaimed {
                return !lhs.isUnclaimed && rhs.isUnclaimed
            }
            return lhs.mtime < rhs.mtime
        }) {
            let title = lookupCodexThreadTitle(threadID: best.threadID, codexHome: codexHome)
            return Match(
                session: ResumableAgentSession(kind: .codex, sessionID: best.threadID, title: title),
                isExact: true
            )
        }

        // Tier 2: Explicit `codex resume <id>` in argv.
        for pid in context.pids {
            if let args = context.argvByPID[pid], let threadID = parseCodexArgvSessionID(args) {
                let title = lookupCodexThreadTitle(threadID: threadID, codexHome: codexHome)
                return Match(
                    session: ResumableAgentSession(kind: .codex, sessionID: threadID, title: title),
                    isExact: true
                )
            }
        }

        guard !context.exactOnly, let workingDirectory = context.workingDirectory, !workingDirectory.isEmpty else {
            return nil
        }

        // Tier 3: SQLite index (`state_5.sqlite`) with rollout JSONL fallback.
        if let found = findCodexThreadInSQLite(
            workingDirectory: workingDirectory,
            codexHome: codexHome,
            processStartDate: context.processStartDate,
            claimedSessionIDs: context.claimedSessionIDs
        ) {
            return Match(session: found, isExact: false)
        }

        if let found = scanCodexRolloutDirectory(
            workingDirectory: workingDirectory,
            codexHome: codexHome,
            processStartDate: context.processStartDate,
            claimedSessionIDs: context.claimedSessionIDs,
            fileManager: fileManager
        ) {
            return Match(
                session: ResumableAgentSession(kind: .codex, sessionID: found.sessionID, title: found.title),
                isExact: false
            )
        }
        return nil
    }

    nonisolated static func parseCodexArgvSessionID(_ argv: [String]) -> String? {
        guard argv.count > 1 else { return nil }
        // Locate the `resume` subcommand (handling `node .../codex.js ... resume <id>`
        // as well as direct `codex ... resume <id>`).
        var resumeIndex: Int?
        for idx in 1 ..< argv.count where argv[idx] == "resume" {
            resumeIndex = idx
            break
        }
        guard let resumeIndex else { return nil }

        let optionsTakingValue: Set = [
            "-m", "--model", "-c", "--config", "-p", "--profile",
            "-s", "--sandbox", "-a", "--ask-for-approval", "-C", "--cd",
            "--add-dir", "--color",
        ]
        var index = resumeIndex + 1
        while index < argv.count {
            let arg = argv[index]
            if arg == "--" {
                index += 1
                break
            }
            if optionsTakingValue.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            return ResumableAgentSession.isValidSessionID(arg) ? arg : nil
        }
        if index < argv.count, ResumableAgentSession.isValidSessionID(argv[index]) {
            return argv[index]
        }
        return nil
    }

    private struct CodexRolloutMeta {
        let threadID: String
        let cwd: String?
        let isSubagent: Bool
    }

    nonisolated private static func parseCodexRolloutMeta(atPath path: String) -> CodexRolloutMeta? {
        guard let head = readHeadString(atPath: path, maxBytes: 8192),
              let firstLine = head.split(separator: "\n", maxSplits: 1).first,
              let data = String(firstLine).data(using: .utf8),
              let obj = parseJSONObject(data),
              (obj["type"] as? String) == "session_meta",
              let payload = obj["payload"] as? [String: Any],
              let id = (payload["id"] as? String) ?? (payload["session_id"] as? String),
              !id.isEmpty
        else { return nil }

        let cwd = payload["cwd"] as? String
        let isSubagent: Bool = if let sourceDict = payload["source"] as? [String: Any] {
            sourceDict["subagent"] != nil
        } else if let sourceStr = payload["source"] as? String {
            sourceStr.lowercased().contains("subagent")
        } else {
            false
        }
        return CodexRolloutMeta(threadID: id, cwd: cwd, isSubagent: isSubagent)
    }

    /// Extract the trailing UUID from `rollout-2026-12-14T20-00-00-<uuid>.jsonl`.
    nonisolated static func parseCodexRolloutFilenameID(_ fileName: String) -> String? {
        guard fileName.hasPrefix("rollout-"), fileName.hasSuffix(".jsonl") else { return nil }
        let stem = String(fileName.dropFirst("rollout-".count).dropLast(".jsonl".count))
        // Timestamp prefix is `YYYY-MM-DDTHH-MM-SS-` (20 chars); everything after is the thread ID.
        guard stem.count > 20 else { return nil }
        let idx = stem.index(stem.startIndex, offsetBy: 20)
        let candidate = String(stem[idx...])
        return ResumableAgentSession.isValidSessionID(candidate) ? candidate : nil
    }

    nonisolated private static func lookupCodexThreadTitle(threadID: String, codexHome: String) -> String? {
        let dbPath = (codexHome as NSString).appendingPathComponent("state_5.sqlite")
        let queries = [
            "SELECT name, title, preview FROM threads WHERE id = ? LIMIT 1",
            "SELECT title, preview FROM threads WHERE id = ? LIMIT 1",
        ]
        for sql in queries {
            if let row = SQLiteReadOnlyStore.query(databasePath: dbPath, sql: sql, bindings: [threadID]).first {
                return codexRowTitle(row)
            }
        }
        return nil
    }

    nonisolated private static func codexRowTitle(_ row: [String: String]) -> String? {
        for key in ["name", "title", "preview"] {
            if let value = row[key], let cleaned = ResumableAgentSession.normalizedTitle(value) {
                return cleaned
            }
        }
        return nil
    }

    nonisolated private static func findCodexThreadInSQLite(
        workingDirectory: String,
        codexHome: String,
        processStartDate: Date?,
        claimedSessionIDs: Set<String>
    ) -> ResumableAgentSession? {
        let dbPath = (codexHome as NSString).appendingPathComponent("state_5.sqlite")
        let cwds = uniqueNormalizedPaths(workingDirectory)

        let queries = [
            """
            SELECT id, rollout_path, name, title, preview, created_at, updated_at, recency_at_ms
            FROM threads
            WHERE cwd = ? AND archived = 0
              AND (attached_thread_parent_id IS NULL OR attached_thread_parent_id = '')
            ORDER BY recency_at_ms DESC
            LIMIT 25
            """,
            """
            SELECT id, rollout_path, title, preview, created_at, updated_at, recency_at_ms
            FROM threads
            WHERE cwd = ? AND archived = 0
              AND (attached_thread_parent_id IS NULL OR attached_thread_parent_id = '')
            ORDER BY recency_at_ms DESC
            LIMIT 25
            """,
            """
            SELECT id, rollout_path, title, preview, created_at, updated_at
            FROM threads
            WHERE cwd = ? AND archived = 0
            ORDER BY updated_at DESC
            LIMIT 25
            """,
        ]

        var rows: [[String: String]] = []
        for cwd in cwds {
            for sql in queries {
                let found = SQLiteReadOnlyStore.query(databasePath: dbPath, sql: sql, bindings: [cwd])
                if !found.isEmpty {
                    rows.append(contentsOf: found)
                    break
                }
            }
        }
        guard !rows.isEmpty else { return nil }

        var candidates: [FileCandidate] = []
        var seenIDs: Set<String> = []
        for row in rows {
            guard let id = row["id"],
                  ResumableAgentSession.isValidSessionID(id),
                  !claimedSessionIDs.contains(id),
                  seenIDs.insert(id).inserted
            else { continue }

            let created = parseEpochDate(row["created_at"]) ?? .distantPast
            let updated = parseEpochDate(row["recency_at_ms"])
                ?? parseEpochDate(row["updated_at"])
                ?? created
            candidates.append(FileCandidate(
                sessionID: id,
                path: row["rollout_path"] ?? "",
                createdAt: created,
                modifiedAt: updated,
                title: codexRowTitle(row)
            ))
        }

        guard let best = selectBestCandidate(candidates, processStartDate: processStartDate) else {
            return nil
        }
        return ResumableAgentSession(kind: .codex, sessionID: best.sessionID, title: best.title)
    }

    nonisolated private static func scanCodexRolloutDirectory(
        workingDirectory: String,
        codexHome: String,
        processStartDate: Date?,
        claimedSessionIDs: Set<String>,
        fileManager: FileManager
    ) -> FileCandidate? {
        let sessionsRoot = (codexHome as NSString).appendingPathComponent("sessions")
        guard fileManager.fileExists(atPath: sessionsRoot) else { return nil }

        let expectedCWDs = Set(uniqueNormalizedPaths(workingDirectory))
        var rolloutPaths: [String] = []

        // Search YYYY/MM/DD buckets around the process start date and today.
        let anchorDates = processStartDate.map { [$0, Date()] } ?? [Date()]
        let calendar = Calendar(identifier: .gregorian)
        var searchDirs: [String] = []
        for anchor in anchorDates {
            for offsetDays in -1 ... 1 {
                guard let day = calendar.date(byAdding: .day, value: offsetDays, to: anchor) else { continue }
                let comps = calendar.dateComponents([.year, .month, .day], from: day)
                guard let year = comps.year, let month = comps.month, let dayNum = comps.day else { continue }
                let bucket = String(format: "%@/%04d/%02d/%02d", sessionsRoot, year, month, dayNum)
                if fileManager.fileExists(atPath: bucket), !searchDirs.contains(bucket) {
                    searchDirs.append(bucket)
                }
            }
        }

        for dir in searchDirs {
            guard let names = try? fileManager.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                rolloutPaths.append((dir as NSString).appendingPathComponent(name))
            }
        }

        var candidates: [FileCandidate] = []
        for path in rolloutPaths {
            guard let attrs = try? fileManager.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let meta = parseCodexRolloutMeta(atPath: path),
                  !meta.isSubagent,
                  ResumableAgentSession.isValidSessionID(meta.threadID),
                  !claimedSessionIDs.contains(meta.threadID),
                  let cwd = meta.cwd
            else { continue }

            let norm = normalizePath(cwd)
            guard expectedCWDs.contains(norm) || expectedCWDs.contains(resolvePath(cwd)) else { continue }
            let created = (attrs[.creationDate] as? Date) ?? mtime
            candidates.append(FileCandidate(
                sessionID: meta.threadID,
                path: path,
                createdAt: created,
                modifiedAt: mtime,
                title: nil
            ))
        }
        return selectBestCandidate(candidates, processStartDate: processStartDate)
    }

    // MARK: - Antigravity (`agy`)

    nonisolated private static func discoverAntigravity(
        context: ProcessContext,
        antigravityHome: String,
        fileManager: FileManager
    ) -> Match? {
        let brainRoot = normalizePath((antigravityHome as NSString).appendingPathComponent("brain"))
        let brainPrefixes = uniqueNormalizedPaths(brainRoot).map { $0 + "/" }

        // Tier 1: Exact open file descriptor inside `brain/<conversation-id>/`.
        var openConvIDs: [String] = []
        for rawPath in context.openFilePaths {
            let path = normalizePath(rawPath)
            guard let matchedPrefix = brainPrefixes.first(where: { path.hasPrefix($0) }) else { continue }
            let remainder = String(path.dropFirst(matchedPrefix.count))
            guard let convID = remainder.split(separator: "/", maxSplits: 1).first.map(String.init),
                  !convID.hasPrefix("."),
                  ResumableAgentSession.isValidSessionID(convID),
                  !openConvIDs.contains(convID)
            else { continue }
            openConvIDs.append(convID)
        }
        if !openConvIDs.isEmpty {
            let childIDs = collectAntigravityChildIDs(
                brainRoot: brainRoot,
                candidateIDs: openConvIDs,
                fileManager: fileManager
            )
            let dbPath = (antigravityHome as NSString).appendingPathComponent("conversation_summaries.db")
            let expectedCWDs = context.workingDirectory.map { Set(uniqueNormalizedPaths($0)) } ?? []
            struct OpenConv {
                let id: String
                let matchesCWD: Bool
                let mtime: Date
                let title: String?
            }
            var rootCandidates: [OpenConv] = []
            for convID in openConvIDs where !childIDs.contains(convID) {
                let row = SQLiteReadOnlyStore.query(
                    databasePath: dbPath,
                    sql: """
                    SELECT title, preview, workspace_uris, parent_conversation_id, last_modified_time
                    FROM conversation_summaries
                    WHERE conversation_id = ?
                    LIMIT 1
                    """,
                    bindings: [convID]
                ).first
                if let parent = row?["parent_conversation_id"], !parent.isEmpty {
                    continue
                }
                let matchesCWD: Bool = if let uris = row?["workspace_uris"], !expectedCWDs.isEmpty {
                    workspaceURIsMatch(uris, expectedCWDs: expectedCWDs)
                } else {
                    false
                }
                let brainDir = (brainRoot as NSString).appendingPathComponent(convID)
                let transcript = (brainDir as NSString).appendingPathComponent(".system_generated/logs/transcript.jsonl")
                let statPath = fileManager.fileExists(atPath: transcript) ? transcript : brainDir
                let attrs = try? fileManager.attributesOfItem(atPath: statPath)
                let mtime = (attrs?[.modificationDate] as? Date)
                    ?? parseEpochDate(row?["last_modified_time"])
                    ?? .distantPast
                let rawTitle = (row?["title"]?.isEmpty == false) ? row?["title"] : row?["preview"]
                rootCandidates.append(OpenConv(
                    id: convID,
                    matchesCWD: matchesCWD,
                    mtime: mtime,
                    title: ResumableAgentSession.normalizedTitle(rawTitle)
                ))
            }
            if let best = rootCandidates.max(by: { lhs, rhs in
                if lhs.matchesCWD != rhs.matchesCWD { return !lhs.matchesCWD && rhs.matchesCWD }
                return lhs.mtime < rhs.mtime
            }) {
                return Match(
                    session: ResumableAgentSession(kind: .antigravity, sessionID: best.id, title: best.title),
                    isExact: true
                )
            }
        }

        // Tier 2: Explicit `--resume <id>`, `--conversation <id>` or `-r <id>` in argv.
        for pid in context.pids {
            if let args = context.argvByPID[pid], let convID = parseAntigravityArgvSessionID(args) {
                let title = lookupAntigravityTitle(conversationID: convID, antigravityHome: antigravityHome)
                return Match(
                    session: ResumableAgentSession(kind: .antigravity, sessionID: convID, title: title),
                    isExact: true
                )
            }
        }

        guard !context.exactOnly, let workingDirectory = context.workingDirectory, !workingDirectory.isEmpty else {
            return nil
        }

        // Tier 3: `conversation_summaries.db` with `brain/` transcript fallback.
        if let found = findAntigravityInSQLite(
            workingDirectory: workingDirectory,
            antigravityHome: antigravityHome,
            processStartDate: context.processStartDate,
            claimedSessionIDs: context.claimedSessionIDs,
            fileManager: fileManager
        ) {
            return Match(session: found, isExact: false)
        }

        if let found = scanAntigravityBrainDirectory(
            workingDirectory: workingDirectory,
            antigravityHome: antigravityHome,
            processStartDate: context.processStartDate,
            claimedSessionIDs: context.claimedSessionIDs,
            fileManager: fileManager
        ) {
            return Match(
                session: ResumableAgentSession(kind: .antigravity, sessionID: found.sessionID, title: found.title),
                isExact: false
            )
        }
        return nil
    }

    nonisolated static func parseAntigravityArgvSessionID(_ argv: [String]) -> String? {
        guard argv.count > 1 else { return nil }
        var index = 1
        while index < argv.count {
            let arg = argv[index]
            if arg == "--" {
                break
            }
            if arg == "--resume" || arg == "--conversation" || arg == "-r" {
                if index + 1 < argv.count {
                    let candidate = argv[index + 1]
                    if !candidate.hasPrefix("-"), ResumableAgentSession.isValidSessionID(candidate) {
                        return candidate
                    }
                }
            } else if arg.hasPrefix("--resume=") {
                let candidate = String(arg.dropFirst("--resume=".count))
                if ResumableAgentSession.isValidSessionID(candidate) {
                    return candidate
                }
            } else if arg.hasPrefix("--conversation=") {
                let candidate = String(arg.dropFirst("--conversation=".count))
                if ResumableAgentSession.isValidSessionID(candidate) {
                    return candidate
                }
            }
            index += 1
        }
        return nil
    }

    nonisolated private static func lookupAntigravityTitle(
        conversationID: String,
        antigravityHome: String
    ) -> String? {
        let dbPath = (antigravityHome as NSString).appendingPathComponent("conversation_summaries.db")
        let sql = "SELECT title, preview FROM conversation_summaries WHERE conversation_id = ? LIMIT 1"
        guard let row = SQLiteReadOnlyStore.query(databasePath: dbPath, sql: sql, bindings: [conversationID]).first else {
            return nil
        }
        let raw = (row["title"]?.isEmpty == false) ? row["title"] : row["preview"]
        return ResumableAgentSession.normalizedTitle(raw)
    }

    nonisolated private static func findAntigravityInSQLite(
        workingDirectory: String,
        antigravityHome: String,
        processStartDate: Date?,
        claimedSessionIDs: Set<String>,
        fileManager: FileManager
    ) -> ResumableAgentSession? {
        let dbPath = (antigravityHome as NSString).appendingPathComponent("conversation_summaries.db")
        let brainRoot = (antigravityHome as NSString).appendingPathComponent("brain")
        let expectedCWDs = uniqueNormalizedPaths(workingDirectory)

        let sql = """
        SELECT conversation_id, title, preview, workspace_uris, last_modified_time
        FROM conversation_summaries
        WHERE workspace_uris LIKE ?
          AND (parent_conversation_id IS NULL OR parent_conversation_id = '')
          AND (killed IS NULL OR killed = 0)
        ORDER BY last_modified_time DESC
        LIMIT 25
        """

        var rows: [[String: String]] = []
        for cwd in expectedCWDs {
            rows.append(contentsOf: SQLiteReadOnlyStore.query(
                databasePath: dbPath,
                sql: sql,
                bindings: ["%\(cwd)%"]
            ))
        }
        guard !rows.isEmpty else { return nil }

        let expectedSet = Set(expectedCWDs)
        var candidates: [FileCandidate] = []
        var seenIDs: Set<String> = []
        for row in rows {
            guard let convID = row["conversation_id"],
                  ResumableAgentSession.isValidSessionID(convID),
                  !claimedSessionIDs.contains(convID),
                  seenIDs.insert(convID).inserted
            else { continue }

            // Guard against substring collisions (for example `/dev/app` vs `/dev/app-v2`).
            if let uris = row["workspace_uris"], !workspaceURIsMatch(uris, expectedCWDs: expectedSet) {
                continue
            }

            let brainDir = (brainRoot as NSString).appendingPathComponent(convID)
            let transcript = (brainDir as NSString).appendingPathComponent(".system_generated/logs/transcript.jsonl")
            let statPath = fileManager.fileExists(atPath: transcript) ? transcript : brainDir
            let attrs = try? fileManager.attributesOfItem(atPath: statPath)
            let mtime = (attrs?[.modificationDate] as? Date)
                ?? parseEpochDate(row["last_modified_time"])
                ?? .distantPast
            let created = (attrs?[.creationDate] as? Date) ?? mtime
            let rawTitle = (row["title"]?.isEmpty == false) ? row["title"] : row["preview"]
            candidates.append(FileCandidate(
                sessionID: convID,
                path: statPath,
                createdAt: created,
                modifiedAt: mtime,
                title: ResumableAgentSession.normalizedTitle(rawTitle)
            ))
        }

        guard let best = selectBestCandidate(candidates, processStartDate: processStartDate) else {
            return nil
        }
        return ResumableAgentSession(kind: .antigravity, sessionID: best.sessionID, title: best.title)
    }

    nonisolated private static func scanAntigravityBrainDirectory(
        workingDirectory: String,
        antigravityHome: String,
        processStartDate: Date?,
        claimedSessionIDs: Set<String>,
        fileManager: FileManager
    ) -> FileCandidate? {
        let brainRoot = (antigravityHome as NSString).appendingPathComponent("brain")
        guard let entries = try? fileManager.contentsOfDirectory(atPath: brainRoot) else { return nil }
        let expectedCWDs = uniqueNormalizedPaths(workingDirectory)
        let cutoff = processStartDate?.addingTimeInterval(-creationSkewAllowance)

        var rawCandidates: [FileCandidate] = []
        for entry in entries where !entry.hasPrefix(".") {
            guard ResumableAgentSession.isValidSessionID(entry), !claimedSessionIDs.contains(entry) else { continue }
            let brainDir = (brainRoot as NSString).appendingPathComponent(entry)
            let transcript = (brainDir as NSString).appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let attrs = try? fileManager.attributesOfItem(atPath: transcript),
                  let mtime = attrs[.modificationDate] as? Date
            else { continue }
            let created = (attrs[.creationDate] as? Date) ?? mtime
            if let cutoff, mtime < cutoff {
                continue
            }
            rawCandidates.append(FileCandidate(
                sessionID: entry,
                path: transcript,
                createdAt: created,
                modifiedAt: mtime,
                title: nil
            ))
        }
        guard !rawCandidates.isEmpty else { return nil }

        let childIDs = collectAntigravityChildIDs(
            brainRoot: brainRoot,
            candidateIDs: rawCandidates.map(\.sessionID),
            fileManager: fileManager
        )
        let matching = rawCandidates.filter { candidate in
            guard !childIDs.contains(candidate.sessionID) else { return false }
            guard let head = readHeadString(atPath: candidate.path, maxBytes: 32768) else { return false }
            return expectedCWDs.contains { head.contains($0) }
        }
        return selectBestCandidate(matching, processStartDate: processStartDate)
    }

    /// Check whether `workspace_uris` (JSON array, comma-separated list, or bare
    /// URI/path) contains an exact match for any path in `expectedCWDs`.
    nonisolated static func workspaceURIsMatch(_ raw: String, expectedCWDs: Set<String>) -> Bool {
        let entries: [String] = if let data = raw.data(using: .utf8),
                                   let decoded = (try? JSONSerialization.jsonObject(with: data)) as? [String]
        {
            decoded
        } else {
            raw
                .replacingOccurrences(of: "[", with: "")
                .replacingOccurrences(of: "]", with: "")
                .split(whereSeparator: { $0 == "," || $0.isNewline })
                .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))) }
                .filter { !$0.isEmpty }
        }

        for token in entries {
            let path: String
            if token.hasPrefix("file://"), let url = URL(string: token) {
                path = url.path
            } else if token.hasPrefix("file://") {
                let rawPath = String(token.dropFirst("file://".count))
                path = rawPath.removingPercentEncoding ?? rawPath
            } else {
                path = token
            }
            let normalized = normalizePath(path)
            if expectedCWDs.contains(normalized) || expectedCWDs.contains(resolvePath(path)) {
                return true
            }
        }
        return false
    }

    nonisolated static func collectAntigravityChildIDs(
        brainRoot: String,
        candidateIDs: [String],
        fileManager: FileManager
    ) -> Set<String> {
        func metadata(at path: String) -> [String: Any]? {
            guard let file = AgentConversation.openHistoryFile(path) else { return nil }
            defer { try? file.close() }
            guard let bytes = try? file.read(upToCount: 1_048_576) else { return nil }
            return parseJSONObject(bytes)
        }

        let root = URL(fileURLWithPath: brainRoot).resolvingSymlinksInPath().path
        var childIDs: Set<String> = []
        for entry in candidateIDs {
            if Task.isCancelled { break }
            let brainDir = (root as NSString).appendingPathComponent(entry)
            let subDir = (brainDir as NSString).appendingPathComponent(".system_generated/subagents")
            if URL(fileURLWithPath: subDir).resolvingSymlinksInPath().path == subDir,
               let subFiles = try? fileManager.contentsOfDirectory(atPath: subDir)
            {
                for file in subFiles where file.hasSuffix(".json") {
                    if Task.isCancelled { break }
                    let path = (subDir as NSString).appendingPathComponent(file)
                    if let obj = metadata(at: path),
                       let convID = obj["conversationId"] as? String,
                       convID != entry
                    {
                        childIDs.insert(convID)
                    }
                }
            }
            let membersPath = (brainDir as NSString).appendingPathComponent(".system_generated/swarm/members.json")
            if let obj = metadata(at: membersPath),
               let members = obj["members"] as? [String: Any]
            {
                for (_, value) in members {
                    guard let info = value as? [String: Any],
                          let convID = info["conversation_id"] as? String,
                          convID != entry
                    else { continue }
                    let role = (info["role"] as? String)?.lowercased()
                    if role != "coordinator" {
                        childIDs.insert(convID)
                    }
                }
            }
        }
        return childIDs
    }

    // MARK: - Shared helpers

    /// Pick the best heuristic candidate for a process started at
    /// `processStartDate`:
    /// 1. Prefer files created at or after `processStartDate - 15s`, picking
    ///    the one created closest to `processStartDate` (with newer `mtime` as
    ///    a tie-breaker) so two tabs started sequentially keep their own files.
    /// 2. Otherwise prefer files modified at or after `processStartDate`, which
    ///    covers sessions resumed interactively (`claude -c`, `codex resume`,
    ///    `agy -c`).
    /// 3. Without a start timestamp, pick the most recently modified candidate.
    nonisolated private static func selectBestCandidate(
        _ candidates: [FileCandidate],
        processStartDate: Date?
    ) -> FileCandidate? {
        guard !candidates.isEmpty else { return nil }
        guard let start = processStartDate else {
            return candidates.max { $0.modifiedAt < $1.modifiedAt }
        }
        let cutoff = start.addingTimeInterval(-creationSkewAllowance)
        let newlyCreated = candidates.filter { $0.createdAt >= cutoff }
        if !newlyCreated.isEmpty {
            return newlyCreated.min { lhs, rhs in
                let lhsDelta = abs(lhs.createdAt.timeIntervalSince(start))
                let rhsDelta = abs(rhs.createdAt.timeIntervalSince(start))
                if abs(lhsDelta - rhsDelta) > 1 {
                    return lhsDelta < rhsDelta
                }
                return lhs.modifiedAt > rhs.modifiedAt
            }
        }
        let recentlyModified = candidates.filter { $0.modifiedAt >= start }
        return recentlyModified.max { $0.modifiedAt < $1.modifiedAt }
    }

    nonisolated private static func extractFlags(for context: ProcessContext) -> [String] {
        var combined: [String] = []
        var seen: Set<String> = []
        for pid in context.pids {
            guard let argv = context.argvByPID[pid] else { continue }
            let flags = ResumableAgentSession.extractSafeFlags(kind: context.kind, argv: argv)
            var index = 0
            while index < flags.count {
                let flag = flags[index]
                let takesValue = flag == "--permission-mode" || flag == "--mode"
                if takesValue, index + 1 < flags.count {
                    if seen.insert(flag).inserted {
                        combined.append(flag)
                        combined.append(flags[index + 1])
                    }
                    index += 2
                } else {
                    if seen.insert(flag).inserted {
                        combined.append(flag)
                    }
                    index += 1
                }
            }
        }
        return combined
    }

    nonisolated private static func uniqueNormalizedPaths(_ path: String) -> [String] {
        let norm = normalizePath(path)
        let resolved = resolvePath(path)
        return norm == resolved ? [norm] : [norm, resolved]
    }

    nonisolated private static func normalizePath(_ path: String) -> String {
        let expanded = expandTilde(path)
        var standardized = (expanded as NSString).standardizingPath
        while standardized.count > 1, standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    nonisolated private static func resolvePath(_ path: String) -> String {
        let expanded = expandTilde(path)
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        return normalizePath(resolved)
    }

    nonisolated private static func expandTilde(_ path: String) -> String {
        if path == "~" { return ProjectPath.currentHome }
        if path.hasPrefix("~/") { return ProjectPath.currentHome + path.dropFirst(1) }
        return (path as NSString).expandingTildeInPath
    }

    nonisolated private static func parseJSONObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    nonisolated private static func readHeadString(atPath path: String, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        guard !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    nonisolated private static func parseEpochDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let value = Double(raw), value > 0 {
            // Milliseconds vs seconds since Unix epoch.
            let seconds = value > 10_000_000_000 ? value / 1000 : value
            return Date(timeIntervalSince1970: seconds)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
