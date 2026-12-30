import Foundation
import SQLite3

/// A ZCode task as shown in the menu.
nonisolated struct ZcodeTask: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    var status: TaskStatus
    /// Workspace path from the task index row. Retained MODEL DATA, not
    /// dead code: loaded from the DB and carried through `TaskMonitor`'s
    /// constructions (synthetic rows pass ""), but not currently rendered
    /// by the UI — future presentation work has it at hand.
    let workspacePath: String
    let updatedAt: Date
    /// The client's unread dot from the index (`tasks.unread_at`):
    /// non-nil = finished but not yet viewed (the ZCode client lights the
    /// dot on completion and clears it on view); nil = viewed, or no DB
    /// backing (synthetic and activity-only rows carry no unread info by
    /// definition).
    var unreadAt: Date? = nil

    /// Display status, mapped defensively from both the task-level and
    /// session-level vocabularies; unknown strings map to `.unknown`.
    enum TaskStatus: Equatable, Sendable {
        case running
        case queued
        case accepted
        case needsAttention
        case idle
        case completed
        case failed
        case interrupted
        case unknown

        /// Active, in-flight states.
        var isRunningKind: Bool {
            switch self {
            case .running, .queued, .accepted:
                true
            case .needsAttention, .idle, .completed, .failed, .interrupted, .unknown:
                false
            }
        }

        /// States that block waiting for the user.
        var requiresAttention: Bool {
            self == .needsAttention
        }
    }
}

/// Failures while reading the ZCode task index. Messages never contain
/// credentials or task content — only SQLite status codes/errors.
nonisolated enum ZcodeTaskStoreError: Error, Equatable {
    /// The database could not be opened or queried.
    case databaseError(String)
}

/// Anything that can load the ZCode task list (seam for tests, mirroring
/// `QuotaService` for the quota view model).
nonisolated protocol TaskStoreProtocol: Sendable {
    func loadTasks(now: Date) throws -> [ZcodeTask]
}

/// Reads the ZCode client's task index. Opened read-only (WAL-safe: the
/// connection sees the live database, never `immutable=1`). The index
/// provides titles, workspace paths, unread-dot state, and terminal
/// statuses; live-session status lives only in the host's memory, so
/// liveness comes from the CLI log (see `TaskMonitor`), not from here.
nonisolated struct ZcodeTaskStore: TaskStoreProtocol {
    static let defaultDatabaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".zcode/v2/tasks-index.sqlite")

    let databaseURL: URL

    init(databaseURL: URL = ZcodeTaskStore.defaultDatabaseURL) {
        self.databaseURL = databaseURL
    }

    /// Loads non-deleted, non-archived tasks, newest first, with their
    /// statuses as reported by the CLI. Unknown status strings map to
    /// `.unknown` and never throw. (`now` is kept for API stability of the
    /// protocol seam; statuses are no longer adjusted here.)
    func loadTasks(now: Date = Date()) throws -> [ZcodeTask] {
        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil)
        guard openResult == SQLITE_OK else {
            sqlite3_close(db)
            throw ZcodeTaskStoreError.databaseError("sqlite3_open_v2 failed (code \(openResult))")
        }
        guard let db else {
            throw ZcodeTaskStoreError.databaseError("sqlite3_open_v2 produced no handle")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 0)

        let query = """
        SELECT task_id, title, task_status, workspace_path, updated_at, unread_at
        FROM tasks
        WHERE deleted = 0 AND archived = 0
        ORDER BY updated_at DESC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            throw ZcodeTaskStoreError.databaseError("query prepare failed (\(String(cString: sqlite3_errmsg(db))))")
        }
        defer { sqlite3_finalize(statement) }

        func text(at index: Int32) -> String {
            guard let cString = sqlite3_column_text(statement, index) else { return "" }
            return String(cString: cString)
        }

        // Epoch auto-detect: values above 10^12 are milliseconds, else seconds.
        // (Caveat: ms timestamps from before Sep 2001 fall below the boundary
        // and would be misread as seconds — older than any real index.)
        func epochDate(_ value: Int64) -> Date {
            if value > 1_000_000_000_000 {
                return Date(timeIntervalSince1970: Double(value) / 1000)
            }
            return Date(timeIntervalSince1970: Double(value))
        }

        // NULL-preserving twin of `epochDate` for the unread dot:
        // sqlite3_column_int64 reports 0 for NULL, so the column type is
        // checked first — NULL means "viewed" and must stay nil rather
        // than become epoch 0.
        func optionalEpochDate(at index: Int32) -> Date? {
            guard sqlite3_column_type(statement, index) != SQLITE_NULL else {
                return nil
            }
            return epochDate(sqlite3_column_int64(statement, index))
        }

        var tasks: [ZcodeTask] = []
        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            // Defensive column checks per the SELECT's fixed shape.
            guard sqlite3_column_count(statement) == 6 else {
                throw ZcodeTaskStoreError.databaseError("unexpected column count")
            }
            let id = text(at: 0)
            guard !id.isEmpty else {
                stepResult = sqlite3_step(statement)
                continue
            }
            let updatedAt = epochDate(sqlite3_column_int64(statement, 4))
            tasks.append(ZcodeTask(
                id: id,
                title: text(at: 1),
                status: Self.status(fromRaw: text(at: 2)),
                workspacePath: text(at: 3),
                updatedAt: updatedAt,
                unreadAt: optionalEpochDate(at: 5)
            ))
            stepResult = sqlite3_step(statement)
        }
        guard stepResult == SQLITE_DONE else {
            throw ZcodeTaskStoreError.databaseError("query step failed (code \(stepResult))")
        }
        return tasks
    }

    /// Maps a raw status string (task-level or session-level vocabulary,
    /// case-insensitive; empty included) to the display enum.
    static func status(fromRaw raw: String) -> ZcodeTask.TaskStatus {
        switch raw.lowercased() {
        case "running": .running
        case "queued": .queued
        case "accepted": .accepted
        case "needs_attention": .needsAttention
        case "idle": .idle
        case "completed": .completed
        case "failed": .failed
        case "interrupted": .interrupted
        default: .unknown
        }
    }
}
