import AppKit
import os
import SwiftUI

/// The menu bar label: the remaining percentage of the 5-hour window once a
/// snapshot exists, and a neutral placeholder before the first successful
/// fetch. Under 10 percent remaining the percent turns red, in both marker
/// styles. Trailing segments flag active ZCode tasks (▸ with the
/// active-session count, ✓ finished-but-unviewed tasks to review,
/// ! needs attention). Quota markers follow
/// `menuBarMarkerStyle`: letter prefixes ("5h N% · W N%", the mono
/// default) or the opt-in colored dots ("● N%" pairs) in the stored
/// colors.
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
            // Finished-but-unviewed count: the client's unread dot, the
            // same data the popover's COMPLETED group shows.
            let finishedCount = taskMonitor?.completedUnreadTasks.count ?? 0
            Image(nsImage: Self.statusImage(
                for: snapshot,
                now: model.now,
                showWeek: showWeek,
                showResetCountdown: showResetCountdown,
                markerStyle: settings?.menuBarMarkerStyle ?? .letters,
                fiveHourDotColor: settings.flatMap { SettingsStore.color(fromHex: $0.fiveHourDotHex) } ?? .systemBlue,
                weekDotColor: settings.flatMap { SettingsStore.color(fromHex: $0.weekDotHex) } ?? .systemGreen,
                sessionCount: workCount,
                showSessionCount: showSessionCount,
                completedUnreadCount: finishedCount,
                hasNeedsAttentionTasks: needsAttention
            ))
            .accessibilityLabel(accessibilityText(
                for: snapshot,
                showWeek: showWeek,
                showResetCountdown: showResetCountdown,
                now: model.now,
                activeWorkCount: workCount,
                completedUnreadCount: finishedCount,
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
        showResetCountdown: Bool,
        now: Date,
        activeWorkCount: Int,
        completedUnreadCount: Int,
        needsAttention: Bool
    ) -> String {
        var text = "Zcode quota: 5 hour window \(snapshot.percentRemaining) percent remaining"
        if showWeek, let week = snapshot.week {
            text += "; week \(week.percentRemaining) percent remaining"
        }
        if activeWorkCount > 0 {
            text += "; \(activeWorkCount) ZCode task\(activeWorkCount == 1 ? "" : "s") running"
        }
        if completedUnreadCount > 0 {
            text += "; \(completedUnreadCount) completed task\(completedUnreadCount == 1 ? "" : "s") to review"
        }
        if needsAttention {
            text += "; ZCode needs your attention"
        }
        if showResetCountdown,
           let resetAt = snapshot.fiveHour.nextResetAt,
           resetAt > now {
            let totalMinutes = Int(resetAt.timeIntervalSince(now) / 60)
            let hours = totalMinutes / 60
            let minutes = totalMinutes % 60
            var parts: [String] = []
            if hours > 0 {
                parts.append("\(hours) hour\(hours == 1 ? "" : "s")")
            }
            if minutes > 0 || hours == 0 {
                parts.append("\(minutes) minute\(minutes == 1 ? "" : "s")")
            }
            if !parts.isEmpty {
                text += "; " + parts.joined(separator: " ") + " to reset"
            }
        }
        return text
    }

    /// Vertical lift for the small dot glyphs so their centers align with the
    /// visual middle of the percent text (they otherwise sit on the baseline).
    private static let dotBaselineOffset: CGFloat = 1.5

    // Task glyphs have different optical sizes than the surrounding text;
    // their fonts and baseline lift are tuned so their centers align with
    // the text's visual middle.
    private static let runBaselineOffset: CGFloat = 0.5      // ▶ (11pt)
    private static let bangBaselineOffset: CGFloat = 0.5     // ! (12pt bold)

    /// The whole label as one non-template image: the `.menu` status item
    /// flattens Text colors to its own template tint (colored text/glyphs
    /// would render white), while an explicitly non-template NSImage keeps
    /// its colors and sizes the item correctly.
    private static func statusImage(
        for snapshot: QuotaSnapshot,
        now: Date,
        showWeek: Bool,
        showResetCountdown: Bool,
        markerStyle: MenuBarMarkerStyle,
        fiveHourDotColor: NSColor,
        weekDotColor: NSColor,
        sessionCount: Int,
        showSessionCount: Bool,
        completedUnreadCount: Int,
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

        // Segment assembly, joined by " · " separators; empty segments leave
        // no orphans. Letters mode (the mono default) reads
        // "5h 77% · W 44% · ▸2 · ✓1 · ⏱ 2:14"; colored-dots mode swaps the
        // letter prefixes for "●" dots in the stored colors.
        let fiveHourColor: NSColor = snapshot.remainingFraction < 0.1 ? .red : .labelColor
        var segments: [[NSAttributedString]] = []
        switch markerStyle {
        case .letters:
            segments.append([
                NSAttributedString(string: "5h ", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor]),
                NSAttributedString(string: "\(snapshot.percentRemaining)%", attributes: [.font: textFont, .foregroundColor: fiveHourColor])
            ])
            if showWeek, let week = snapshot.week {
                segments.append([
                    NSAttributedString(string: "W ", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor]),
                    NSAttributedString(string: "\(week.percentRemaining)%", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor])
                ])
            }
        case .coloredDots:
            segments.append([
                NSAttributedString(string: "●", attributes: [.font: dotFont, .foregroundColor: fiveHourDotColor, .baselineOffset: dotBaselineOffset]),
                NSAttributedString(string: " \(snapshot.percentRemaining)%", attributes: [.font: textFont, .foregroundColor: fiveHourColor])
            ])
            if showWeek, let week = snapshot.week {
                segments.append([
                    NSAttributedString(string: "●", attributes: [.font: dotFont, .foregroundColor: weekDotColor, .baselineOffset: dotBaselineOffset]),
                    NSAttributedString(string: " \(week.percentRemaining)%", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor])
                ])
            }
        }
        if sessionCount > 0 {
            // Work segment: the ▸ glyph leads, the count follows with no
            // inner space (e.g. "▸2"); hiding the count keeps the glyph.
            var workSegment = [NSAttributedString(string: "▸", attributes: [.font: runGlyphFont, .foregroundColor: NSColor.labelColor, .baselineOffset: runBaselineOffset])]
            if showSessionCount {
                workSegment.append(NSAttributedString(string: "\(sessionCount)", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor]))
            }
            segments.append(workSegment)
        }
        if completedUnreadCount > 0 {
            // Finished-but-unviewed segment: "✓ N" — the glyph reads as a
            // word, so it takes an inner space (unlike the flag-tight
            // "▸N"). Neutral labelColor: finished work is informational,
            // not a problem — red stays reserved for problems.
            segments.append([NSAttributedString(string: "✓ \(completedUnreadCount)", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor])])
        }
        if hasNeedsAttentionTasks {
            segments.append([NSAttributedString(string: "!", attributes: [.font: bangFont, .foregroundColor: NSColor.systemRed, .baselineOffset: bangBaselineOffset])])
        }
        if showResetCountdown,
           let resetAt = snapshot.fiveHour.nextResetAt,
           let countdown = QuotaFormat.countdownShort(from: now, to: resetAt) {
            segments.append([NSAttributedString(string: "⏱ \(countdown)", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor])])
        }

        let separator = NSAttributedString(string: " · ", attributes: [.font: textFont, .foregroundColor: NSColor.labelColor])
        let result = NSMutableAttributedString()
        for (index, segment) in segments.enumerated() {
            if index > 0 {
                result.append(separator)
            }
            for chunk in segment {
                result.append(chunk)
            }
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
/// and the actions are ordinary styled views: mono metrics where red
/// appears only as problem signals (low quota, fetch failure, waiting
/// tasks), bright inert task rows, real ghost buttons — none of which
/// the old `.menu` style could express (its plain Text rows rendered as
/// disabled gray items).
struct QuotaMenuContent: View {
    private static let log = Logger(subsystem: "dev.zcode-quota", category: "tasks")

    /// ZCode desktop client's bundle identifier (verified:
    /// /Applications/ZCode.app); keys the app-URL resolution in
    /// `zcodeAppURL()`.
    private static let zcodeBundleID = "dev.zcode.app"

    let model: QuotaViewModel
    /// Live settings: the week line's visibility and the completed-task
    /// count. Nils keep the defaults (week shown; 3 completed rows).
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

    /// The tasks block: a quiet uppercase label header, then rows
    /// grouped by status — running work first, then rows that need
    /// attention, then the latest finished-but-unviewed work (the
    /// client's unread dot drives membership: viewing the task in the
    /// ZCode client clears the dot, so viewed completions leave the
    /// group on the next poll — a status panel, not a history log; its
    /// count is settings-driven — default 3, range 0–10, and 0 hides
    /// the group; empty groups hide entirely).
    /// The running and attention groups share today's 8-row activity
    /// budget, split by
    /// `TaskMonitor.activeStatusGroups` — one app-wide definition of
    /// attention (needs_attention status OR a stalled session, the
    /// same precedence the row marker and the menu bar's "!" apply;
    /// statuses derive in `TaskMonitor.merged`, where parents with
    /// active subagents stay listed); other statuses stay invisible.
    /// Rows are informational only — plain text, no click action (the
    /// client's only external open channel opens the workspace, not
    /// the task, behind a trust dialog; launching the app remains the
    /// "Open" button below).
    @ViewBuilder
    private var taskSection: some View {
        Text("ZCode Tasks")
            .font(.caption2.weight(.semibold))
            .textCase(.uppercase)
            .kerning(0.8)
            .foregroundStyle(.tertiary)
        // Merged list, newest-first; no monitor means no tasks at all.
        let tasks = taskMonitor?.tasks ?? []
        // Activity budget as today: running-kind plus needs_attention,
        // capped before the split (the limit counts only active rows).
        let activeTasks = tasks
            .filter { $0.status.isRunningKind || $0.status.requiresAttention }
            .prefix(8)
        // One app-wide definition of attention: needs_attention status OR
        // a stalled session — the same precedence the row marker and the
        // menu bar's "!" apply.
        let statusGroups = TaskMonitor.activeStatusGroups(
            Array(activeTasks),
            stalled: taskMonitor?.stalledTaskIDs ?? []
        )
        // Finished-but-unviewed panel: the client's unread dot
        // (`unread_at`) — viewing the task in the client clears the dot
        // and the row leaves on the next poll. The cap is
        // settings-driven (0 empties the group; taskGroup hides it).
        let completedLimit = settings?.completedTasksLimit ?? 3
        let completedTasks = tasks
            .filter { $0.status == .completed && $0.unreadAt != nil }
            .prefix(completedLimit)
        if taskMonitor?.lastError != nil {
            Text("Tasks unavailable")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else if statusGroups.running.isEmpty && statusGroups.attention.isEmpty && completedTasks.isEmpty {
            Text("No tasks")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                taskGroup("RUNNING", tasks: statusGroups.running)
                taskGroup("NEEDS ATTENTION", tasks: statusGroups.attention)
                taskGroup("COMPLETED", tasks: completedTasks)
            }
        }
    }

    /// One status group: its uppercase label, then the group's rows —
    /// hidden entirely when the group is empty. The label mirrors the
    /// section header's quiet style so the hierarchy reads by position.
    @ViewBuilder
    private func taskGroup(_ label: String, tasks: some RandomAccessCollection<ZcodeTask>) -> some View {
        if !tasks.isEmpty {
            Text(label)
                .font(.caption2.weight(.semibold))
                .textCase(.uppercase)
                .kerning(0.8)
                .foregroundStyle(.tertiary)
            ForEach(tasks) { task in
                taskRow(task)
            }
        }
    }

    /// One row, wired to the monitor's live stall flags and subagent
    /// counts (the nils only apply when the monitor itself is absent).
    private func taskRow(_ task: ZcodeTask) -> some View {
        TaskRow(
            task: task,
            isStalled: taskMonitor?.stalledTaskIDs.contains(task.id) ?? false,
            subagents: taskMonitor?.activeSubagentCount(forParent: task.id) ?? 0,
            now: model.now
        )
    }

    /// The footer: four equal-width actions in one row — uniform small
    /// bordered peers, no accent (the only red anywhere is a signal:
    /// the low-quota percent or a task's "!"). Each Label carries the
    /// infinite frame, not the Button: capsule chrome follows its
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
            .buttonStyle(.bordered)
            .controlSize(.small)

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
                Label("Settings", systemImage: "gearshape")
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
/// both carrying an explicit window label at the same title3 size, each
/// with its reset moment trailing on the same row (time-only for the
/// 5-hour window, which falls later today; date plus time for the
/// weekly one, which ends days away), and each over a thin usage bar:
/// mono-neutral in the default letters mode; in the legacy colored-dots
/// mode the bars take the stored dot colors, with the 5-hour bar going
/// red under 10 percent like the pre-mono label (the rows themselves
/// stay text-only mono in both modes). The block's other colors are
/// signals: the 5-hour percent's red in the under-10-percent zone, and
/// the fetch failure's red line among the details. A hairline ends
/// the metrics, separating them from the metadata cluster below — the
/// detail captions (level, freshness, fetch failure). No countdown is
/// stated in the popover — the live countdown belongs to the menu bar label, gated by
/// `showResetCountdown` there. Renders the pre-snapshot states — the
/// fetch error, or loading/no-data — until the first snapshot lands.
/// The week-line flag comes from the same settings as the menu bar
/// label.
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

    /// The 5-hour row: "5h N% remaining" (red under 10 percent — the
    /// popover's only color, like the menu bar label), and its reset
    /// moment — time-only, since it falls later today — trailing right
    /// in body-size secondary, the same single-segment shape as the
    /// week row. No countdown here: the live countdown is the menu bar
    /// label's, gated by `showResetCountdown` there.
    private func headlineRow(_ snapshot: QuotaSnapshot) -> some View {
        HStack(alignment: .center, spacing: 6) {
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
    /// it from below. The row stays text-only mono in both marker
    /// styles; the bar's tint follows the style, with the red-under-10
    /// bar tint appearing only in colored-dots mode (in letters mode
    /// the percent alone carries the red signal).
    private func fiveHourSection(_ snapshot: QuotaSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            headlineRow(snapshot)
            quotaBar(value: snapshot.remainingFraction, tint: fiveHourBarTint(snapshot))
        }
    }

    /// The weekly window row: the same shape and sizes as the 5-hour row
    /// (title3 metric), with its reset moment — date plus time, since
    /// the window ends days away — trailing right in body-size
    /// secondary. Honors `showWeekInMenuBar`, the same flag the menu
    /// bar label uses.
    @ViewBuilder
    private func weekLine(_ week: QuotaSnapshot.Window) -> some View {
        HStack(alignment: .center, spacing: 6) {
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
    /// the same `showWeekInMenuBar` gate as the row itself. The row
    /// stays text-only mono in both marker styles; the bar's tint
    /// follows the style.
    private func weekSection(_ week: QuotaSnapshot.Window) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            weekLine(week)
            quotaBar(value: weekRemainingFraction(week), tint: weekBarTint)
        }
    }

    /// The 5-hour bar tint: mono neutral in letters mode; in
    /// colored-dots mode the stored dot color, going red under 10
    /// percent like the pre-mono legacy label.
    private func fiveHourBarTint(_ snapshot: QuotaSnapshot) -> Color {
        switch markerStyle {
        case .letters:
            Color.primary.opacity(0.55)
        case .coloredDots:
            snapshot.remainingFraction < 0.1 ? .red : fiveHourDotColor
        }
    }

    /// The weekly bar tint: mono neutral in letters mode, the stored
    /// dot color in colored-dots mode.
    private var weekBarTint: Color {
        switch markerStyle {
        case .letters:
            Color.primary.opacity(0.55)
        case .coloredDots:
            weekDotColor
        }
    }

    /// The thin usage bar under a metric row: a native linear progress
    /// view at its natural height, full content width. The CALLER
    /// resolves the tint by marker style: letters mode passes the mono
    /// neutral (primary at 55% opacity, white on dark, black on light —
    /// neutral even in the low state, the percent's red speaks, the bar
    /// doesn't shout); the legacy colored-dots mode passes the stored
    /// dot color, with the 5-hour bar going red under 10 percent like
    /// the pre-mono label. No height frame, on purpose: a constrained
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

    /// Which marker style the label (and the bars' tint) follows;
    /// letters by default when no settings are injected.
    private var markerStyle: MenuBarMarkerStyle {
        settings?.menuBarMarkerStyle ?? .letters
    }

    /// The 5-hour dot color: the settings hex when one parses, system
    /// blue otherwise — the same resolution the menu bar label applies.
    private var fiveHourDotColor: Color {
        Color(nsColor: settings.flatMap { SettingsStore.color(fromHex: $0.fiveHourDotHex) } ?? .systemBlue)
    }

    /// The weekly dot color: the settings hex when one parses, system
    /// green otherwise — the same resolution the menu bar label applies.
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
/// over the running reading); "▶" marks running-kind work; completed
/// rows — here always finished-but-unviewed work (viewed tasks exit
/// the group by design; the client's unread dot clears on view) —
/// carry a quiet secondary check mark (never green — red stays
/// reserved for attention); "·" is the defensive default for statuses
/// the grouping never passes through. The "+N" segment appears only
/// while subagent sessions are working under the task; their attributed
/// work keeps the parent
/// running (▶) and never stalled meanwhile (see
/// `TaskMonitor.subagentActivityByParent`).
private struct TaskRow: View {
    /// The row's status marker; derived once so the precedence (attention
    /// beats running) lives in exactly one place — the accessibility
    /// label's state word reuses the derived case.
    private enum Marker {
        /// Running-kind work — "▶", secondary, semibold.
        case running
        /// Needs the user (needs_attention or stalled) — "!", red, bold.
        case attention
        /// Finished work the user hasn't viewed yet — check mark,
        /// secondary, quiet.
        case completed
        /// Everything else — "·", secondary.
        case idle

        /// The state in words, for the row's accessibility label.
        var stateWord: String {
            switch self {
            case .running:
                "Running"
            case .attention:
                "Needs attention"
            case .completed:
                "Completed"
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
        } else if task.status == .completed {
            self.marker = .completed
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

    /// The marker glyph: "!" is the only red on a calm screen (a row
    /// needs the user); "▶", the completed check mark and "·" stay
    /// neutral secondary. Hidden from VoiceOver: the glyph's character
    /// name adds noise — the row's accessibility label carries the
    /// state instead.
    private var markerText: some View {
        Group {
            switch marker {
            case .running:
                Text("▶")
                    .foregroundStyle(Color.secondary)
                    .font(.body.weight(.semibold))
            case .attention:
                Text("!")
                    .foregroundStyle(Color.red)
                    .font(.body.weight(.bold))
            case .completed:
                Text("✓")
                    .foregroundStyle(.secondary)
            case .idle:
                Text("·")
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}
