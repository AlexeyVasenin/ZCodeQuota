import Foundation
import SQLite3
import Testing
@testable import Zcode_Quota

@Suite
struct ZcodeTaskStoreTests {
    /// One fixture row; epoch values are raw integers exactly as stored.
    private struct FixtureRow {
        let id: String
        let title: String
        let status: String
        let workspace: String
        let updatedAt: Int
        var deleted: Int = 0
        var archived: Int = 0
        /// Raw epoch-milliseconds for `unread_at`; nil inserts SQL NULL
        /// (the "viewed" state) exactly like the omitted column did.
        var unreadAtMs: Int? = nil
    }

    /// Creates a fixture database with the ZCode `tasks` schema and rows.
    private func makeFixtureDatabase(_ rows: [FixtureRow]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-quota-task-tests-\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw ZcodeTaskStoreError.databaseError("fixture open failed")
        }
        defer { sqlite3_close(db) }
        try exec(db, """
        CREATE TABLE tasks (
            workspace_key TEXT, workspace_path TEXT, workspace_identity TEXT, task_id TEXT,
            title TEXT DEFAULT '', task_status TEXT, provider TEXT, mode TEXT DEFAULT 'build',
            model TEXT, created_at INTEGER, updated_at INTEGER, unread_at INTEGER,
            last_unread_at INTEGER DEFAULT 0, pinned INTEGER DEFAULT 0, archived INTEGER DEFAULT 0,
            deleted INTEGER DEFAULT 0, title_overridden INTEGER DEFAULT 0, meta_json TEXT DEFAULT '{}',
            PRIMARY KEY (workspace_key, task_id)
        );
        """)
        for row in rows {
            try exec(db, """
            INSERT INTO tasks (workspace_key, workspace_path, task_id, title, task_status, updated_at, unread_at, deleted, archived)
            VALUES (\(sqlLiteral("ws-\(row.id)")), \(sqlLiteral(row.workspace)), \(sqlLiteral(row.id)), \(sqlLiteral(row.title)), \(sqlLiteral(row.status)), \(row.updatedAt), \(row.unreadAtMs.map(String.init) ?? "NULL"), \(row.deleted), \(row.archived));
            """)
        }
        return url
    }

    /// Doubles single quotes so interpolated text values stay one literal.
    private func sqlLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw ZcodeTaskStoreError.databaseError("fixture exec failed")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw ZcodeTaskStoreError.databaseError("fixture step failed")
        }
    }

    @Test
    func loadTasksReturnsExpectedRows() throws {
        let url = try makeFixtureDatabase([
            // Apostrophe in the title pins the fixture's SQL escaping.
            FixtureRow(id: "t-quote", title: "Fix O'Brien's bug", status: "idle", workspace: "/w/quote", updatedAt: 1_795_000_009_000),
            FixtureRow(id: "t-empty", title: "Empty status", status: "", workspace: "/w/empty", updatedAt: 1_795_000_005_000),
            FixtureRow(id: "t-attn", title: "Needs attention", status: "needs_attention", workspace: "/w/attn", updatedAt: 1_795_000_002_000),
            FixtureRow(id: "t-queued", title: "Queued task", status: "queued", workspace: "/w/queued", updatedAt: 1_795_000_001_000),
            FixtureRow(id: "t-running", title: "Running task", status: "running", workspace: "/w/running", updatedAt: 1_795_000_000_500),
            FixtureRow(id: "t-weird", title: "Weird state", status: "celebrating", workspace: "/w/weird", updatedAt: 1_700_000_000),
            FixtureRow(id: "t-deleted", title: "Deleted task", status: "running", workspace: "/w/deleted", updatedAt: 1_795_000_006_000, deleted: 1),
            FixtureRow(id: "t-archived", title: "Archived task", status: "idle", workspace: "/w/archived", updatedAt: 1_795_000_007_000, archived: 1),
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        // Fixed "now": feeds only the protocol seam — loadTasks returns
        // statuses verbatim and never adjusts them.
        let tasks = try ZcodeTaskStore(databaseURL: url)
            .loadTasks(now: Date(timeIntervalSince1970: 1_795_100_000))

        // Newest first; deleted/archived excluded.
        #expect(tasks.map(\.id) == ["t-quote", "t-empty", "t-attn", "t-queued", "t-running", "t-weird"])
        #expect(tasks[0].title == "Fix O'Brien's bug") // apostrophe survived round-trip
        #expect(tasks[1].status == .unknown)           // empty status string
        #expect(tasks[2].status == .needsAttention)
        #expect(tasks[3].status == .queued)
        #expect(tasks[4].status == .running)
        #expect(tasks[5].status == .unknown)           // unrecognized status string
        #expect(tasks[4].title == "Running task")
        #expect(tasks[4].workspacePath == "/w/running")
        // Millisecond epochs divide by 1000; second epochs do not.
        #expect(tasks[4].updatedAt == Date(timeIntervalSince1970: 1_795_000_000.5))
        #expect(tasks[5].updatedAt == Date(timeIntervalSince1970: 1_700_000_000.0))
    }

    @Test
    func statusesAreMappedAsReported() throws {
        // With the log-driven rework, loadTasks returns statuses verbatim:
        // no freshness adjustment happens here anymore.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowMs = 1_800_000_000_000
        let url = try makeFixtureDatabase([
            FixtureRow(id: "fresh-empty", title: "Fresh empty", status: "", workspace: "/w/1", updatedAt: nowMs - 60_000),
            FixtureRow(id: "stale-completed", title: "Stale completed", status: "completed", workspace: "/w/2", updatedAt: nowMs - 301_000),
            FixtureRow(id: "fresh-attn", title: "Fresh attention", status: "needs_attention", workspace: "/w/3", updatedAt: nowMs - 60_000),
            FixtureRow(id: "fresh-weird", title: "Fresh weird", status: "celebrating", workspace: "/w/4", updatedAt: nowMs - 60_000),
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let byID = Dictionary(uniqueKeysWithValues:
            try ZcodeTaskStore(databaseURL: url).loadTasks(now: now).map { ($0.id, $0) })

        #expect(byID["fresh-empty"]?.status == .unknown)      // freshness no longer applied
        #expect(byID["stale-completed"]?.status == .completed)
        #expect(byID["fresh-attn"]?.status == .needsAttention)
        #expect(byID["fresh-weird"]?.status == .unknown)
    }

    @Test
    func throwsOnNonDatabaseFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-quota-task-tests-notadb-\(UUID().uuidString).sqlite")
        try Data("this is definitely not a sqlite database".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        do {
            _ = try ZcodeTaskStore(databaseURL: url).loadTasks()
            Issue.record("expected databaseError")
        } catch let error as ZcodeTaskStoreError {
            guard case .databaseError = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
    }

    @Test
    @MainActor
    func monitorMergesLogSessionsWithDatabaseRows() async throws {
        let url = try makeFixtureDatabase([
            FixtureRow(id: "sess_db_running", title: "DB says completed", status: "completed", workspace: "/w/r", updatedAt: 1_600_000_000_000),
            FixtureRow(id: "sess_db_attn", title: "DB attn", status: "needs_attention", workspace: "/w/a", updatedAt: 1_600_000_000_100),
            FixtureRow(id: "sess_db_idle", title: "DB idle", status: "idle", workspace: "/w/i", updatedAt: 1_600_000_000_200),
            FixtureRow(id: "t-deleted", title: "Deleted", status: "running", workspace: "/w/d", updatedAt: 1_600_000_000_300, deleted: 1),
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let now = Date()
        // Static, internally consistent event list: re-application each cycle
        // converges to the same states.
        let events: [CliSessionEvent] = [
            .init(sessionId: "sess_db_running", event: "turn.started", date: now),
            .init(sessionId: "sess_unknown", event: "turn.started", date: now),
            .init(sessionId: "sess_done", event: "turn.completed", date: now),
            .init(sessionId: "sess_subagent_agent_0000", event: "turn.started", date: now),
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.tasks.count == 5 && monitor.lastError == nil }

        let byID = Dictionary(uniqueKeysWithValues: monitor.tasks.map { ($0.id, $0) })
        // Log overrides DB: completed row with an active turn → running.
        #expect(byID["sess_db_running"]?.status == .running)
        // needs_attention overrides any running derivation.
        #expect(byID["sess_db_attn"]?.status == .needsAttention)
        // Row with no log session keeps its DB status.
        #expect(byID["sess_db_idle"]?.status == .idle)
        // Log session without a DB row → synthetic task.
        #expect(byID["sess_unknown"]?.title == "Session \(String("sess_unknown".suffix(8)))")
        #expect(byID["sess_unknown"]?.status == .running)
        // Completed turn → immediately idle: the synthetic row falls back
        // (no DB status → .unknown); nothing may resurrect it afterwards.
        #expect(byID["sess_done"]?.status == .unknown)
        // Subagent sessions are tracked but never listed.
        #expect(byID["sess_subagent_agent_0000"] == nil)

        let running = Set(monitor.runningTasks.map(\.id))
        #expect(running == ["sess_db_running", "sess_unknown"])
        #expect(monitor.needsAttentionTasks.map(\.id) == ["sess_db_attn"])
        #expect(monitor.needsUserAction == true)
        monitor.stop()
    }

    @Test
    @MainActor
    func stallHeuristicFlagsAndClears() async throws {
        let url = try makeFixtureDatabase([])
        defer { try? FileManager.default.removeItem(at: url) }

        var events: [CliSessionEvent] = [
            .init(sessionId: "sess_stalled", event: "turn.started", date: Date())
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) {
            monitor.tasks.map(\.id) == ["sess_stalled"] && monitor.needsUserAction == false
        }
        #expect(monitor.runningTasks.map(\.id) == ["sess_stalled"])

        // Turn active but silent past 3 minutes → likely waiting for the user.
        events = [.init(sessionId: "sess_stalled", event: "turn.started", date: Date().addingTimeInterval(-181))]
        try await waitUntil(timeout: .seconds(1)) { monitor.needsUserAction == true }
        #expect(monitor.stalledTaskIDs == ["sess_stalled"])
        #expect(monitor.needsAttentionTasks.map(\.id) == ["sess_stalled"])
        #expect(monitor.runningTasks.map(\.id) == ["sess_stalled"]) // still running-kind

        // A whitelisted heartbeat clears the stall (turn stays active).
        events = [.init(sessionId: "sess_stalled", event: "model.request.completed", date: Date())]
        try await waitUntil(timeout: .seconds(1)) { monitor.stalledTaskIDs.isEmpty && monitor.needsUserAction == false }
        #expect(monitor.runningTasks.map(\.id) == ["sess_stalled"])

        // Silent 179 s — just inside the threshold: no flag (a long silent
        // tool execution must not false-positive). The state is unchanged
        // visibly, so wait for a completed cycle (fold runs before
        // `lastUpdated` advances) before asserting.
        events = [.init(sessionId: "sess_stalled", event: "turn.started", date: Date().addingTimeInterval(-179))]
        let cycleMarker = monitor.lastUpdated
        try await waitUntil(timeout: .seconds(1)) { monitor.lastUpdated != cycleMarker }
        #expect(monitor.stalledTaskIDs.isEmpty)
        #expect(monitor.needsUserAction == false)
        #expect(monitor.runningTasks.map(\.id) == ["sess_stalled"])

        // turn.completed ends the turn; the session lingers only until the
        // pruning horizon, and the stall stays cleared.
        events = [.init(sessionId: "sess_stalled", event: "turn.completed", date: Date())]
        try await waitUntil(timeout: .seconds(1)) { monitor.stalledTaskIDs.isEmpty }
        #expect(monitor.needsUserAction == false)
        monitor.stop()
    }

    @Test
    @MainActor
    func staleStartupEventsDoNotFabricateLiveness() async throws {
        let url = try makeFixtureDatabase([
            FixtureRow(id: "sess_old", title: "Old task", status: "completed", workspace: "/w/o", updatedAt: 1_600_000_000_000)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        // The 256 KiB startup tail replays an hour-old turn.started for a
        // session with a DB row and one without: true `timestamp` dating
        // (plus decay/prune) must fabricate neither running tasks nor a
        // stall — age comes from the log, not from consumption time.
        let hourAgo = Date().addingTimeInterval(-3600)
        let events: [CliSessionEvent] = [
            .init(sessionId: "sess_old", event: "turn.started", date: hourAgo),
            .init(sessionId: "sess_ghost", event: "turn.started", date: hourAgo)
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.tasks.count == 1 }
        // The row keeps its terminal DB status; the ghost session was
        // decayed (silent > 10 min) and pruned (no activity for 120 s).
        #expect(monitor.tasks.map(\.id) == ["sess_old"])
        #expect(monitor.tasks[0].status == .completed)
        #expect(monitor.runningTasks.isEmpty)
        #expect(monitor.stalledTaskIDs.isEmpty)
        #expect(monitor.needsUserAction == false)
        monitor.stop()
    }

    @Test
    @MainActor
    func futureDatedEventsAreDroppedAsClockGarbage() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_skew_ok", event: "turn.started", date: now.addingTimeInterval(240)), // within 5-min skew
            .init(sessionId: "sess_future", event: "turn.started", date: now.addingTimeInterval(600))   // garbage
        ], into: &sessions, now: now)
        #expect(sessions["sess_skew_ok"]?.turnActive == true)
        #expect(sessions["sess_future"] == nil)
    }

    @Test
    @MainActor
    func futureDatedHeartbeatDoesNotSynthesizeAnUnknownSession() {
        // The loop-level skew guard covers every event kind structurally,
        // but only turn.started was pinned above: a whitelisted heartbeat
        // dated beyond maxClockSkew for a session with NO state must be
        // dropped before the restart-recovery path can synthesize an open
        // turn. The within-skew twin proves the event kind itself is
        // eligible for synthesis.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_skew_ok", event: "model.request.completed", date: now.addingTimeInterval(240)), // within 5-min skew: synthesizes
            .init(sessionId: "sess_future", event: "model.request.completed", date: now.addingTimeInterval(600))   // garbage: no synthesis
        ], into: &sessions, now: now)
        #expect(sessions["sess_skew_ok"]?.turnActive == true)
        #expect(sessions["sess_future"] == nil)
    }

    @Test
    @MainActor
    func decayEndsCrashedTurnsAndPrunesIdleSessions() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [
            // CLI died mid-turn > 10 min ago: decayed to inactive, then
            // pruned outright — no latched "stalled" until app restart.
            "sess_crash": .init(lastActivity: now.addingTimeInterval(-601), turnActive: true),
            // Silent 5 min with the turn still active: kept (not yet decayed).
            "sess_slow_tool": .init(lastActivity: now.addingTimeInterval(-300), turnActive: true),
            // Turn over, recent heartbeat: kept.
            "sess_recent": .init(lastActivity: now.addingTimeInterval(-60), turnActive: false),
            // Turn over, silent past 120 s: pruned — "No tasks" stays reachable.
            "sess_expired": .init(lastActivity: now.addingTimeInterval(-121), turnActive: false)
        ]
        TaskMonitor.decayAndPrune(&sessions, now: now)
        #expect(sessions["sess_crash"] == nil)
        #expect(sessions["sess_slow_tool"]?.turnActive == true)
        #expect(sessions["sess_recent"]?.turnActive == false)
        #expect(sessions["sess_expired"] == nil)
    }

    // MARK: - Work-event whitelist

    @Test
    @MainActor
    func nonWorkEventsNeverCreateSessions() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        // The CLI logs plenty of background noise per session; none of it
        // may create state (else idle sessions look active for 120 s).
        TaskMonitor.fold([
            .init(sessionId: "sess_noise", event: "session.indexed", date: t0),
            .init(sessionId: "sess_noise", event: "app.telemetry", date: t0)
        ], into: &sessions, now: t0)
        #expect(sessions["sess_noise"] == nil)
    }

    @Test
    @MainActor
    func backgroundNoiseDoesNotRescueAnOpenTurn() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_work", event: "turn.started", date: t0)
        ], into: &sessions, now: t0)
        // Indexing noise at t0+100 must NOT refresh lastActivity.
        TaskMonitor.fold([
            .init(sessionId: "sess_work", event: "session.indexed", date: t0.addingTimeInterval(100))
        ], into: &sessions, now: t0.addingTimeInterval(100))

        let state = try #require(sessions["sess_work"])
        #expect(state.turnActive == true)
        #expect(state.lastActivity == t0) // noise did not refresh
        // Observed at t0+185: 185 s of true silence > 180 s stall threshold.
        let silence = t0.addingTimeInterval(185).timeIntervalSince(state.lastActivity)
        #expect(silence > TaskMonitor.stallThreshold)
    }

    @Test
    @MainActor
    func heartbeatsRefreshOnlyInsideAnOpenTurn() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_work", event: "turn.started", date: t0)
        ], into: &sessions, now: t0)
        // A whitelisted heartbeat inside the open turn DOES refresh.
        // (Checked at t0+185 — the same instant as the noise test above:
        // 85 s since the heartbeat vs 185 s without it, so only the
        // heartbeat case stays inside the 180 s threshold.)
        TaskMonitor.fold([
            .init(sessionId: "sess_work", event: "turn.phase.started", date: t0.addingTimeInterval(100))
        ], into: &sessions, now: t0.addingTimeInterval(100))

        let state = try #require(sessions["sess_work"])
        #expect(state.lastActivity == t0.addingTimeInterval(100))
        let silence = t0.addingTimeInterval(185).timeIntervalSince(state.lastActivity)
        #expect(silence <= TaskMonitor.stallThreshold)

        // A whitelisted heartbeat for a session with NO state at all
        // synthesizes an open turn (restart recovery: the real
        // turn.started predates the startup tail)…
        var fresh: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_idle", event: "turn.phase.started", date: t0)
        ], into: &fresh, now: t0)
        #expect(fresh["sess_idle"] == TaskMonitor.SessionState(
            lastActivity: t0,
            turnActive: true,
            parentSessionId: nil
        ))
    }

    @Test
    @MainActor
    func heartbeatsNeverReopenAKnownIdleSession() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        // …but a heartbeat never refreshes a session whose turn already
        // ended: a real new turn always logs turn.started first.
        TaskMonitor.fold([
            .init(sessionId: "sess_done", event: "turn.started", date: t0),
            .init(sessionId: "sess_done", event: "turn.completed", date: t0.addingTimeInterval(10)),
            .init(sessionId: "sess_done", event: "model.request.completed", date: t0.addingTimeInterval(50))
        ], into: &sessions, now: t0.addingTimeInterval(50))
        let done = try #require(sessions["sess_done"])
        #expect(done.turnActive == false)
        #expect(done.lastActivity == t0.addingTimeInterval(10)) // post-turn heartbeat ignored
    }

    // MARK: - Fast attention lane (blocked on user)

    @Test
    @MainActor
    func modelRequestCompletedInsideAnOpenTurnAnchorsTheBlockedCandidate() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let completed = t0.addingTimeInterval(30)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_wait", event: "turn.started", date: t0),
            .init(sessionId: "sess_wait", event: "model.request.completed", date: completed)
        ], into: &sessions, now: completed)
        let state = try #require(sessions["sess_wait"])
        #expect(state.turnBlockedCandidateAt == completed) // anchored at the event's date
        #expect(state.lastActivity == completed) // it is a heartbeat: it also refreshes
        #expect(state.turnActive == true)
    }

    @Test
    @MainActor
    func clearingEventsResetTheBlockedCandidate() throws {
        // tool.call.started is not a heartbeat — it clears the anchor
        // without refreshing lastActivity and without creating state;
        // the heartbeats clear it while keeping the turn open;
        // turn.completed/turn.failed clear it and close the turn.
        let cases: [(event: String, closesTurn: Bool)] = [
            ("tool.call.started", false),
            ("model.request.started", false),
            ("tool.permission.resolved", false),
            ("turn.completed", true),
            ("turn.failed", true),
        ]
        for (index, testCase) in cases.enumerated() {
            let t0 = Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 1_000)
            let anchored = t0.addingTimeInterval(10)
            let cleared = t0.addingTimeInterval(20)
            var sessions: [String: TaskMonitor.SessionState] = [:]
            TaskMonitor.fold([
                .init(sessionId: "sess_clear", event: "turn.started", date: t0),
                .init(sessionId: "sess_clear", event: "model.request.completed", date: anchored),
                .init(sessionId: "sess_clear", event: testCase.event, date: cleared)
            ], into: &sessions, now: cleared)
            let state = try #require(sessions["sess_clear"], Comment(rawValue: testCase.event))
            #expect(state.turnBlockedCandidateAt == nil, Comment(rawValue: testCase.event))
            if testCase.closesTurn {
                #expect(state.turnActive == false, Comment(rawValue: testCase.event))
            } else {
                #expect(state.turnActive == true, Comment(rawValue: testCase.event))
                if testCase.event == "tool.call.started" {
                    #expect(state.lastActivity == anchored) // not a heartbeat: no refresh
                }
            }
        }
    }

    @Test
    func blockedCandidateAgesIntoNeedsAttentionExactlyAtTheThreshold() {
        let anchored = Date(timeIntervalSince1970: 1_800_000_000)
        let state = TaskMonitor.SessionState(
            lastActivity: anchored,
            turnActive: true,
            turnBlockedCandidateAt: anchored
        )
        // 19 s past the anchor: still a running turn.
        #expect(TaskMonitor.status(
            for: state, fallback: .unknown,
            now: anchored.addingTimeInterval(19)
        ) == .running)
        // Exactly at blockedOnUserThreshold: the wait surfaces.
        #expect(TaskMonitor.status(
            for: state, fallback: .unknown,
            now: anchored.addingTimeInterval(TaskMonitor.blockedOnUserThreshold)
        ) == .needsAttention)
    }

    @Test
    @MainActor
    func silenceAfterToolCallStartNeverFiresTheFastLaneButTheStallLaneFlagsAtThreeMinutes() async throws {
        let url = try makeFixtureDatabase([])
        defer { try? FileManager.default.removeItem(at: url) }

        // Regression-critical anti-false-positive: a tool call after model
        // completion clears the anchor, so the fast lane can never fire on
        // a long silent tool execution — the status stays .running. The
        // old multi-minute stall lane still applies to the session as a
        // whole: past 180 s of silence (this one sits at ~295 s) it flags
        // the session as needs attention via stalledTaskIDs.
        let events: [CliSessionEvent] = [
            .init(sessionId: "sess_tool", event: "turn.started", date: Date().addingTimeInterval(-300)),
            .init(sessionId: "sess_tool", event: "model.request.completed", date: Date().addingTimeInterval(-298)),
            .init(sessionId: "sess_tool", event: "tool.call.started", date: Date().addingTimeInterval(-295)),
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) {
            monitor.tasks.map(\.id) == ["sess_tool"] && monitor.stalledTaskIDs == ["sess_tool"]
        }
        // Fast lane: no anchor survived the tool call, so the derived
        // status is plain running — the blocked lane did not fire.
        #expect(monitor.tasks[0].status == .running)
        // The stall lane is what carries the attention signal at this age.
        #expect(monitor.needsAttentionTasks.map(\.id) == ["sess_tool"])
        #expect(monitor.runningTasks.map(\.id) == ["sess_tool"])
        monitor.stop()
    }

    @Test
    @MainActor
    func closedTurnNeverAnchorsTheBlockedCandidate() throws {
        // turn.started → turn.completed → model.request.completed: the
        // heartbeat is ignored for an ended turn (a real new turn logs
        // turn.started first), so no anchor exists and the derivation
        // falls through to the fallback status.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_done", event: "turn.started", date: t0),
            .init(sessionId: "sess_done", event: "turn.completed", date: t0.addingTimeInterval(10)),
            .init(sessionId: "sess_done", event: "model.request.completed", date: t0.addingTimeInterval(50))
        ], into: &sessions, now: t0.addingTimeInterval(50))
        let done = try #require(sessions["sess_done"])
        #expect(done.turnActive == false)
        #expect(done.turnBlockedCandidateAt == nil)
        #expect(TaskMonitor.status(for: done, fallback: .idle, now: t0.addingTimeInterval(60)) == .idle)
    }

    @Test
    func needsAttentionFallbackWinsOverTheBlockedLane() {
        // sqlite needs_attention overrides everything — even a blocked
        // candidate already past the threshold lands on the same status
        // via the old rule, not the fast lane.
        let anchored = Date(timeIntervalSince1970: 1_800_000_000)
        let state = TaskMonitor.SessionState(
            lastActivity: anchored,
            turnActive: true,
            turnBlockedCandidateAt: anchored
        )
        #expect(TaskMonitor.status(
            for: state, fallback: .needsAttention,
            now: anchored.addingTimeInterval(60)
        ) == .needsAttention)
    }

    @Test
    @MainActor
    func toolCallCompletedAfterSequentialPermissionDialogReanchorsSoTheSecondWaitLightsTheFastLane() throws {
        // Two permission dialogs queued in one model response: after the
        // first confirmation the model stays silent, so the second wait
        // must re-anchor on its own tool.call.completed and still light
        // the "!" exactly at the threshold.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let toolCompleted = t0.addingTimeInterval(30)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_seq", event: "turn.started", date: t0),
            .init(sessionId: "sess_seq", event: "model.request.completed", date: t0.addingTimeInterval(20)),
            .init(sessionId: "sess_seq", event: "tool.permission.resolved", date: t0.addingTimeInterval(25)),
            .init(sessionId: "sess_seq", event: "tool.call.started", date: t0.addingTimeInterval(26)),
            .init(sessionId: "sess_seq", event: "tool.call.completed", date: toolCompleted)
        ], into: &sessions, now: toolCompleted)
        let state = try #require(sessions["sess_seq"])
        #expect(state.turnBlockedCandidateAt == toolCompleted) // anchored at the tool completion's date
        #expect(state.turnActive == true)
        // 19 s past the re-anchor: still a running turn.
        #expect(TaskMonitor.status(
            for: state, fallback: .unknown,
            now: toolCompleted.addingTimeInterval(19)
        ) == .running)
        // Exactly at the threshold: the second wait surfaces.
        #expect(TaskMonitor.status(
            for: state, fallback: .unknown,
            now: toolCompleted.addingTimeInterval(TaskMonitor.blockedOnUserThreshold)
        ) == .needsAttention)
    }

    @Test
    @MainActor
    func nextHeartbeatAfterToolCallCompletionClearsTheReanchoredCandidate() throws {
        // The tool completion anchors, but the next iteration's heartbeat
        // (model.request.started, ~10 ms later) clears it — one minute
        // later the fast lane is still silent.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_next", event: "turn.started", date: t0),
            .init(sessionId: "sess_next", event: "model.request.completed", date: t0.addingTimeInterval(5)),
            .init(sessionId: "sess_next", event: "tool.call.started", date: t0.addingTimeInterval(8)),
            .init(sessionId: "sess_next", event: "tool.call.completed", date: t0.addingTimeInterval(10)),
            .init(sessionId: "sess_next", event: "model.request.started", date: t0.addingTimeInterval(10.01))
        ], into: &sessions, now: t0.addingTimeInterval(70))
        let state = try #require(sessions["sess_next"])
        #expect(state.turnBlockedCandidateAt == nil)
        #expect(TaskMonitor.status(
            for: state, fallback: .unknown,
            now: t0.addingTimeInterval(70)
        ) == .running)
    }

    @Test
    @MainActor
    func toolCallCompletionIsNotAHeartbeatSoLastActivityStaysPut() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_noop", event: "turn.started", date: t0),
            .init(sessionId: "sess_noop", event: "tool.call.completed", date: t0.addingTimeInterval(10))
        ], into: &sessions, now: t0.addingTimeInterval(10))
        let state = try #require(sessions["sess_noop"])
        #expect(state.lastActivity == t0) // not a heartbeat: no refresh
        #expect(state.turnActive == true)
        #expect(state.turnBlockedCandidateAt == t0.addingTimeInterval(10))
    }

    @Test
    @MainActor
    func toolCallCompletionOutsideAnOpenTurnOrWithoutStateIsInert() throws {
        // After turn.completed: no anchor, the fallback status stands.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_done", event: "turn.started", date: t0),
            .init(sessionId: "sess_done", event: "turn.completed", date: t0.addingTimeInterval(10)),
            .init(sessionId: "sess_done", event: "tool.call.completed", date: t0.addingTimeInterval(50))
        ], into: &sessions, now: t0.addingTimeInterval(50))
        let done = try #require(sessions["sess_done"])
        #expect(done.turnBlockedCandidateAt == nil)
        #expect(TaskMonitor.status(for: done, fallback: .idle, now: t0.addingTimeInterval(60)) == .idle)

        // No prior state: the event is ignored and no state is created.
        var empty: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_ghost", event: "tool.call.completed", date: t0.addingTimeInterval(10))
        ], into: &empty, now: t0.addingTimeInterval(10))
        #expect(empty["sess_ghost"] == nil)
    }

    // MARK: - Synthetic restart-recovery turns

    @Test
    @MainActor
    func everyHeartbeatKindSynthesizesAnOpenTurnForAnUnknownSession() {
        // Any whitelisted heartbeat variant must trigger the recovery path
        // for a session with no prior state.
        let kinds = [
            "turn.phase.started", "turn.phase.completed",
            "model.request.started", "model.request.completed",
            "model.response.delta", "tool.permission.resolved"
        ]
        for (index, kind) in kinds.enumerated() {
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            var sessions: [String: TaskMonitor.SessionState] = [:]
            let id = "sess_recover_\(index)"
            TaskMonitor.fold(
                [.init(sessionId: id, event: kind, date: t0)],
                into: &sessions,
                now: t0
            )
            #expect(sessions[id]?.turnActive == true)
            #expect(sessions[id]?.lastActivity == t0)
        }
    }

    @Test
    @MainActor
    func syntheticTurnRecordsParentSessionIdFromTheVeryFirstEvent() {
        // Restart mid-subagent-run: the first visible event is the child's
        // heartbeat itself, so the parent link must come with it —
        // attribution cannot wait for a replayed turn.started.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(
                sessionId: "sess_subagent_agent_a1",
                event: "model.request.started",
                date: t0,
                parentSessionId: "sess_main1"
            )
        ], into: &sessions, now: t0)
        #expect(sessions["sess_subagent_agent_a1"] == TaskMonitor.SessionState(
            lastActivity: t0,
            turnActive: true,
            parentSessionId: "sess_main1"
        ))
        // And the rollup attributes the synthetic turn to the parent.
        let activity = TaskMonitor.subagentActivity(sessions: sessions)
        #expect(activity["sess_main1"]?.count == 1)
        #expect(activity["sess_main1"]?.lastActivity == t0)
    }

    @Test
    @MainActor
    func syntheticTurnClosesOnTurnCompleted() {
        // turn.completed closes a synthetic turn exactly like a real one,
        // and afterwards the session cannot be revived by heartbeats.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_synth", event: "model.response.delta", date: t0),
            .init(sessionId: "sess_synth", event: "turn.completed", date: t0.addingTimeInterval(20))
        ], into: &sessions, now: t0.addingTimeInterval(20))
        #expect(sessions["sess_synth"] == TaskMonitor.SessionState(
            lastActivity: t0.addingTimeInterval(20),
            turnActive: false,
            parentSessionId: nil
        ))
        TaskMonitor.fold([
            .init(sessionId: "sess_synth", event: "model.response.delta", date: t0.addingTimeInterval(30))
        ], into: &sessions, now: t0.addingTimeInterval(30))
        #expect(sessions["sess_synth"]?.turnActive == false)
        #expect(sessions["sess_synth"]?.lastActivity == t0.addingTimeInterval(20))
    }

    @Test
    @MainActor
    func turnFailedClosesAnOpenTurn() throws {
        // A manual stop logs turn.failed (never turn.completed) — it ends
        // the turn exactly like a natural completion.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_stop", event: "turn.started", date: t0),
            .init(sessionId: "sess_stop", event: "turn.failed", date: t0.addingTimeInterval(20))
        ], into: &sessions, now: t0.addingTimeInterval(20))
        let state = try #require(sessions["sess_stop"])
        #expect(state.turnActive == false)
        #expect(state.lastActivity == t0.addingTimeInterval(20))
        // A later whitelisted heartbeat does not revive the ended turn.
        TaskMonitor.fold([
            .init(sessionId: "sess_stop", event: "model.request.completed", date: t0.addingTimeInterval(30))
        ], into: &sessions, now: t0.addingTimeInterval(30))
        #expect(sessions["sess_stop"]?.turnActive == false)
        #expect(sessions["sess_stop"]?.lastActivity == t0.addingTimeInterval(20))
        // Not stall-flagged: 165 s of silence since lastActivity stays
        // inside the 180 s threshold at the t0+185 observation instant.
        let silence = t0.addingTimeInterval(185).timeIntervalSince(state.lastActivity)
        #expect(silence <= TaskMonitor.stallThreshold)
    }

    @Test
    @MainActor
    func syntheticTurnClosesOnTurnFailed() {
        // turn.failed closes a synthetic (restart-recovery) turn exactly
        // like turn.completed, and heartbeats cannot revive it afterwards.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_synth_fail", event: "model.response.delta", date: t0),
            .init(sessionId: "sess_synth_fail", event: "turn.failed", date: t0.addingTimeInterval(20))
        ], into: &sessions, now: t0.addingTimeInterval(20))
        #expect(sessions["sess_synth_fail"] == TaskMonitor.SessionState(
            lastActivity: t0.addingTimeInterval(20),
            turnActive: false,
            parentSessionId: nil
        ))
        TaskMonitor.fold([
            .init(sessionId: "sess_synth_fail", event: "model.response.delta", date: t0.addingTimeInterval(30))
        ], into: &sessions, now: t0.addingTimeInterval(30))
        #expect(sessions["sess_synth_fail"]?.turnActive == false)
        #expect(sessions["sess_synth_fail"]?.lastActivity == t0.addingTimeInterval(20))
    }

    @Test
    @MainActor
    func turnFailedOnUnknownSessionCreatesClosedStateLikeTurnCompleted() {
        // A manual stop observed on a session with no prior state creates
        // the same closed snapshot turn.completed does — never an open turn.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var fromFailed: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_fail_new", event: "turn.failed", date: t0)
        ], into: &fromFailed, now: t0)
        #expect(fromFailed["sess_fail_new"] == TaskMonitor.SessionState(
            lastActivity: t0,
            turnActive: false,
            parentSessionId: nil
        ))
        var fromCompleted: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_done_new", event: "turn.completed", date: t0)
        ], into: &fromCompleted, now: t0)
        #expect(fromCompleted["sess_done_new"] == TaskMonitor.SessionState(
            lastActivity: t0,
            turnActive: false,
            parentSessionId: nil
        ))
    }

    @Test
    @MainActor
    func modelRequestFailedDoesNotCloseOrRefreshAnOpenTurn() throws {
        // model.request.failed is a request-level retry, not a terminal
        // event: it must neither end the turn nor refresh lastActivity.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_retry", event: "turn.started", date: t0),
            .init(sessionId: "sess_retry", event: "model.request.failed", date: t0.addingTimeInterval(10))
        ], into: &sessions, now: t0.addingTimeInterval(10))
        let state = try #require(sessions["sess_retry"])
        #expect(state.turnActive == true)
        #expect(state.lastActivity == t0)
    }

    @Test
    @MainActor
    func syntheticTurnDecaysWhenTheCliDiesSilently() {
        // A synthetic turn with no later events is dead state, not a
        // latched "running": it stays active just inside the decay
        // timeout, and past turnDecayTimeout it decays at fold time —
        // and since a decayed session's silence also exceeds the
        // liveness window, decay and prune happen in that same fold
        // (no "stalled" latch, "No tasks" stays reachable).
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_dead", event: "model.request.completed", date: t0)
        ], into: &sessions, now: t0)
        #expect(sessions["sess_dead"]?.turnActive == true)
        // One second inside the timeout: still an open turn.
        TaskMonitor.fold([], into: &sessions, now: t0.addingTimeInterval(TaskMonitor.turnDecayTimeout - 1))
        #expect(sessions["sess_dead"]?.turnActive == true)
        // Past the timeout: decayed AND pruned in the same fold.
        TaskMonitor.fold([], into: &sessions, now: t0.addingTimeInterval(TaskMonitor.turnDecayTimeout + 1))
        #expect(sessions["sess_dead"] == nil)
    }

    @Test
    @MainActor
    func replayedTrueTimestampTurnDoesNotFabricateLiveness() {
        // Startup-tail replay with TRUE timestamp dates: a turn.started
        // dated 3 h ago with no later events decays immediately at fold
        // time — the hour of logged history proves the turn is long over.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let threeHoursAgo = t0.addingTimeInterval(-3 * 3600)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_replay", event: "turn.started", date: threeHoursAgo)
        ], into: &sessions, now: t0)
        #expect(sessions["sess_replay"] == nil) // decayed AND pruned in one fold
    }

    @Test
    @MainActor
    func completedTurnIsImmediatelyIdleDespiteLaterNoise() async throws {
        let url = try makeFixtureDatabase([
            FixtureRow(id: "sess_busy", title: "Busy", status: "completed", workspace: "/w/b", updatedAt: 1_600_000_000_000)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        var events: [CliSessionEvent] = [
            .init(sessionId: "sess_busy", event: "turn.started", date: Date().addingTimeInterval(-60))
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.runningTasks.map(\.id) == ["sess_busy"] }

        // The turn ends — and the background noise that keeps arriving
        // afterwards must not make the session look active again.
        events = [
            .init(sessionId: "sess_busy", event: "turn.completed", date: Date()),
            .init(sessionId: "sess_busy", event: "session.indexed", date: Date())
        ]
        try await waitUntil(timeout: .seconds(1)) { monitor.runningTasks.isEmpty }
        #expect(monitor.tasks.map(\.id) == ["sess_busy"]) // the row itself stays
        #expect(monitor.tasks[0].status == .completed)    // fell back to the DB status
        #expect(monitor.needsUserAction == false)
        monitor.stop()
    }

    @Test
    @MainActor
    func subagentsCountAsWorkButNeverListOrStall() async throws {
        let url = try makeFixtureDatabase([
            FixtureRow(id: "sess_main", title: "Main", status: "completed", workspace: "/w/m", updatedAt: 1_600_000_000_000)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        var events: [CliSessionEvent] = [
            .init(sessionId: "sess_subagent_agent_0001", event: "turn.started", date: Date())
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.activeSubagentCount == 1 }
        // Not listed as a task…
        #expect(monitor.tasks.map(\.id) == ["sess_main"])
        #expect(monitor.runningTasks.isEmpty)
        // …but the work indication sees it.
        #expect(monitor.activeWorkCount == 1)
        #expect(monitor.needsUserAction == false)

        // turn.completed ends the subagent's work: the count drops
        // immediately — no post-completion grace.
        events = [.init(sessionId: "sess_subagent_agent_0001", event: "turn.completed", date: Date())]
        try await waitUntil(timeout: .seconds(1)) { monitor.activeSubagentCount == 0 }
        #expect(monitor.activeWorkCount == 0)

        // A subagent silent long past the stall threshold never stall-flags,
        // while an identically silent top-level session does.
        events = [
            .init(sessionId: "sess_subagent_agent_0001", event: "turn.started", date: Date().addingTimeInterval(-200)),
            .init(sessionId: "sess_main", event: "turn.started", date: Date().addingTimeInterval(-200))
        ]
        try await waitUntil(timeout: .seconds(1)) { monitor.needsUserAction == true }
        #expect(monitor.stalledTaskIDs == ["sess_main"])
        #expect(monitor.activeSubagentCount == 1)                   // still work
        #expect(monitor.runningTasks.map(\.id) == ["sess_main"])    // top-level open turn listed
        monitor.stop()
    }

    // MARK: - Subagent attribution

    @Test
    @MainActor
    func foldRecordsParentOnTurnBoundariesAndHeartbeats() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]

        // turn.started records the parent…
        TaskMonitor.fold([
            .init(sessionId: "sess_subagent_agent_a", event: "turn.started",
                  date: t0, parentSessionId: "sess_root")
        ], into: &sessions, now: t0)
        #expect(sessions["sess_subagent_agent_a"]?.parentSessionId == "sess_root")

        // …a whitelisted heartbeat inside the open turn re-records it…
        TaskMonitor.fold([
            .init(sessionId: "sess_subagent_agent_a", event: "model.request.completed",
                  date: t0.addingTimeInterval(10), parentSessionId: "sess_root")
        ], into: &sessions, now: t0.addingTimeInterval(10))
        #expect(sessions["sess_subagent_agent_a"]?.parentSessionId == "sess_root")

        // …and turn.completed records it too (chain resolution needs the
        // link even after the subagent's turn ends).
        TaskMonitor.fold([
            .init(sessionId: "sess_subagent_agent_a", event: "turn.completed",
                  date: t0.addingTimeInterval(20), parentSessionId: "sess_root")
        ], into: &sessions, now: t0.addingTimeInterval(20))
        #expect(sessions["sess_subagent_agent_a"]?.parentSessionId == "sess_root")

        // A second subagent's turn boundary records its own parent.
        TaskMonitor.fold([
            .init(sessionId: "sess_subagent_agent_b", event: "turn.started",
                  date: t0, parentSessionId: "sess_subagent_agent_a")
        ], into: &sessions, now: t0)
        #expect(sessions["sess_subagent_agent_b"]?.parentSessionId == "sess_subagent_agent_a")
    }

    @Test
    @MainActor
    func foldRecordsParentOnTurnFailedToo() throws {
        // turn.failed — the manual-stop end event — records the subagent's
        // parentSessionId exactly like turn.completed: the shared turn-end
        // branch must not lose the link when the turn ends via failure.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        TaskMonitor.fold([
            .init(sessionId: "sess_subagent_agent_c", event: "turn.started",
                  date: t0, parentSessionId: "sess_root"),
            .init(sessionId: "sess_subagent_agent_c", event: "turn.failed",
                  date: t0.addingTimeInterval(20), parentSessionId: "sess_root")
        ], into: &sessions, now: t0.addingTimeInterval(20))
        #expect(sessions["sess_subagent_agent_c"]?.parentSessionId == "sess_root")
        #expect(sessions["sess_subagent_agent_c"]?.turnActive == false)
    }

    @Test
    @MainActor
    func foldKeepsRecordedParentWhenLaterEventsOmitIt() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        // The replayed tail may begin mid-stream: a first event carries the
        // parent, later ones omit it — the earlier value must survive.
        TaskMonitor.fold([
            .init(sessionId: "sess_subagent_agent_a", event: "turn.started",
                  date: t0, parentSessionId: "sess_root"),
            .init(sessionId: "sess_subagent_agent_a", event: "model.request.started", date: t0.addingTimeInterval(5)),
            .init(sessionId: "sess_subagent_agent_a", event: "turn.phase.started", date: t0.addingTimeInterval(10))
        ], into: &sessions, now: t0.addingTimeInterval(10))
        #expect(sessions["sess_subagent_agent_a"]?.parentSessionId == "sess_root")
    }

    @Test
    @MainActor
    func foldNeverRecordsParentForMainSessions() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sessions: [String: TaskMonitor.SessionState] = [:]
        // Even a hand-crafted event with the field set must not stick:
        // attribution is defined by the session-id prefix alone.
        TaskMonitor.fold([
            .init(sessionId: "sess_main", event: "turn.started",
                  date: t0, parentSessionId: "sess_something")
        ], into: &sessions, now: t0)
        #expect(sessions["sess_main"]?.parentSessionId == nil)
    }

    @Test
    @MainActor
    func subagentActivityAttributesDirectlyAndMergesSiblings() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let newer = t0.addingTimeInterval(30)
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_a": .init(lastActivity: t0, turnActive: true, parentSessionId: "sess_root"),
            "sess_subagent_agent_b": .init(lastActivity: newer, turnActive: true, parentSessionId: "sess_root")
        ]

        let activity = TaskMonitor.subagentActivity(sessions: sessions)

        #expect(activity.count == 1)
        #expect(activity["sess_root"]?.count == 2)
        #expect(activity["sess_root"]?.lastActivity == newer) // newest wins
    }

    @Test
    @MainActor
    func subagentActivityResolvesNestedChainsToTheRoot() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_leaf": .init(lastActivity: t0, turnActive: true,
                                              parentSessionId: "sess_subagent_agent_mid"),
            "sess_subagent_agent_mid": .init(lastActivity: t0, turnActive: true,
                                             parentSessionId: "sess_root")
        ]

        let activity = TaskMonitor.subagentActivity(sessions: sessions)

        // Both chain members roll up under the top-level ancestor; no
        // entry ever keys on a subagent id.
        #expect(Array(activity.keys) == ["sess_root"])
        #expect(activity["sess_root"]?.count == 2)
    }

    @Test
    @MainActor
    func subagentActivitySkipsChainsWithStatelessAncestors() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_leaf": .init(lastActivity: t0, turnActive: true,
                                              parentSessionId: "sess_subagent_agent_lost")
            // "sess_subagent_agent_lost" has no state at all (e.g. pruned).
        ]

        #expect(TaskMonitor.subagentActivity(sessions: sessions).isEmpty)
    }

    @Test
    @MainActor
    func subagentActivitySkipsCyclesAndUnlinkedSubagents() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions: [String: TaskMonitor.SessionState] = [
            // A two-node cycle must be skipped, not hang or mis-attribute.
            "sess_subagent_agent_x": .init(lastActivity: t0, turnActive: true,
                                           parentSessionId: "sess_subagent_agent_y"),
            "sess_subagent_agent_y": .init(lastActivity: t0, turnActive: true,
                                           parentSessionId: "sess_subagent_agent_x"),
            // No recorded parent (state restart mid-stream): unresolvable.
            "sess_subagent_agent_z": .init(lastActivity: t0, turnActive: true)
        ]

        #expect(TaskMonitor.subagentActivity(sessions: sessions).isEmpty)
    }

    @Test
    @MainActor
    func subagentActivityIgnoresCompletedSubagents() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_done": .init(lastActivity: t0, turnActive: false,
                                              parentSessionId: "sess_root"),
            "sess_subagent_agent_live": .init(lastActivity: t0, turnActive: true,
                                              parentSessionId: "sess_root")
        ]

        let activity = TaskMonitor.subagentActivity(sessions: sessions)

        #expect(activity["sess_root"]?.count == 1)
    }

    @Test
    @MainActor
    func mergedBoostsStaleRowWithActiveSubagents() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let stale = t0.addingTimeInterval(-3600)
        let rows = [ZcodeTask(id: "sess_parent", title: "Fix auth bug",
                              status: .completed, workspacePath: "/w/a", updatedAt: stale)]
        let sessions: [String: TaskMonitor.SessionState] = [
            // Parent's own turn silent (the Task call is in flight)…
            "sess_parent": .init(lastActivity: stale, turnActive: false),
            // …but two subagents are working under it right now.
            "sess_subagent_agent_a": .init(lastActivity: t0, turnActive: true, parentSessionId: "sess_parent"),
            "sess_subagent_agent_b": .init(lastActivity: t0.addingTimeInterval(10), turnActive: true, parentSessionId: "sess_parent")
        ]

        let merged = TaskMonitor.merged(rows: rows, sessions: sessions, now: t0.addingTimeInterval(60))

        #expect(merged.count == 1) // subagents themselves never listed
        #expect(merged[0].id == "sess_parent")
        #expect(merged[0].status == .running)   // stale "completed" overridden
        #expect(merged[0].updatedAt == t0.addingTimeInterval(10)) // newest subagent event
    }

    @Test
    @MainActor
    func mergedKeepsNeedsAttentionDespiteActiveSubagents() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = [ZcodeTask(id: "sess_parent", title: "Review plan",
                              status: .needsAttention, workspacePath: "/w/a", updatedAt: t0.addingTimeInterval(-600))]
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_a": .init(lastActivity: t0, turnActive: true, parentSessionId: "sess_parent")
        ]

        let merged = TaskMonitor.merged(rows: rows, sessions: sessions, now: t0)

        #expect(merged[0].status == .needsAttention) // a genuine ask wins
    }

    @Test
    @MainActor
    func mergedSynthesizesAttributedParentMissingFromBothSources() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // Restart mid-run: no DB row, no parent session state — the child's
        // link alone identifies the parent.
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_a": .init(lastActivity: t0.addingTimeInterval(5), turnActive: true,
                                           parentSessionId: "sess_ghost_parent")
        ]

        let merged = TaskMonitor.merged(rows: [], sessions: sessions, now: t0)

        #expect(merged.count == 1)
        #expect(merged[0].id == "sess_ghost_parent")
        #expect(merged[0].title == "Session \(String("sess_ghost_parent".suffix(8)))")
        #expect(merged[0].status == .running)
        #expect(merged[0].updatedAt == t0.addingTimeInterval(5))
    }

    @Test
    @MainActor
    func silentParentWithActiveSubagentsIsNotStallFlagged() async throws {
        let url = try makeFixtureDatabase([
            FixtureRow(id: "sess_parent", title: "Parent", status: "completed", workspace: "/w/p", updatedAt: 1_600_000_000_000)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        // Parent silent 200 s (past the 180 s threshold) while an active
        // subagent attributes to it: delegation, not waiting for the user.
        var events: [CliSessionEvent] = [
            .init(sessionId: "sess_parent", event: "turn.started", date: Date().addingTimeInterval(-200)),
            .init(sessionId: "sess_subagent_agent_a", event: "turn.started",
                  date: Date(), parentSessionId: "sess_parent")
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.activeSubagentCount(forParent: "sess_parent") == 1 }
        #expect(monitor.stalledTaskIDs.isEmpty)
        #expect(monitor.needsUserAction == false)
        // The parent reads as running despite its stale DB row.
        #expect(monitor.runningTasks.map(\.id) == ["sess_parent"])
        #expect(monitor.tasks.first { $0.id == "sess_parent" }?.status == .running)

        // Without the attribution (a fresh subagent with no recorded
        // parent), the same silence IS flagged. (Omitting the field on the
        // SAME subagent id would not clear it — fold keeps the previously
        // recorded parent by design.)
        events = [
            .init(sessionId: "sess_parent", event: "turn.started", date: Date().addingTimeInterval(-200)),
            // Close the attributed subagent's turn: its recorded parent link
            // would otherwise persist (fold keeps the last recorded value).
            .init(sessionId: "sess_subagent_agent_a", event: "turn.completed", date: Date()),
            .init(sessionId: "sess_subagent_agent_b", event: "turn.started", date: Date())
        ]
        try await waitUntil(timeout: .seconds(1)) { monitor.needsUserAction == true }
        #expect(monitor.stalledTaskIDs == ["sess_parent"])
        monitor.stop()
    }

    @Test
    @MainActor
    func attributedParentCountsOnBothSidesOfTheWorkLabel() async throws {
        let url = try makeFixtureDatabase([])
        defer { try? FileManager.default.removeItem(at: url) }

        // Parent with an open turn plus two attributed subagents: the
        // parent's synthetic row is a listed running task AND its
        // subagents each add one — 3 total (accepted double count).
        let events: [CliSessionEvent] = [
            .init(sessionId: "sess_parent", event: "turn.started", date: Date()),
            .init(sessionId: "sess_subagent_agent_a", event: "turn.started",
                  date: Date(), parentSessionId: "sess_parent"),
            .init(sessionId: "sess_subagent_agent_b", event: "turn.started",
                  date: Date(), parentSessionId: "sess_parent")
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.activeSubagentCount(forParent: "sess_parent") == 2 }
        #expect(monitor.activeSubagentCount == 2)
        #expect(monitor.runningTasks.map(\.id) == ["sess_parent"])
        #expect(monitor.activeWorkCount == 3)
        monitor.stop()
    }

    @Test
    @MainActor
    func monitorRecordsErrorAndKeepsWorkingList() async throws {
        let goodURL = try makeFixtureDatabase([
            FixtureRow(id: "g-1", title: "Good task", status: "running", workspace: "/w/g", updatedAt: 1_795_000_000_100)
        ])
        defer { try? FileManager.default.removeItem(at: goodURL) }

        // Point at a text file: reads fail, but the last good list persists.
        let badURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-quota-task-tests-notadb2-\(UUID().uuidString).sqlite")
        try Data("not a database".utf8).write(to: badURL)
        defer { try? FileManager.default.removeItem(at: badURL) }

        let store = ZcodeTaskStore(databaseURL: goodURL)
        // Isolate from the real CLI log: without an injected (empty) source
        // the monitor tails ~/.zcode/cli/log and live sessions on this
        // machine add synthetic tasks, breaking the count assertion.
        let monitor = TaskMonitor(store: store, logSource: { [] })
        monitor.start()
        try await waitUntil(timeout: .seconds(2)) { monitor.tasks.count == 1 && monitor.lastError == nil }
        let goodTasks = monitor.tasks

        let broken = TaskMonitor(store: ZcodeTaskStore(databaseURL: badURL), logSource: { [] })
        broken.start()
        try await waitUntil(timeout: .seconds(2)) { broken.lastError != nil }
        #expect(broken.tasks.isEmpty)
        broken.stop()

        // The good monitor was unaffected.
        #expect(monitor.tasks == goodTasks)
        monitor.stop()
    }

    @Test
    @MainActor
    func settingsDriveLiveTaskPollInterval() async throws {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let settings = SettingsStore(defaults: suite)
        settings.taskPollIntervalSeconds = 1

        let store = CountingTaskStore()
        // Empty injected log source keeps the monitor hermetic (it would
        // otherwise tail the real ~/.zcode/cli/log).
        let monitor = TaskMonitor(settings: settings, store: store, logSource: { [] })
        #expect(monitor.nextPollIntervalSeconds == 1)

        monitor.start()
        // First load is immediate; the second lands after the 1 s setting.
        // (At the 3 s fallback the second load would need ~3 s and miss the
        // 1.5 s horizon, so the live setting is what's proven.)
        try await waitUntil(timeout: .seconds(1.5)) { store.loadCount >= 2 }
        #expect(store.loadCount >= 2)
        monitor.stop()
    }

    // MARK: - Subagent attention inheritance

    @Test
    @MainActor
    func blockedSubagentLightsItsParentRowNeedsAttention() async throws {
        let url = try makeFixtureDatabase([
            FixtureRow(id: "sess_parent", title: "Parent", status: "completed", workspace: "/w/p", updatedAt: 1_600_000_000_000)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        // THE regression: a blocked subagent is never rendered itself —
        // its wait-on-user must surface on the parent's row.
        let events: [CliSessionEvent] = [
            .init(sessionId: "sess_parent", event: "turn.started", date: Date().addingTimeInterval(-30)),
            .init(sessionId: "sess_subagent_agent_x", event: "turn.started",
                  date: Date().addingTimeInterval(-30), parentSessionId: "sess_parent"),
            .init(sessionId: "sess_subagent_agent_x", event: "model.request.completed",
                  date: Date().addingTimeInterval(-21)) // past the 20 s anchor threshold
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.needsAttentionTasks.map(\.id) == ["sess_parent"] }
        #expect(monitor.needsAttentionTasks.map(\.id) == ["sess_parent"])
        let parent = try #require(monitor.tasks.first { $0.id == "sess_parent" })
        #expect(parent.status == .needsAttention)
        // The wait still counts as work: the subagent stays attributed.
        #expect(monitor.activeSubagentCount(forParent: "sess_parent") == 1)
        monitor.stop()
    }

    @Test
    @MainActor
    func resolvingSubagentDialogReturnsParentToRunning() async throws {
        let url = try makeFixtureDatabase([
            FixtureRow(id: "sess_parent", title: "Parent", status: "completed", workspace: "/w/p", updatedAt: 1_600_000_000_000)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        // Block the subagent first, then the user answers: the subagent's
        // tool.call.started clears its anchor and the parent drops out of
        // attention — back to running with its +N intact.
        var events: [CliSessionEvent] = [
            .init(sessionId: "sess_parent", event: "turn.started", date: Date().addingTimeInterval(-30)),
            .init(sessionId: "sess_subagent_agent_x", event: "turn.started",
                  date: Date().addingTimeInterval(-30), parentSessionId: "sess_parent"),
            .init(sessionId: "sess_subagent_agent_x", event: "model.request.completed",
                  date: Date().addingTimeInterval(-21))
        ]
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { events }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) { monitor.needsAttentionTasks.map(\.id) == ["sess_parent"] }

        events += [
            .init(sessionId: "sess_subagent_agent_x", event: "tool.call.started", date: Date())
        ]
        try await waitUntil(timeout: .seconds(1)) {
            monitor.tasks.first { $0.id == "sess_parent" }?.status == .running
        }
        #expect(monitor.needsAttentionTasks.isEmpty)
        #expect(monitor.activeSubagentCount(forParent: "sess_parent") == 1) // +N intact
        monitor.stop()
    }

    @Test
    @MainActor
    func attentionSubagentParentsResolvesNestedChainToTheRoot() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // Sub B (blocked) points at sub A, which points at the root main
        // session: the root inherits the wait, not the intermediate sub.
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_b": .init(lastActivity: t0.addingTimeInterval(-21), turnActive: true,
                                           turnBlockedCandidateAt: t0.addingTimeInterval(-21),
                                           parentSessionId: "sess_subagent_agent_a"),
            "sess_subagent_agent_a": .init(lastActivity: t0, turnActive: true,
                                           parentSessionId: "sess_root")
        ]

        let parents = TaskMonitor.attentionSubagentParents(sessions: sessions, now: t0)

        #expect(parents == ["sess_root"])
    }

    @Test
    @MainActor
    func calmSubagentNeverLightsItsParent() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // Recent heartbeat, no blocked anchor — ordinary subagent work.
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_a": .init(lastActivity: t0, turnActive: true,
                                           turnBlockedCandidateAt: nil,
                                           parentSessionId: "sess_parent")
        ]

        #expect(TaskMonitor.attentionSubagentParents(sessions: sessions, now: t0).isEmpty)

        // The parent's row keeps reading as plain running work.
        let rows = [ZcodeTask(id: "sess_parent", title: "Parent",
                              status: .completed, workspacePath: "/w/p", updatedAt: t0)]
        let merged = TaskMonitor.merged(rows: rows, sessions: sessions, now: t0)
        #expect(merged.count == 1)
        #expect(merged[0].status == .running)
        #expect(merged[0].updatedAt == t0)
    }

    @Test
    @MainActor
    func unresolvableAttentionChainsInsertNothing() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let blocked: TaskMonitor.SessionState = .init(lastActivity: t0.addingTimeInterval(-21), turnActive: true,
                                                      turnBlockedCandidateAt: t0.addingTimeInterval(-21),
                                                      parentSessionId: nil)
        let sessions: [String: TaskMonitor.SessionState] = [
            // No parent recorded at all.
            "sess_subagent_agent_orphan": blocked,
            // Chain cycles between two subagents.
            "sess_subagent_agent_x": .init(lastActivity: t0.addingTimeInterval(-21), turnActive: true,
                                           turnBlockedCandidateAt: t0.addingTimeInterval(-21),
                                           parentSessionId: "sess_subagent_agent_y"),
            "sess_subagent_agent_y": .init(lastActivity: t0.addingTimeInterval(-21), turnActive: true,
                                           turnBlockedCandidateAt: t0.addingTimeInterval(-21),
                                           parentSessionId: "sess_subagent_agent_x"),
            // Parent link points at a pruned subagent (no state).
            "sess_subagent_agent_leaf": .init(lastActivity: t0.addingTimeInterval(-21), turnActive: true,
                                              turnBlockedCandidateAt: t0.addingTimeInterval(-21),
                                              parentSessionId: "sess_subagent_agent_lost")
        ]

        // No crash, no subagent id ever surfaced as a parent.
        #expect(TaskMonitor.attentionSubagentParents(sessions: sessions, now: t0).isEmpty)
    }

    // MARK: - Unread dot (unread_at)

    @Test
    func viewedCompletedRowLoadsUnreadAtAsNil() throws {
        // NULL in `unread_at` means "viewed": it must stay nil, never
        // degrade to epoch 0 via the int64 read.
        let url = try makeFixtureDatabase([
            FixtureRow(id: "t_viewed", title: "Viewed", status: "completed", workspace: "/w/v", updatedAt: 1_600_000_000_000)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let tasks = try ZcodeTaskStore(databaseURL: url).loadTasks()

        #expect(tasks.count == 1)
        #expect(tasks[0].status == .completed)
        #expect(tasks[0].unreadAt == nil)
    }

    @Test
    func unreadCompletedRowLoadsExactUnreadAtDate() throws {
        // A non-NULL `unread_at` is epoch-milliseconds and must surface
        // as the exact corresponding Date.
        let unreadMs = 1_795_123_456_789
        let url = try makeFixtureDatabase([
            FixtureRow(id: "t_unread", title: "Unread", status: "completed", workspace: "/w/u",
                       updatedAt: 1_600_000_000_000, unreadAtMs: unreadMs)
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let tasks = try ZcodeTaskStore(databaseURL: url).loadTasks()

        #expect(tasks[0].unreadAt == Date(timeIntervalSince1970: Double(unreadMs) / 1000))
    }

    @Test
    func mergeWithActiveSubagentsKeepsTheRowsUnreadAt() {
        // withSubagents rebuilds the parent row while its subagents work:
        // status and updatedAt change, but the unread dot must forward
        // unchanged — a finished-but-unviewed parent stays unread.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let unread = Date(timeIntervalSince1970: 1_795_000_000)
        let rows = [ZcodeTask(id: "sess_parent", title: "Unread parent",
                              status: .completed, workspacePath: "/w/p",
                              updatedAt: t0.addingTimeInterval(-3600), unreadAt: unread)]
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_subagent_agent_a": .init(lastActivity: t0, turnActive: true, parentSessionId: "sess_parent")
        ]

        let merged = TaskMonitor.merged(rows: rows, sessions: sessions, now: t0)

        #expect(merged.count == 1)
        #expect(merged[0].status == .running) // rebuilt by withSubagents
        #expect(merged[0].unreadAt == unread)
    }

    @Test
    func syntheticRowsCarryNoUnreadAt() {
        // A session with no DB row is synthesized from log activity only:
        // there is no index row behind it, so unreadAt must stay nil.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions: [String: TaskMonitor.SessionState] = [
            "sess_ghost": .init(lastActivity: t0, turnActive: true)
        ]

        let merged = TaskMonitor.merged(rows: [], sessions: sessions, now: t0)

        #expect(merged.count == 1)
        #expect(merged[0].id == "sess_ghost")
        #expect(merged[0].unreadAt == nil)
    }

    // MARK: - activeStatusGroups (pure grouping seam)

    /// Builds a minimal task for grouping tests; the helper exists so each
    /// assertion stays focused on id/status/stall membership.
    private func makeTask(_ id: String, _ status: ZcodeTask.TaskStatus) -> ZcodeTask {
        ZcodeTask(
            id: id,
            title: "Task \(id)",
            status: status,
            workspacePath: "/w/\(id)",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    @Test
    func needsAttentionStatusGroupsIntoAttention() {
        let groups = TaskMonitor.activeStatusGroups(
            [makeTask("t_attn", .needsAttention)],
            stalled: []
        )
        #expect(groups.attention.map(\.id) == ["t_attn"])
        #expect(groups.running.isEmpty)
    }

    @Test
    func stalledRunningTaskGroupsIntoAttention() {
        // THE regression case: a running-kind task whose session is
        // stall-flagged must group under ATTENTION — matching the row
        // marker ("!") and `needsAttentionTasks` — never under RUNNING.
        let groups = TaskMonitor.activeStatusGroups(
            [makeTask("sess_stalled", .running)],
            stalled: ["sess_stalled"]
        )
        #expect(groups.attention.map(\.id) == ["sess_stalled"])
        #expect(groups.running.isEmpty)
    }

    @Test
    func runningTaskWithoutStallGroupsIntoRunning() {
        let groups = TaskMonitor.activeStatusGroups(
            [makeTask("sess_live", .running)],
            stalled: ["sess_other"]
        )
        #expect(groups.running.map(\.id) == ["sess_live"])
        #expect(groups.attention.isEmpty)
    }

    @Test
    func groupsAreExhaustiveAndDisjointOverMixedActiveSet() {
        let active = [
            makeTask("t_run", .running),
            makeTask("t_attn", .needsAttention),
            makeTask("t_stalled", .running),   // running-kind but stalled
            makeTask("t_queued", .queued),
        ]
        let stalled: Set<String> = ["t_stalled"]
        let groups = TaskMonitor.activeStatusGroups(active, stalled: stalled)

        // Exhaustive: same ids, same count.
        #expect(groups.running.count + groups.attention.count == active.count)
        #expect(Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) }).keys.count == active.count)
        let groupedIDs = groups.running.map(\.id) + groups.attention.map(\.id)
        #expect(Set(groupedIDs) == Set(active.map(\.id)))
        #expect(groupedIDs.count == active.count)
        // Disjoint: no id appears in both groups.
        #expect(Set(groups.running.map(\.id)).isDisjoint(with: groups.attention.map(\.id)))
        // Correct bucket per task.
        #expect(Set(groups.attention.map(\.id)) == ["t_attn", "t_stalled"])
        #expect(Set(groups.running.map(\.id)) == ["t_run", "t_queued"])
    }

    @Test
    func orderIsPreservedWithinEachGroup() {
        let active = [
            makeTask("t_run_1", .running),
            makeTask("t_attn_1", .needsAttention),
            makeTask("t_run_2", .queued),
            makeTask("t_attn_2", .running),   // stalled below
        ]
        let groups = TaskMonitor.activeStatusGroups(active, stalled: ["t_attn_2"])
        #expect(groups.running.map(\.id) == ["t_run_1", "t_run_2"])
        #expect(groups.attention.map(\.id) == ["t_attn_1", "t_attn_2"])
    }

    @Test
    func emptyInputYieldsEmptyGroups() {
        let groups = TaskMonitor.activeStatusGroups([], stalled: ["sess_ghost"])
        #expect(groups.running.isEmpty)
        #expect(groups.attention.isEmpty)
    }

    // MARK: - completedUnreadTasks (finished-but-unviewed aggregate)

    /// Starts a monitor over a fixture DB with no log activity, so every
    /// row keeps its stored status and unread state.
    @MainActor
    private func makeQuietMonitor(_ rows: [FixtureRow]) async throws -> (TaskMonitor, URL) {
        let url = try makeFixtureDatabase(rows)
        let monitor = TaskMonitor(
            store: ZcodeTaskStore(databaseURL: url),
            pollInterval: .milliseconds(200),
            logSource: { [] as [CliSessionEvent] }
        )
        monitor.start()
        try await waitUntil(timeout: .seconds(1)) {
            monitor.tasks.count == rows.filter { $0.deleted == 0 && $0.archived == 0 }.count && monitor.lastError == nil
        }
        return (monitor, url)
    }

    @Test
    @MainActor
    func completedUnreadTasksContainsOnlyUnviewedCompletedRows() async throws {
        let (monitor, url) = try await makeQuietMonitor([
            FixtureRow(id: "t_unread", title: "Unread completed", status: "completed", workspace: "/w/1",
                       updatedAt: 1_600_000_000_000, unreadAtMs: 1_795_000_000_000),
            FixtureRow(id: "t_viewed", title: "Viewed completed", status: "completed", workspace: "/w/2",
                       updatedAt: 1_600_000_000_100),
            FixtureRow(id: "t_unread_running", title: "Unread but running", status: "running", workspace: "/w/3",
                       updatedAt: 1_600_000_000_200, unreadAtMs: 1_795_000_000_000),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        defer { monitor.stop() }

        // Only completed + unread qualifies.
        #expect(monitor.completedUnreadTasks.map(\.id) == ["t_unread"])
        // Count drives the menu bar ✓ segment gate: exactly one segment.
        #expect(monitor.completedUnreadTasks.count == 1)
    }

    @Test
    @MainActor
    func completedUnreadTasksCountsEachUnviewedCompletedRow() async throws {
        let (monitor, url) = try await makeQuietMonitor([
            FixtureRow(id: "t_unread_1", title: "Unread 1", status: "completed", workspace: "/w/1",
                       updatedAt: 1_600_000_000_000, unreadAtMs: 1_795_000_000_000),
            FixtureRow(id: "t_unread_2", title: "Unread 2", status: "completed", workspace: "/w/2",
                       updatedAt: 1_600_000_000_100, unreadAtMs: 1_795_000_100_000),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        defer { monitor.stop() }

        // Two unread completed rows → segment shows "✓ 2".
        #expect(Set(monitor.completedUnreadTasks.map(\.id)) == ["t_unread_1", "t_unread_2"])
        #expect(monitor.completedUnreadTasks.count == 2)
    }

    @Test
    @MainActor
    func runningAttentionAndCompletedUnreadPartitionAllTasks() async throws {
        let (monitor, url) = try await makeQuietMonitor([
            FixtureRow(id: "t_run", title: "Running", status: "running", workspace: "/w/1",
                       updatedAt: 1_600_000_000_000),
            FixtureRow(id: "t_attn", title: "Attention", status: "needs_attention", workspace: "/w/2",
                       updatedAt: 1_600_000_000_100),
            FixtureRow(id: "t_unread", title: "Unread completed", status: "completed", workspace: "/w/3",
                       updatedAt: 1_600_000_000_200, unreadAtMs: 1_795_000_000_000),
            FixtureRow(id: "t_viewed", title: "Viewed completed", status: "completed", workspace: "/w/4",
                       updatedAt: 1_600_000_000_300),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        defer { monitor.stop() }

        let running = Set(monitor.runningTasks.map(\.id))
        let attention = Set(monitor.needsAttentionTasks.map(\.id))
        let unread = Set(monitor.completedUnreadTasks.map(\.id))

        // Disjoint: no task lands in two aggregates.
        #expect(running.isDisjoint(with: attention))
        #expect(running.isDisjoint(with: unread))
        #expect(attention.isDisjoint(with: unread))
        // Exhaustive over the mixed fixture: running + attention +
        // finished-unread; viewed completed belongs to none of them.
        #expect(running == ["t_run"])
        #expect(attention == ["t_attn"])
        #expect(unread == ["t_unread"])
    }
}

/// A task store that counts loads and returns a fixed list.
///
/// `@unchecked Sendable` is justified: the only mutable state is the counter,
/// and every access is serialized through `lock`.
private nonisolated final class CountingTaskStore: TaskStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _loadCount = 0

    var loadCount: Int {
        lock.withLock { _loadCount }
    }

    func loadTasks(now: Date) throws -> [ZcodeTask] {
        lock.withLock { _loadCount += 1 }
        return [ZcodeTask(id: "c-1", title: "Counted", status: .running, workspacePath: "/w/counted", updatedAt: now)]
    }
}

/// Polls `condition` every `interval` until it holds or `timeout` elapses.
private func waitUntil(
    timeout: Duration = .seconds(1),
    interval: Duration = .milliseconds(10),
    _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock().now + timeout
    while !condition() {
        if ContinuousClock().now > deadline {
            Issue.record("condition not met within \(timeout.components.seconds) seconds")
            return
        }
        try await Task.sleep(for: interval)
    }
}
