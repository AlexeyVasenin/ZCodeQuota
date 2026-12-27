import AppKit
import os
import SwiftUI

/// The menu bar label: the remaining percentage of the 5-hour window once a
/// snapshot exists, and a neutral placeholder before the first successful
/// fetch. Under 10 percent remaining the label turns red. Trailing glyphs
/// flag active ZCode tasks (▶ running, optionally prefixed by the
/// active-session count, ! needs attention).
struct QuotaMenuBarLabel: View {
    let model: QuotaViewModel
    let settings: SettingsStore?
    let taskMonitor: TaskMonitor?

    var body: some View {
        if let snapshot = model.snapshot {
            let showWeek = settings?.showWeekInMenuBar ?? true
            let showResetCountdown = settings?.showResetCountdown ?? true
            let showSessionCount = settings?.showSessionCount ?? true
            // Work indication: listed running tasks PLUS active subagents
            // (subagents stay out of the task list but count as work).
            let workCount = taskMonitor?.activeWorkCount ?? 0
            let needsAttention = taskMonitor?.needsUserAction ?? false
            Image(nsImage: Self.statusImage(
                for: snapshot,
                now: model.now,
                showWeek: showWeek,
                showResetCountdown: showResetCountdown,
                fiveHourDotColor: settings.flatMap { SettingsStore.color(fromHex: $0.fiveHourDotHex) } ?? .systemBlue,
                weekDotColor: settings.flatMap { SettingsStore.color(fromHex: $0.weekDotHex) } ?? .systemGreen,
                sessionCount: workCount,
                showSessionCount: showSessionCount,
                hasNeedsAttentionTasks: needsAttention
            ))
            .accessibilityLabel(accessibilityText(
                for: snapshot,
                showWeek: showWeek,
                activeWorkCount: workCount,
                needsAttention: needsAttention
            ))
        } else {
            Text("—")
                .monospacedDigit()
                .accessibilityLabel("ZCode quota unavailable")
        }
    }

    private func accessibilityText(
        for snapshot: QuotaSnapshot,
        showWeek: Bool,
        activeWorkCount: Int,
        needsAttention: Bool
    ) -> String {
        var text = "ZCode quota: 5 hour window \(snapshot.percentRemaining) percent remaining"
        if showWeek, let week = snapshot.week {
            text += "; week \(week.percentRemaining) percent remaining"
        }
        if activeWorkCount > 0 {
            text += "; \(activeWorkCount) ZCode tasks running"
        }
        if needsAttention {
            text += "; ZCode needs your attention"
        }
        return text
    }

    /// Vertical lift for the small dot glyphs so their centers align with the
    /// visual middle of the percent text (they otherwise sit on the baseline).
    private static let dotBaselineOffset: CGFloat = 1.5

    // Task glyphs are larger than the ● dots; their baseline lift is tuned
    // separately so their centers align with the text's visual middle.
    private static let runBaselineOffset: CGFloat = 0.5      // ▶ (11pt)
    private static let bangBaselineOffset: CGFloat = 0.5     // ! (12pt bold)

