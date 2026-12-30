import Foundation
import Observation

/// Monitors ZCode activity for the menu bar UI.
///
/// Two sources merge each cycle (default 3 s, settings-driven via
/// `taskPollIntervalSeconds`):
/// - the task index (titles, workspace paths, terminal statuses,
///   desktop needs_attention rows);
/// - the CLI JSONL log (authoritative liveness: the host keeps live session
///   status only in memory, and the index mirrors the CLI's last-reported
///   meta — so "is it working" comes from log events, not the DB).
///
/// Session status derivation: a session is running iff it has an OPEN turn
/// (`turn.started` without a matching turn-end event) — idle sessions drop
/// out of `runningTasks` the moment the turn ends: `turn.completed`, or
/// `turn.failed` on a manual stop (the CLI's stop sequence writes
/// `turn.failed` and never a `turn.completed` — verified against the real
/// log; decay via `turnDecayTimeout` remains the backstop for a CLI killed
/// with no events at all). A sqlite `needs_attention` row overrides any
/// running derivation (a task waiting for input is not "running"). A turn
/// silent longer than `stallThreshold` (3 minutes) is flagged as likely
/// waiting for user input (permission/question); silent tool executions
/// shorter than that do not false-positive. The flag clears on any new
/// activity or turn end.
///
/// The fast attention lane catches the real permission/question waits
/// that resolve in seconds: a `model.request.completed` or
/// `tool.call.completed` inside an open turn anchors a blocked-on-user
/// candidate, and silence past `blockedOnUserThreshold` means a human
/// is being waited on (auto-approved tools start within milliseconds
/// of model completion, and the next model iteration within
/// milliseconds of tool completion, so a gap that long is a wait, not
/// work) — the session surfaces as needs-attention. The tool-completion
/// anchor is what covers sequentially queued permission dialogs (the
/// host shows a response's multiple tool dialogs one after another,
/// with no model event between them). The next tool call, permission
/// resolution, another heartbeat, or a turn end clears the anchor; a
/// long SECOND parallel tool after a first completion can briefly
/// re-flag for one threshold window — the same accepted trade-off
/// class as the harness-lag flash. The multi-minute stall lane stays
/// for dead CLIs, and both lanes land on the same attention status.
///
/// Only WORK events are folded: turn boundaries set turn state, and
/// heartbeat events (`turn.phase.started`/`turn.phase.completed`,
/// `model.request.started`/`model.request.completed`, any
/// `model.response.*` by prefix, and `tool.permission.resolved`) refresh
/// `lastActivity` — but only inside an open turn, with one recovery
/// exception: a heartbeat for a session with NO state at all synthesizes
/// an open turn (an app relaunch mid-run — the session's `turn.started`
/// predates the 256 KiB startup tail, so the first visible heartbeat is
/// the only evidence of the turn; a later `turn.completed`/`turn.failed`
/// closes it like a real one). A session whose turn already ended
/// (`turn.completed`/`turn.failed`) is never reopened by heartbeats: a
/// real new turn always logs `turn.started` first. Everything else the
/// CLI logs (indexing, UI/telemetry, lifecycle, unknown events) is
/// ignored outright, so background noise can never make a session look
/// active or rescue a silent turn.
///
/// Subagent work is attributed to its parent session: every subagent
/// event carries the FULL `parentSessionId` (a nested subagent points at
/// its immediate subagent parent), `fold` records it, and
/// `subagentActivity(sessions:)` resolves each active subagent up to its
/// top-level ancestor. A parent with active subagents therefore still
/// appears as a running task — its DB row is stale and its own turn
/// silent while the subagents work (its Task call is in flight) — is
/// never stall-flagged meanwhile, and reports "+N subagents" in its menu
/// row. The one exception is attention: a subagent blocked on a user
/// decision (its own fast-lane anchor aging past
/// `blockedOnUserThreshold`) hands needs_attention to the attributed
/// parent — the subagent itself is never rendered, so the parent carries
/// the wait (see `attentionSubagentParents`); resolving the subagent's
/// dialog clears its anchor and the parent returns to running. A parent
/// that lost its state entirely (an app restart mid-run: its own events
/// predate the startup tail) is synthesized from the child attribution
/// alone.
///
/// Events are dated by their own `timestamp` (the verified real CLI
/// format: an ISO-8601 UTC string; the legacy `ts` ms epoch is still
/// honored as a fallback), so the 256 KiB startup tail replays hours-old
/// history without fabricating liveness, and events dated further than
/// `maxClockSkew` into the future are dropped as clock
/// garbage. State also expires: a turn silent past `turnDecayTimeout` (the
/// CLI died mid-turn — no turn-end event (`turn.completed`/`turn.failed`)
/// will ever arrive) stops counting as active instead of latching
/// "stalled" forever, and sessions with no
/// open turn and no activity for `livenessWindow` (the pruning horizon) are
/// pruned — the table stays bounded and "No tasks" remains reachable.
@MainActor @Observable
final class TaskMonitor {
    /// Liveness of one CLI session, derived from its log events.
    struct SessionState: Equatable {
        var lastActivity: Date
        var turnActive: Bool
        /// The fast attention lane's anchor: the date of the newest
        /// `model.request.completed` or `tool.call.completed` that arrived
        /// while the turn was open, cleared by the next tool call,
        /// permission resolution, any other heartbeat, or a turn end; nil
        /// when the session is not a blocked-on-user candidate. When the
        /// anchor ages past `blockedOnUserThreshold` with the turn still
        /// open, the session surfaces as needs-attention — the
        /// tool-completion anchor is what covers sequentially queued
        /// permission dialogs. For a subagent session the wait surfaces
        /// on the attributed parent row instead (see
        /// `attentionSubagentParents`). Defaults to nil so existing
        /// memberwise call sites keep compiling.
        var turnBlockedCandidateAt: Date? = nil
        /// Immediate parent session id for subagent sessions, recorded from
        /// their events; nil for main sessions. Chains of nested subagents
        /// are resolved to the top-level ancestor at rollup time (see
        /// `subagentActivity(sessions:)`). Defaults to nil so existing
        /// memberwise call sites keep compiling.
        var parentSessionId: String? = nil
    }

