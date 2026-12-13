import Foundation
import SQLite3

/// Minimal read-only SQLite helper for querying local harness indexes
/// (`~/.codex/state_5.sqlite` and `~/.gemini/antigravity-cli/conversation_summaries.db`)
/// without acquiring write locks or altering external database files.
enum SQLiteReadOnlyStore {
    private enum QueryOutcome {
        case success([[String: String]])
        case busy
        case failed
    }

    private static let busyTimeoutMs: Int32 = 2000
    private static let maxBusyAttempts = 3
    private static let retryDelayMicroseconds: useconds_t = 75000

    /// Executes a parameterized read-only SQL query and returns rows as string maps.
    /// Uses `immutable=1` directly when no `-wal` sidecar is present (preventing SQLite
    /// from logging `ENOENT` while probing WAL-flagged databases read-only), and retries
    /// on transient WAL lock contention when an active `-wal` sidecar exists.
    static func query(
        databasePath: String,
        sql: String,
        bindings: [String] = []
    ) -> [[String: String]] {
        guard FileManager.default.fileExists(atPath: databasePath) else { return [] }

        let hasActiveWAL = FileManager.default.fileExists(atPath: databasePath + "-wal")
        if hasActiveWAL {
            let standardURI = makeReadOnlyURI(databasePath: databasePath, immutable: false)
            attemptLoop: for attempt in 0 ..< maxBusyAttempts {
                switch runQuery(uri: standardURI, sql: sql, bindings: bindings, busyTimeoutMs: busyTimeoutMs) {
                case let .success(rows):
                    return rows
                case .busy:
                    if attempt + 1 < maxBusyAttempts {
                        usleep(retryDelayMicroseconds)
                    }
                case .failed:
                    break attemptLoop
                }
            }
        }

        // Direct or fallback immutable snapshot read bypasses WAL sidecar creation and locks.
        let immutableURI = makeReadOnlyURI(databasePath: databasePath, immutable: true)
        if case let .success(rows) = runQuery(uri: immutableURI, sql: sql, bindings: bindings, busyTimeoutMs: 0) {
            return rows
        }
        return []
    }

    private static func makeReadOnlyURI(databasePath: String, immutable: Bool) -> String {
        let encoded = databasePath
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        let suffix = immutable ? "mode=ro&immutable=1" : "mode=ro"
        return "file:\(encoded)?\(suffix)"
    }

    private static func runQuery(
        uri: String,
        sql: String,
        bindings: [String],
        busyTimeoutMs: Int32
    ) -> QueryOutcome {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let openStatus = sqlite3_open_v2(uri, &db, flags, nil)
        guard openStatus == SQLITE_OK, let db else {
            if let db {
                sqlite3_close(db)
            }
            return isBusyStatus(openStatus) ? .busy : .failed
        }
        defer { sqlite3_close(db) }

        if busyTimeoutMs > 0 {
            sqlite3_busy_timeout(db, busyTimeoutMs)
        }

        var statement: OpaquePointer?
        let prepareStatus = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepareStatus == SQLITE_OK, let statement else {
            return isBusyStatus(prepareStatus) ? .busy : .failed
        }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }

        let columnCount = sqlite3_column_count(statement)
        var rows: [[String: String]] = []
        while true {
            let stepStatus = sqlite3_step(statement)
            if stepStatus == SQLITE_ROW {
                var row: [String: String] = [:]
                for col in 0 ..< columnCount {
                    guard let namePtr = sqlite3_column_name(statement, col) else { continue }
                    let name = String(cString: namePtr)
                    if let textPtr = sqlite3_column_text(statement, col) {
                        row[name] = String(cString: textPtr)
                    }
                }
                rows.append(row)
            } else if stepStatus == SQLITE_DONE {
                return .success(rows)
            } else if isBusyStatus(stepStatus) {
                return .busy
            } else {
                return .failed
            }
        }
    }

    private static func isBusyStatus(_ code: Int32) -> Bool {
        code == SQLITE_BUSY || code == SQLITE_LOCKED
    }
}