    /// The whole label as one non-template image: the `.menu` status item
    /// flattens Text colors to its own template tint (dots/text would render
    /// white), while an explicitly non-template NSImage keeps its colors and
    /// sizes the item correctly.
    private static func statusImage(
        for snapshot: QuotaSnapshot,
        now: Date,
        showWeek: Bool,
        showResetCountdown: Bool,
        fiveHourDotColor: NSColor,
        weekDotColor: NSColor,
        sessionCount: Int,
        showSessionCount: Bool,
        hasNeedsAttentionTasks: Bool
    ) -> NSImage {
        let dotFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
        // Task-indicator glyphs have smaller footprints than ● at the same
        // point size; bumping their sizes restores visual parity with the
        // dots. Named for easy future tweaking.
        let runGlyphFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let bangFont = NSFont.systemFont(ofSize: 12, weight: .bold)
        // Menu bar text font with tabular (monospaced) digits; size 0 = default.
        let textFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

        let fiveHourColor: NSColor = snapshot.remainingFraction < 0.1 ? .red : .labelColor
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: "●", attributes: [.font: dotFont, .foregroundColor: fiveHourDotColor, .baselineOffset: dotBaselineOffset]))
        result.append(NSAttributedString(string: " \(snapshot.percentRemaining)%", attributes: [.font: textFont, .foregroundColor: fiveHourColor]))
        if showWeek, let week = snapshot.week {
            result.append(NSAttributedString(string: "  ●", attributes: [.font: dotFont, .foregroundColor: weekDotColor, .baselineOffset: dotBaselineOffset]))
            result.append(NSAttributedString(string: " \(week.percentRemaining)%", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor]))
        }
        if showResetCountdown,
           let resetAt = snapshot.fiveHour.nextResetAt,
           let countdown = QuotaFormat.countdownShort(from: now, to: resetAt) {
            result.append(NSAttributedString(string: "  ⏱ \(countdown)", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor]))
        }
        if sessionCount > 0 {
            // Active-session count (e.g. " 2") leads the ▶ glyph; sized like
            // the percentage text, colored to pair with ▶.
            if showSessionCount {
                result.append(NSAttributedString(string: " \(sessionCount)", attributes: [.font: textFont, .foregroundColor: NSColor.systemIndigo]))
            }
            result.append(NSAttributedString(string: "  ▶", attributes: [.font: runGlyphFont, .foregroundColor: NSColor.systemIndigo, .baselineOffset: runBaselineOffset]))
        }
        if hasNeedsAttentionTasks {
            result.append(NSAttributedString(string: "  !", attributes: [.font: bangFont, .foregroundColor: NSColor.systemOrange, .baselineOffset: bangBaselineOffset]))
        }

        let size = result.size()
        let image = NSImage(size: size, flipped: false) { rect in
            result.draw(in: rect)
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// The popover content. `MenuBarExtra`'s `.window` style hosts this as a
/// real window anchored to the status item (key window while open,
/// dismissed by outside clicks), so the quota headline, the task rows,
/// and the actions are ordinary styled views: colored dots and markers,
/// bright inert task rows, real buttons — none of which the old `.menu`
/// style could express (its plain Text rows rendered as disabled gray
/// items).
struct QuotaMenuContent: View {
    private static let log = Logger(subsystem: "dev.zcode-quota", category: "tasks")

    /// ZCode desktop client's bundle identifier (verified:
    /// /Applications/ZCode.app); keys the app-URL resolution in
    /// `zcodeAppURL()`.
    private static let zcodeBundleID = "dev.zcode.app"

    let model: QuotaViewModel
    /// Live settings: the dot colors and the week/countdown lines. Nil
    /// keeps the defaults (system blue/green dots, both lines shown).
    let settings: SettingsStore?
    let taskMonitor: TaskMonitor?
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // Measured rhythm: text-zone air is uniform ~7pt optical
        // (13-15px at 2x, pixel-verified) via the 4pt stack spacing
        // plus the lines' own slack; the boundaries around the bigger
        // elements — the task rows and the footer — keep their 12pt
        // section air via the +8pt compensations.
        VStack(alignment: .leading, spacing: 4) {
            QuotaHeader(model: model, settings: settings)
            Divider()
            taskSection
            Divider()
                // tasks → divider: 4 + 8 = 12pt section air.
                .padding(.top, 8)
            footerButtons
                // divider → footer: 4 + 8 = 12pt section air.
                .padding(.top, 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 16)
        .frame(width: 340)
    }

    // MARK: - Sections

    /// The tasks block: a quiet uppercase label header, then the rows
    /// with ongoing activity — or, when none, an equally quiet
    /// placeholder line (the rows stay primary so active work stands
    /// out). An activity view, not a history — finished/idle tasks are
    /// intentionally hidden: the filter keeps rows whose status is
    /// running-kind or needs_attention (statuses are derived in
    /// `TaskMonitor.merged`, whose doc covers the derivations; parents
    /// with active subagents and stalled sessions both surface as
    /// running there, so they stay listed). The predicate lives here in
    /// the view by design. Rows are informational only — plain text, no
    /// click action (the client's only external open channel opens the
    /// workspace, not the task, behind a trust dialog; launching the
    /// app remains the "Open" button below).
    @ViewBuilder
    private var taskSection: some View {
        Text("ZCode Tasks")
            .font(.caption2.weight(.semibold))
            .textCase(.uppercase)
            .kerning(0.8)
            .foregroundStyle(.tertiary)
        if let taskMonitor {
            // Working now or waiting for the user — applied before the
            // row cap so the limit counts only active rows.
            let activeTasks = taskMonitor.tasks.filter {
                $0.status.isRunningKind || $0.status.requiresAttention
            }
            if taskMonitor.lastError != nil {
                Text("Tasks unavailable")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if activeTasks.isEmpty {
                Text("No active tasks")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(activeTasks.prefix(8)) { task in
                    TaskRow(
                        task: task,
                        isStalled: taskMonitor.stalledTaskIDs.contains(task.id),
                        subagents: taskMonitor.activeSubagentCount(forParent: task.id),
                        now: model.now
                    )
                }
            }
        } else {
            Text("No active tasks")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    /// The 5-hour dot color, resolved exactly like the header's dots
    /// (settings hex, system blue fallback): the footer's prominent
    /// Open button carries it as its accent.
    private var fiveHourDotColor: Color {
        Color(nsColor: settings.flatMap { SettingsStore.color(fromHex: $0.fiveHourDotHex) } ?? .systemBlue)
    }

    /// The footer: four equal-width actions in one row. Open leads as
    /// the primary action, prominent and tinted with the 5-hour dot
    /// color — the quota accent carried through; Refresh, Settings and
    /// Quit are quiet bordered peers (Quit is a utility escape hatch,
    /// not an emergency, so it stays neutral gray). Each Label carries
    /// the infinite frame, not the Button: capsule chrome follows its
    /// content's width, so only a label-level frame stretches the
    /// capsule edge-to-edge — a Button-level frame would widen just the
    /// hit area and center the capsule inside it.
    private var footerButtons: some View {
        HStack(spacing: 8) {
            Button {
                openZCodeApp()
            } label: {
                Label("Open", systemImage: "chevron.left.forwardslash.chevron.right")
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(fiveHourDotColor)

            Button {
                Task { await model.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            // Activate first: as an accessory (LSUIElement) app the Settings
            // window would otherwise open without focus.
            Button {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            } label: {
                Label("Settings…", systemImage: "gearshape")
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit", systemImage: "power")
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    // MARK: - ZCode app launching

    /// Resolves the ZCode application URL by bundle identifier first, then
    /// the standard /Applications path; nil when ZCode is not installed.
    private func zcodeAppURL() -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.zcodeBundleID) {
            return url
        }
        let fallbackURL = URL(fileURLWithPath: "/Applications/ZCode.app")
        if FileManager.default.fileExists(atPath: fallbackURL.path) {
            return fallbackURL
        }
        return nil
    }

    /// Opens the ZCode desktop client (activating it when already running);
    /// does nothing when ZCode is not installed.
    private func openZCodeApp() {
        guard let target = zcodeAppURL() else { return }
        Task {
            do {
                try await NSWorkspace.shared.openApplication(
                    at: target,
                    configuration: NSWorkspace.OpenConfiguration()
                )
            } catch {
                // No secrets involved — just the launch error description.
                Self.log.error("failed to launch ZCode: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// The quota block at the top of the popover: two parallel metric rows —
/// "5h N% remaining" and, when present and allowed, "Week N% remaining" —
/// both carrying an explicit window label at the same title3 size with
/// the same 8pt dot, each with its reset moment trailing on the same
/// row (time-only for the 5-hour window, which falls later today; date
/// plus time for the weekly one, which ends days away), and each over a
/// thin usage bar tinted with its dot color (the 5-hour bar goes red in
/// the under-10-percent zone, mirroring its percent). A hairline ends
/// the metrics, separating them from the metadata cluster below — the
/// detail captions (level, freshness, fetch failure). No countdown is
/// stated in the popover — the live ⏱ belongs to the menu bar label, gated by
/// `showResetCountdown` there. Renders the pre-snapshot states — the
/// fetch error, or loading/no-data — until the first snapshot lands.
/// The week-line flag and the dot colors come from the same settings as
/// the menu bar label.
private struct QuotaHeader: View {
    let model: QuotaViewModel
    let settings: SettingsStore?

    var body: some View {
        if let snapshot = model.snapshot {
            // Spacing 0 with explicit .padding(.top) gaps so every gap is
            // deterministic by construction. The historical asymmetric gaps
            // had a different cause: the progress bar drawing past its
            // constrained frame (see `quotaBar`), not stack spacing.
            VStack(alignment: .leading, spacing: 0) {
                fiveHourSection(snapshot)
                if showWeek, let week = snapshot.week {
                    weekSection(week)
                        .padding(.top, 6)
                }
                // Hairline between the quota metrics and the metadata
                // cluster.
                Divider()
                    // bar → hairline: 0 explicit + the control's ~6pt
                    // internal bottom pad = ~6pt visual. The extra 0.5pt
                    // shifts the hairline down 1px at 2x: the caption's
                    // optical top sits ~1.5px below its first ink
                    // (ascender tips near-invisible), so the hairline
                    // centers between the bar's hard edge and the
                    // caption's optical anchor — pixel-anchored 13.5/13.
                    .padding(.top, 0.5)
                detailLines(snapshot)
                    // 2pt compensates the caption font's internal leading
                    // (~4pt, pixel-measured), so the first glyphs sit
                    // visually ~6pt below the hairline, matching the
                    // bar-side gap.
                    .padding(.top, 2)
            }
            // One VoiceOver element: the visual pieces restate the quota,
            // so the label carries the summary instead.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary(for: snapshot))
        } else if let error = model.error {
            Text(error.userMessage)
                .foregroundStyle(.red)
        } else {
            Text(model.isFetching ? "Loading quota…" : "No quota data yet")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Rows

    /// The 5-hour row: dot (center alignment keeps it on the metric's
    /// optical middle), "5h N% remaining" (red under 10 percent, like
    /// the menu bar label), and its reset moment — time-only, since it
    /// falls later today — trailing right in body-size secondary, the
    /// same single-segment shape as the week row. No countdown here: the
    /// live ⏱ is the menu bar label's, gated by `showResetCountdown`
    /// there.
    private func headlineRow(_ snapshot: QuotaSnapshot) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(fiveHourDotColor)
                .frame(width: 8, height: 8)
            Text("5h \(snapshot.percentRemaining)% remaining")
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(snapshot.remainingFraction < 0.1 ? Color.red : Color.primary)
            Spacer()
            if let resetAt = snapshot.fiveHour.nextResetAt {
                Text("resets \(QuotaFormat.timeString(resetAt))")
                    .font(.body)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The 5-hour metric block: its row plus the thin usage bar hugging
    /// it from below (bar tint mirrors the percent's red zone).
    private func fiveHourSection(_ snapshot: QuotaSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            headlineRow(snapshot)
            quotaBar(
                value: snapshot.remainingFraction,
                tint: snapshot.remainingFraction < 0.1 ? .red : fiveHourDotColor
            )
        }
    }

    /// The weekly window row: the same shape and sizes as the 5-hour row
    /// (8pt dot, title3 metric), with its reset moment — date plus
    /// time, since the window ends days away — trailing right in
    /// body-size secondary. Honors `showWeekInMenuBar`, the same flag
    /// the menu bar label uses.
    @ViewBuilder
    private func weekLine(_ week: QuotaSnapshot.Window) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(weekDotColor)
                .frame(width: 8, height: 8)
            Text("Week \(week.percentRemaining)% remaining")
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
            Spacer()
            if let resetAt = week.nextResetAt {
                Text("resets \(QuotaFormat.dateAndTimeString(resetAt))")
                    .font(.body)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The weekly metric block: its row plus its usage bar, shown under
    /// the same `showWeekInMenuBar` gate as the row itself.
    private func weekSection(_ week: QuotaSnapshot.Window) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            weekLine(week)
            quotaBar(value: weekRemainingFraction(week), tint: weekDotColor)
        }
    }

    /// The thin usage bar under a metric row: a native linear progress
    /// view at its natural height, full content width, tinted with the
    /// row's dot color. No height frame, on purpose: a constrained
    /// frame clips the layout but not the drawing — the original
    /// 4pt-frame bug. Natural height is not drawing height either: the
    /// control lays out ~20pt with the ~8pt drawing centered on ~6pt
    /// hidden pads. The bottom pad inflates the bar→hairline gap and is
    /// compensated at the Divider's padding (see the header stack); the
    /// top pad stays as-is — the text→bar air it produces is the
    /// long-standing look. Decorative by design — the header's
    /// accessibility element folds the whole block into one labeled
    /// summary, so the bar stays out of VoiceOver on its own.
    private func quotaBar(value: Double, tint: Color) -> some View {
        ProgressView(value: value)
            .progressViewStyle(.linear)
            .tint(tint)
    }

    /// The weekly window's remaining fraction in 0...1: total guarded
    /// against zero, clamped so an over-full window cannot overflow the
    /// bar.
    private func weekRemainingFraction(_ week: QuotaSnapshot.Window) -> Double {
        guard week.total > 0 else { return 0 }
        return min(max(Double(week.remaining) / Double(week.total), 0), 1)
    }

    /// The caption detail block: the plan level, freshness (last update
    /// plus the next poll), and the fetch failure in red when one exists
    /// (the last good snapshot stays on screen, so the failure rides
    /// along as a caption). The windows' reset moments live on the
    /// metric rows above, not here.
    private func detailLines(_ snapshot: QuotaSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let level = snapshot.level, !level.isEmpty {
                Text("Level: \(level)")
            }
            if let updated = model.lastUpdated {
                Text("Updated \(QuotaFormat.timeString(updated)) · next poll in \(QuotaFormat.secondsLabel(model.nextPollIntervalSeconds))")
            }
            if let error = model.error {
                Text(error.userMessage)
                    .foregroundStyle(.red)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: - Settings-driven appearance

    /// Whether the week line shows (defaults on, like the label).
    private var showWeek: Bool {
        settings?.showWeekInMenuBar ?? true
    }

    /// The 5-hour dot color: the settings hex when one parses, system
    /// blue otherwise — the same resolution `QuotaMenuBarLabel` applies.
    private var fiveHourDotColor: Color {
        Color(nsColor: settings.flatMap { SettingsStore.color(fromHex: $0.fiveHourDotHex) } ?? .systemBlue)
    }

    /// The weekly dot color: the settings hex when one parses, system
    /// green otherwise — the same resolution `QuotaMenuBarLabel` applies.
    private var weekDotColor: Color {
        Color(nsColor: settings.flatMap { SettingsStore.color(fromHex: $0.weekDotHex) } ?? .systemGreen)
    }

    // MARK: - Accessibility

    /// VoiceOver summary mirroring the menu bar label's accessibility
    /// text: the 5-hour headline plus the week line when shown.
    private func accessibilitySummary(for snapshot: QuotaSnapshot) -> String {
        var text = "ZCode quota: 5 hour window \(snapshot.percentRemaining) percent remaining"
        if showWeek, let week = snapshot.week {
            text += "; week \(week.percentRemaining) percent remaining"
        }
        return text
    }
}

/// One task row: marker, title, active-subagent count, relative age —
/// e.g. "▶ Fix auth bug +2 5m", "! Review plan 2h". Inert by design —
/// plain text, no click action (the client's only external open channel
/// opens the workspace, not the task, behind a trust dialog; launching
/// the app remains the "Open" button in the popover). The "!"
/// marks needs_attention rows and stalled log sessions alike (it wins
/// over the running reading); "▶" marks running-kind work; "·" is the
/// defensive default for statuses the section's activity filter never
/// passes through. The "+N" segment appears only while subagent sessions
/// are working under the task; their attributed work keeps the parent
/// running (▶) and never stalled meanwhile (see
/// `TaskMonitor.subagentActivityByParent`).
private struct TaskRow: View {
    /// The row's status marker; derived once so the precedence (attention
    /// beats running) lives in exactly one place — the accessibility
    /// label's state word reuses the derived case.
    private enum Marker {
        /// Running-kind work — "▶", indigo, semibold.
        case running
        /// Needs the user (needs_attention or stalled) — "!", orange, bold.
        case attention
        /// Everything else — "·", secondary.
        case idle

        /// The state in words, for the row's accessibility label.
        var stateWord: String {
            switch self {
            case .running:
                "Running"
            case .attention:
                "Needs attention"
            case .idle:
                "Idle"
            }
        }
    }

    private let task: ZcodeTask
    private let marker: Marker
    private let subagents: Int
    private let age: String

    init(task: ZcodeTask, isStalled: Bool, subagents: Int, now: Date) {
        self.task = task
        if task.status.requiresAttention || isStalled {
            self.marker = .attention
        } else if task.status.isRunningKind {
            self.marker = .running
        } else {
            self.marker = .idle
        }
        self.subagents = subagents
        self.age = QuotaFormat.relativeTimeAgo(from: task.updatedAt, to: now)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            markerText
            Text(task.title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if subagents > 0 {
                Text("+\(subagents)")
                    .foregroundStyle(.secondary)
            }
            Text(age)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.vertical, 2)
        // One VoiceOver element: the hidden marker glyph carried the state
        // visually only, so this label carries it audibly.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// The row's VoiceOver text: the state in words, then the title,
    /// subagent count, and age. ("now" from `relativeTimeAgo` renders as
    /// "just now" — "now ago" would read wrong.)
    private var accessibilityText: String {
        let subagentSegment = subagents > 0 ? ", \(subagents) subagents" : ""
        let ageSegment = age == "now" ? "just now" : "\(age) ago"
        return "\(marker.stateWord), \(task.title)\(subagentSegment), \(ageSegment)"
    }

    /// The marker glyph, colored to carry the row's state at a glance.
    /// Hidden from VoiceOver: the glyph's character name adds noise — the
    /// row's accessibility label carries the state instead.
    private var markerText: some View {
        Group {
            switch marker {
            case .running:
                Text("▶")
                    .foregroundStyle(.indigo)
                    .font(.body.weight(.semibold))
            case .attention:
                Text("!")
                    .foregroundStyle(.orange)
                    .font(.body.weight(.bold))
            case .idle:
                Text("·")
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}