    /// Per-parent rollup of active subagent work: how many subagent
    /// sessions are working under the attributed parent, and when the
    /// newest of them was last seen.
    struct SubagentActivity: Equatable {
        var count: Int
        var lastActivity: Date
    }

    /// Pruning horizon: sessions with no open turn and no activity for this
    /// long are dropped from the table.
    static let livenessWindow: TimeInterval = 120
    /// A turn silent longer than this is flagged as likely waiting for the
    /// user (permission/question): >3 minutes of silence rarely means
    /// anything else, while silent tool executions shorter than that must
    /// not false-positive. The flag clears on any new activity or turn
    /// completion.
    static let stallThreshold: TimeInterval = 180
    /// The fast attention lane: a `model.request.completed` or
    /// `tool.call.completed` inside an open turn, with no tool call,
    /// permission resolution, other heartbeat, or turn end for this long
    /// afterwards, means a human is being waited on (permission dialog or
    /// question). Auto-approved tools start within milliseconds of model
    /// completion, and the next model iteration within milliseconds of
    /// tool completion, so a silent gap of this size is a wait, not work;
    /// a long second parallel tool after a first completion can briefly
    /// re-flag for one window — same accepted trade-off class as the
    /// harness-lag flash. The multi-minute stall lane stays for dead
    /// CLIs — both lanes land on the same attention status.
    static let blockedOnUserThreshold: TimeInterval = 20
    /// A turn silent longer than this is assumed dead (crashed CLI): it
    /// decays to inactive instead of latching "stalled" until app restart.
    /// A resumed session simply logs a new `turn.started`.
    static let turnDecayTimeout: TimeInterval = 10 * 60
    /// Events dated further into the future than this are clock-skew
    /// garbage and are ignored.
    static let maxClockSkew: TimeInterval = 5 * 60
    /// Session-id prefix identifying subagent sessions; forwards to the
    /// canonical parsing constant (`CliLogParsing.subagentIDPrefix`) so
    /// existing call sites stay valid.
    static let subagentIDPrefix = CliLogParsing.subagentIDPrefix

    private(set) var tasks: [ZcodeTask] = []
    private(set) var lastError: String?
    private(set) var lastUpdated: Date?

    private let settings: SettingsStore?
    private let store: any TaskStoreProtocol
    private let pollInterval: Duration
    private let injectedLogSource: (() -> [CliSessionEvent])?
    private var logWatcher: CliLogWatcher?
    private var sessions: [String: SessionState] = [:]
    private var pollTask: Task<Void, Never>?

    init(
        settings: SettingsStore? = nil,
        store: any TaskStoreProtocol = ZcodeTaskStore(),
        pollInterval: Duration = .seconds(3),
        logSource: (() -> [CliSessionEvent])? = nil
    ) {
        self.settings = settings
        self.store = store
        self.pollInterval = pollInterval
        self.injectedLogSource = logSource
    }

    /// Tasks currently in flight: DB running-kind rows plus sessions with an
    /// open log turn.
    var runningTasks: [ZcodeTask] {
        tasks.filter { $0.status.isRunningKind }
    }

    /// Subagent sessions doing work right now: a subagent counts while its
    /// turn is open; `turn.completed` drops it immediately (no
    /// post-completion grace). Subagents never get their own task rows —
    /// their work is attributed to the parent task instead (see
    /// `subagentActivityByParent`) — but each one still counts toward the
    /// label's work indication.
    var activeSubagentCount: Int {
        sessions.filter { id, state in
            id.hasPrefix(Self.subagentIDPrefix) && state.turnActive
        }.count
    }

    /// The combined "work in progress" signal for the menu bar label:
    /// listed running tasks plus active subagent sessions ("3▶" = e.g. two
    /// main tasks and one subagent). A parent working via subagents now
    /// appears on both sides (its attributed row is a listed running task
    /// and its subagents each add one) — the label reads "work happening
    /// now", not a de-duplicated task census.
    var activeWorkCount: Int {
        runningTasks.count + activeSubagentCount
    }

    /// Subagent work attributed to top-level parents: one entry per
    /// attributable parent id — the count of active subagents under it
    /// and the newest of their activity dates (resolution rules in
    /// `subagentActivity(sessions:)`). Recomputed from the live sessions
    /// table on each access.
    var subagentActivityByParent: [String: SubagentActivity] {
        Self.subagentActivity(sessions: sessions)
    }

    /// How many subagent sessions are actively working under the given
    /// parent task right now; 0 when it has no attributed work.
    func activeSubagentCount(forParent parentID: String) -> Int {
        subagentActivityByParent[parentID]?.count ?? 0
    }

    /// Tasks blocked waiting for the user: sqlite needs_attention rows plus
    /// stalled log sessions plus fast-lane blocked-on-user sessions (a
    /// permission/question wait past `blockedOnUserThreshold` — a
    /// session's own wait or an attributed subagent's wait, resolved to
    /// the top-level ancestor) — one definition, so the list, the
    /// grouping, and the label's "!" agree.
    var needsAttentionTasks: [ZcodeTask] {
        let stalled = stalledTaskIDs
        return tasks.filter { $0.status.requiresAttention || stalled.contains($0.id) }
    }

    /// Finished-but-unviewed tasks (the client's unread dot still lit):
    /// the source for the menu bar's ✓ segment and the popover's
    /// COMPLETED group.
    var completedUnreadTasks: [ZcodeTask] {
        tasks.filter { $0.status == .completed && $0.unreadAt != nil }
    }

    /// Sessions with an active turn silent past the stall threshold — shown
    /// with the "!" marker in the menu rows. Subagent sessions are excluded:
    /// they routinely run long silent tool calls, so flagging them would
    /// false-positive the "!" constantly; the label's work count carries
    /// their signal instead. Parents with active subagents are excluded
    /// too: the parent's Task call sits in flight for minutes while its
    /// subagents work, so its own silence means delegation, not waiting.
    var stalledTaskIDs: Set<String> {
        let now = Date()
        let delegated = Set(subagentActivityByParent.keys)
        return Set(sessions.compactMap { id, state in
            guard !id.hasPrefix(Self.subagentIDPrefix),
                  state.turnActive,
                  !delegated.contains(id),
                  now.timeIntervalSince(state.lastActivity) > Self.stallThreshold else {
                return nil
            }
            return id
        })
    }

    /// Whether the user should be nudged.
    var needsUserAction: Bool {
        !needsAttentionTasks.isEmpty
    }

    /// The interval the next monitor cycle will sleep, in whole seconds:
    /// the live setting when settings are injected, otherwise the fixed
    /// fallback.
    var nextPollIntervalSeconds: Int {
        if let settings {
            return SettingsStore.clampTaskInterval(settings.taskPollIntervalSeconds)
        }
        return Int(pollInterval.components.seconds)
    }

    /// Starts polling. Safe to call repeatedly; only the first call has an
    /// effect.
    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.reload()
                do {
                    try await Task.sleep(for: self.currentPollInterval())
                } catch {
                    break // Task cancelled while sleeping.
                }
            }
        }
    }

    /// Stops polling.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func currentPollInterval() -> Duration {
        if settings != nil {
            return Duration.seconds(Double(nextPollIntervalSeconds))
        }
        return pollInterval
    }

    // MARK: - Cycle

    /// One cycle: consume new log events, then merge with the task index.
    /// Store failures record `lastError` and keep the last good list.
    private func reload() {
        Self.fold(consumeEvents(), into: &sessions, now: Date())
        do {
            let rows = try store.loadTasks(now: Date())
            lastError = nil
            lastUpdated = Date()
            tasks = Self.merged(rows: rows, sessions: sessions, now: Date())
        } catch let error as ZcodeTaskStoreError {
            switch error {
            case .databaseError(let message):
                lastError = message
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func consumeEvents() -> [CliSessionEvent] {
        if let injectedLogSource {
            return injectedLogSource()
        }
        if logWatcher == nil {
            logWatcher = CliLogWatcher()
        }
        return logWatcher?.consumeNewEvents() ?? []
    }

    /// Folds log events into the per-session liveness table, then expires
    /// stale state. Only WORK events count: turn boundaries set turn state
    /// — a turn ends on `turn.completed` OR `turn.failed` (a manual stop
    /// logs `turn.failed` and no `turn.completed` — verified against the
    /// CLI's real stop sequence; decay in `decayAndPrune` stays the
    /// backstop for a CLI killed with no events at all); heartbeats (see
    /// `isHeartbeat`) refresh `lastActivity` inside an open turn — or,
    /// when the session has NO state at all, synthesize an open turn: the
    /// only way to see a whitelisted work event without prior state is
    /// that the session's `turn.started` fell outside the startup tail
    /// (the app relaunched mid-turn), so the heartbeat itself is genuine
    /// evidence of live work. A heartbeat never reopens an ended turn
    /// (completed or failed — a real new turn always logs `turn.started`
    /// first). Non-work events — indexing, UI/telemetry, lifecycle,
    /// unknown — are ignored outright: they never create state and never
    /// refresh liveness, so background noise cannot make a session look
    /// active.
    /// The fast attention lane rides the same fold: a
    /// `model.request.completed` or `tool.call.completed` inside an
    /// open turn anchors a blocked-on-user candidate at the event's
    /// date — the tool-completion anchor covers sequentially queued
    /// permission dialogs (no model event lands between them); the
    /// anchor clears on the next `tool.call.started`, any other
    /// heartbeat (a phase, a response, a request start, a permission
    /// resolution), or a turn end — and `status(for:fallback:now:)`
    /// ages the anchor into the needs-attention reading at
    /// `blockedOnUserThreshold`.
    /// Subagent events additionally record their `parentSessionId` into
    /// the session's state (main sessions never carry one; a subagent
    /// event without it keeps the previously recorded value). Each event
    /// dates its session by its OWN `timestamp` (ISO-8601 UTC string; the
    /// legacy `ts` ms epoch is the fallback — the consumption time applies
    /// only when neither parses), so replayed startup history cannot
    /// fabricate liveness; events dated more than `maxClockSkew` into the
    /// future are dropped as clock garbage.
    static func fold(_ events: [CliSessionEvent], into sessions: inout [String: SessionState], now: Date) {
        let newestAllowed = now.addingTimeInterval(maxClockSkew)
        for event in events where event.date <= newestAllowed {
            switch event.event {
            case "turn.started":
                var state = sessions[event.sessionId]
                    ?? SessionState(lastActivity: event.date, turnActive: false)
                state.turnActive = true
                state.lastActivity = event.date
                // A new turn disproves any wait anchored in the previous
                // one (unreachable in the normal order — turn ends clear
                // the anchor first — but guards a missed turn-end event).
                state.turnBlockedCandidateAt = nil
                recordParent(event, into: &state)
                sessions[event.sessionId] = state
            case "turn.completed", "turn.failed":
                var state = sessions[event.sessionId]
                    ?? SessionState(lastActivity: event.date, turnActive: false)
                state.turnActive = false
                state.lastActivity = event.date
                // The turn ended; whatever it was waiting on is moot.
                state.turnBlockedCandidateAt = nil
                recordParent(event, into: &state)
                sessions[event.sessionId] = state
            case "tool.call.started":
                // A tool actually runs — the wait, if any, is over. Not a
                // heartbeat: no lastActivity refresh, no state creation,
                // only the anchor clears.
                if var state = sessions[event.sessionId] {
                    state.turnBlockedCandidateAt = nil
                    sessions[event.sessionId] = state
                }
            case "tool.call.completed":
                // The tool finished — the next event is either the next
                // model iteration (starts within milliseconds and clears
                // this anchor as a heartbeat) or the NEXT queued permission
                // dialog (no model event in between — this anchor is what
                // covers sequential dialogs). Not a heartbeat: no
                // lastActivity refresh, no state creation.
                if var state = sessions[event.sessionId] {
                    if state.turnActive {
                        state.turnBlockedCandidateAt = event.date
                    }
                    sessions[event.sessionId] = state
                }
            default:
                guard isHeartbeat(event.event) else {
                    continue // background noise: never creates or refreshes state
                }
                // A heartbeat proves work inside an open turn. For a
                // session with existing state it only refreshes
                // lastActivity (clearing a stall) — never reopens an
                // ended turn, because a real new turn always logs
                // turn.started first. A session with NO state at all
                // instead gets a SYNTHESIZED open turn: the only way to
                // see a whitelisted work event without prior state is
                // that the session's turn.started fell outside the
                // startup tail (the app relaunched mid-turn), so the
                // heartbeat is the restart-recovery signal.
                // (Permission resolution is NOT turn completion.)
                if var state = sessions[event.sessionId] {
                    guard state.turnActive else {
                        continue
                    }
                    state.lastActivity = event.date
                    // Fast attention lane: the model request COMPLETING is
                    // the wait signature — auto-approved tools begin
                    // milliseconds later, so silence past the anchor means
                    // a human is being waited on. Any other heartbeat is
                    // ongoing work and disproves the wait.
                    if event.event == "model.request.completed" {
                        state.turnBlockedCandidateAt = event.date
                    } else {
                        state.turnBlockedCandidateAt = nil
                    }
                    recordParent(event, into: &state)
                    sessions[event.sessionId] = state
                } else {
                    // A later turn.completed or turn.failed closes the
                    // synthetic turn exactly like a real one; a CLI that
                    // died mid-turn decays via turnDecayTimeout; the
                    // parent link keeps subagent attribution from the
                    // very first event (`recordParent`'s prefix guard
                    // applies here too — a main-session event never
                    // records one).
                    var state = SessionState(lastActivity: event.date, turnActive: true)
                    recordParent(event, into: &state)
                    sessions[event.sessionId] = state
                }
            }
        }
        decayAndPrune(&sessions, now: now)
    }

    /// Records a subagent event's parent attribution into its session
    /// state. Main-session events never carry the field (and are never
    /// scanned for it); a subagent event lacking it keeps any previously
    /// recorded value — the CLI repeats the field on every subagent
    /// event, but the replayed tail may begin mid-stream.
    private static func recordParent(_ event: CliSessionEvent, into state: inout SessionState) {
        guard event.sessionId.hasPrefix(subagentIDPrefix), let parent = event.parentSessionId else {
            return
        }
        state.parentSessionId = parent
    }

    /// Heartbeat events: work happening inside a turn — `fold` uses them
    /// to refresh an open turn and, when prior state was lost to an app
    /// restart, to synthesize one.
    private static func isHeartbeat(_ name: String) -> Bool {
        name == "turn.phase.started"
            || name == "turn.phase.completed"
            || name == "model.request.started"
            || name == "model.request.completed"
            || name.hasPrefix("model.response.")
            || name == "tool.permission.resolved"
    }

    /// Expires state so nothing lingers forever: turns silent past
    /// `turnDecayTimeout` decay to inactive (a crashed CLI stops flagging
    /// "stalled"), and sessions with no active turn and no activity for
    /// `livenessWindow` are dropped outright — they cannot affect any
    /// derivation anymore.
    static func decayAndPrune(_ sessions: inout [String: SessionState], now: Date) {
        var kept: [String: SessionState] = [:]
        kept.reserveCapacity(sessions.count)
        for (id, snapshot) in sessions {
            var state = snapshot
            if state.turnActive, now.timeIntervalSince(state.lastActivity) > turnDecayTimeout {
                state.turnActive = false
            }
            if !state.turnActive, now.timeIntervalSince(state.lastActivity) > livenessWindow {
                continue
            }
            kept[id] = state
        }
        sessions = kept
    }

    // MARK: - Attribution (pure, testable)

    /// Rolls ACTIVE subagent sessions up to their top-level parents: each
    /// subagent with an open turn resolves (via recorded `parentSessionId`
    /// links, through nested subagents) to a root main session, and the
    /// count plus newest `lastActivity` merge under that root id.
    /// Subagents whose chain cannot reach a main session (no parent
    /// recorded, or an intermediate ancestor with no state) are skipped —
    /// a subagent id must never become a listed task. Pure function of
    /// the sessions table.
    static func subagentActivity(sessions: [String: SessionState]) -> [String: SubagentActivity] {
        var byParent: [String: SubagentActivity] = [:]
        for (id, state) in sessions where id.hasPrefix(subagentIDPrefix) && state.turnActive {
            guard let root = rootParent(of: id, in: sessions) else {
                continue
            }
            var activity = byParent[root] ?? SubagentActivity(count: 0, lastActivity: .distantPast)
            activity.count += 1
            activity.lastActivity = max(activity.lastActivity, state.lastActivity)
            byParent[root] = activity
        }
        return byParent
    }

    /// Parents (top-level ancestors) whose attributed subagent waits on a
    /// user decision: the fast attention lane fired on the subagent's
    /// OWN state (`status(for:fallback:now:)` — the anchor aged past
    /// `blockedOnUserThreshold`, typically a permission dialog), and
    /// since subagent sessions are never rendered, the wait surfaces on
    /// the parent row instead. Resolves the same `parentSessionId`
    /// chain as `subagentActivity(sessions:)` to the top-level
    /// ancestor; any one blocked subagent suffices. Pure function of
    /// the sessions table; resolving the subagent's dialog clears its
    /// anchor and drops the parent from the set. Subagent stall-silence
    /// stays excluded — subagents routinely run long silent tool
    /// calls, so only the blocked-on-user anchor inherits, not silence.
    static func attentionSubagentParents(sessions: [String: SessionState], now: Date) -> Set<String> {
        var parents: Set<String> = []
        for (id, state) in sessions where id.hasPrefix(subagentIDPrefix) {
            guard status(for: state, fallback: .unknown, now: now) == .needsAttention,
                  let root = rootParent(of: id, in: sessions) else {
                continue
            }
            parents.insert(root)
        }
        return parents
    }

    /// The top-level ancestor of a subagent session: follows
    /// `parentSessionId` links while the current id is itself
    /// subagent-prefixed AND has state, guarding against cycles with a
    /// visited set. Nil when the chain is unresolvable — no parent
    /// recorded, a broken link, a cycle, or a root that is still a
    /// subagent (never listable).
    private static func rootParent(of id: String, in sessions: [String: SessionState]) -> String? {
        var current = id
        var visited: Set<String> = [id]
        while current.hasPrefix(subagentIDPrefix), let state = sessions[current] {
            guard let parent = state.parentSessionId, !visited.contains(parent) else {
                return nil // no recorded parent, or a cyclic chain
            }
            visited.insert(parent)
            current = parent
        }
        return current.hasPrefix(subagentIDPrefix) ? nil : current
    }

    // MARK: - Merge (pure, testable)

    /// Merges DB rows with log-session states: rows get log-derived status
    /// when their session is known; log sessions without a row become
    /// synthetic tasks ("Session <last8>"). Subagent sessions are tracked
    /// (they count toward `activeWorkCount`) but never listed — their work
    /// is attributed to the parent instead (see
    /// `subagentActivity(sessions:)`): a parent with active subagents reads
    /// as running with its age lifted to the newest subagent event, a
    /// subagent's own blocked-on-user wait reads on the attributed parent
    /// as needs_attention (`attentionSubagentParents`), and a parent
    /// missing from BOTH sources (an app restart mid-run: no row, no log
    /// state — the child events alone identify it) is synthesized from
    /// the attribution. Result is newest-first by updatedAt.
    static func merged(rows: [ZcodeTask], sessions: [String: SessionState], now: Date) -> [ZcodeTask] {
        let activity = subagentActivity(sessions: sessions)
        // Attributed parents whose subagent waits on a user decision —
        // the wait surfaces on the parent row (see
        // `attentionSubagentParents`).
        let attentionParents = attentionSubagentParents(sessions: sessions, now: now)
        var result: [ZcodeTask] = []
        // Ids already emitted by the earlier passes; the third pass skips
        // them so an attributed parent is never duplicated.
        var seen: Set<String> = []
        for var row in rows {
            seen.insert(row.id)
            if let state = sessions[row.id] {
                row.status = status(for: state, fallback: row.status, now: now)
            }
            if let subagents = activity[row.id] {
                row = withSubagents(row, subagents, attention: attentionParents.contains(row.id))
            }
            result.append(row)
        }
        for (id, state) in sessions where !seen.contains(id) {
            guard !id.hasPrefix(subagentIDPrefix) else {
                continue
            }
            seen.insert(id)
            var synthetic = ZcodeTask(
                id: id,
                title: "Session \(id.suffix(8))",
                status: status(for: state, fallback: .unknown, now: now),
                workspacePath: "",
                updatedAt: state.lastActivity
            )
            if let subagents = activity[id] {
                synthetic = withSubagents(synthetic, subagents, attention: attentionParents.contains(id))
            }
            result.append(synthetic)
        }
        for (parentID, subagents) in activity where !seen.contains(parentID) {
            // The parent lost its state entirely and has no DB row —
            // synthesize a running task from the child attribution alone
            // (needs_attention when a blocked subagent hands the wait up).
            result.append(ZcodeTask(
                id: parentID,
                title: "Session \(parentID.suffix(8))",
                status: attentionParents.contains(parentID) ? .needsAttention : .running,
                workspacePath: "",
                updatedAt: subagents.lastActivity
            ))
        }
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// A task presentation lifted to show ongoing subagent work: while a
    /// parent's subagents run, its DB row is stale (the CLI leaves its
    /// status/updated_at untouched) and its own turn is silent (its Task
    /// call is in flight), so active subagents force the running
    /// indication — a genuine needs_attention still wins, and so does a
    /// subagent's own blocked-on-user wait (attention: the subagent is
    /// never rendered, the parent carries it) — and refresh the row's
    /// age to the newest subagent event. Other input-row fields (the
    /// workspace path, the unread dot) forward unchanged.
    private static func withSubagents(_ task: ZcodeTask, _ subagents: SubagentActivity, attention: Bool) -> ZcodeTask {
        ZcodeTask(
            id: task.id,
            title: task.title,
            status: (task.status == .needsAttention || attention) ? .needsAttention : .running,
            workspacePath: task.workspacePath,
            updatedAt: max(task.updatedAt, subagents.lastActivity),
            unreadAt: task.unreadAt
        )
    }

    /// Status for a session: sqlite needs_attention overrides everything;
    /// the fast attention lane comes next — an open turn whose
    /// blocked-on-user anchor has aged past `blockedOnUserThreshold`
    /// surfaces as needs-attention (a permission dialog or question,
    /// the same status the stall lane and the needs_attention row land
    /// on); an open turn is otherwise running; otherwise the fallback
    /// (DB) status stands — a completed turn goes idle immediately.
    static func status(
        for state: SessionState,
        fallback: ZcodeTask.TaskStatus,
        now: Date
    ) -> ZcodeTask.TaskStatus {
        if fallback == .needsAttention {
            return .needsAttention
        }
        if let blockedSince = state.turnBlockedCandidateAt,
           state.turnActive,
           now.timeIntervalSince(blockedSince) >= blockedOnUserThreshold {
            return .needsAttention
        }
        if state.turnActive {
            return .running
        }
        return fallback
    }

    /// Splits capped active tasks into status groups using the SAME
    /// precedence as TaskRow's marker and `needsAttentionTasks` — a
    /// stalled session is attention, not running — so the grouping, the
    /// row marker, and the menu bar "!" share one definition of
    /// "needs attention": needs_attention status OR a stalled session
    /// OR a session blocked on a user decision — own wait or an
    /// attributed subagent's wait, resolved to the top-level ancestor
    /// (both land via the derived needs_attention status). Pure;
    /// preserves order; the two groups are mutually exclusive and
    /// exhaustive over `active`.
    nonisolated static func activeStatusGroups(
        _ active: [ZcodeTask],
        stalled: Set<String>
    ) -> (running: [ZcodeTask], attention: [ZcodeTask]) {
        var running: [ZcodeTask] = []
        var attention: [ZcodeTask] = []
        for task in active {
            if task.status.requiresAttention || stalled.contains(task.id) {
                attention.append(task)
            } else {
                running.append(task)
            }
        }
        return (running: running, attention: attention)
    }
}
