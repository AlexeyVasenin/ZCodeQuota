import Sparkle
import SwiftUI

/// Bridges Sparkle's KVO-compliant `SPUUpdater` state into SwiftUI
/// observation. `SPUUpdater` is an Objective-C, MainActor-imported object:
/// a plain SwiftUI binding would show stale values once Sparkle flips state
/// on its own (a scheduled check session starting or ending while the
/// Settings window sits open). KVO handlers extract the new value (the
/// nonisolated `NSKeyValueObservedChange` — the observed object itself is
/// never touched, honoring the updater's MainActor import isolation) and
/// enqueue a main-actor task that rewrites these `@Observable` properties,
/// re-rendering the Updates section.
///
/// This object is owned by the App for its whole lifetime (like the stores
/// and monitors), so the KVO tokens' handlers capture `self` STRONGLY on
/// purpose: weak closure captures are mutable boxes, which concurrency
/// checking rejects in `@Sendable` handlers, and the token → handler →
/// self arc never needs breaking anyway.
///
/// `@unchecked Sendable` is a narrow, deliberate exception: Foundation's
/// KVO change handlers and the enqueued tasks are `@Sendable`, so the
/// captured `self` must be Sendable. Every stored property stays
/// main-actor-confined — handlers only read the change value and enqueue,
/// and all writes run inside the main-actor task.
@MainActor @Observable
final class UpdaterState: @unchecked Sendable {
    /// Whether the user may start a check right now (false while the feed or
    /// an update is downloading); KVO-synced from `canCheckForUpdates`.
    private(set) var canCheckForUpdates: Bool
    /// Whether scheduled checks are on. Sparkle persists this itself (seeded
    /// by the `SUEnableAutomaticChecks` plist value), so no UserDefaults
    /// duplication here; KVO-synced.
    private(set) var automaticallyChecksForUpdates: Bool

    @ObservationIgnored private let updater: SPUUpdater
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init(updater: SPUUpdater) {
        self.updater = updater
        canCheckForUpdates = updater.canCheckForUpdates
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        // Attached in a separate step (not inline in init): a closure may
        // not capture self until every stored property is initialized.
        startObserving()
    }

    /// Attaches the KVO observations (called once, from init).
    private func startObserving() {
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { _, change in
                guard let value = change.newValue else { return }
                Task { @MainActor in self.canCheckForUpdates = value }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { _, change in
                guard let value = change.newValue else { return }
                Task { @MainActor in self.automaticallyChecksForUpdates = value }
            },
        ]
    }

    /// User toggled scheduled checks; Sparkle persists the value and fires
    /// KVO back, which re-syncs `automaticallyChecksForUpdates`.
    func setAutomaticallyChecks(_ enabled: Bool) {
        updater.automaticallyChecksForUpdates = enabled
    }

    /// User-initiated check; Sparkle presents its own progress window and
    /// asks before installing. A no-op while a session is in progress (the
    /// button is disabled then via `canCheckForUpdates`).
    func startUserInitiatedCheck() {
        updater.checkForUpdates()
    }
}

/// Settings form: menu bar contents, polling (quota + task), adaptive quota
/// polling, notifications, task list, updates (Sparkle), startup, about.
///
/// Text fields edit local drafts and commit on submit/leave so partial input
/// is never clamped mid-typing; the color pickers (visible in colored-dots
/// mode) commit on change (the store setter just persists a hex string).
struct SettingsView: View {
    @Bindable var store: SettingsStore
    /// App-lifetime Sparkle state (owned by `ZcodeQuotaApp`), not per-window
    /// @State — see `UpdaterState` for why it must outlive this view.
    private let updaterState: UpdaterState
    @State private var draft: String
    @State private var taskIntervalDraft: String
    @State private var thresholdDraft: String
    @State private var fastThresholdDraft: String
    @State private var fastIntervalDraft: String
    @State private var completedLimitDraft: String
    @State private var fiveHourColor: Color
    @State private var weekColor: Color

    init(store: SettingsStore, updater: UpdaterState) {
        self.store = store
        self.updaterState = updater
        _draft = State(initialValue: String(store.pollIntervalSeconds))
        _taskIntervalDraft = State(initialValue: String(store.taskPollIntervalSeconds))
        _thresholdDraft = State(initialValue: String(store.lowQuotaThresholdPercent))
        _fastThresholdDraft = State(initialValue: String(store.fastPollLowThresholdPercent))
        _fastIntervalDraft = State(initialValue: String(store.fastPollIntervalSeconds))
        _completedLimitDraft = State(initialValue: String(store.completedTasksLimit))
        _fiveHourColor = State(
            initialValue: SettingsStore.color(fromHex: store.fiveHourDotHex).map { Color(nsColor: $0) } ?? .blue
        )
        _weekColor = State(
            initialValue: SettingsStore.color(fromHex: store.weekDotHex).map { Color(nsColor: $0) } ?? .green
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: $store.launchAtLoginEnabled)
            } header: {
                Text("Startup")
            }

            Section {
                Picker("Quota markers", selection: $store.menuBarMarkerStyle) {
                    ForEach(MenuBarMarkerStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("Show weekly quota", isOn: $store.showWeekInMenuBar)
                Toggle("Show 5-hour reset countdown", isOn: $store.showResetCountdown)
                Toggle("Show active session count", isOn: $store.showSessionCount)
                if store.menuBarMarkerStyle == .coloredDots {
                    ColorPicker("5-hour dot color", selection: $fiveHourColor)
                        .onChange(of: fiveHourColor) { _, newValue in
                            store.fiveHourDotHex = SettingsStore.hex(fromColor: NSColor(newValue))
                        }
                    ColorPicker("Week dot color", selection: $weekColor)
                        .onChange(of: weekColor) { _, newValue in
                            store.weekDotHex = SettingsStore.hex(fromColor: NSColor(newValue))
                        }
                }
                TextField("Completed tasks to show", text: $completedLimitDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitCompletedLimit)
                    .onDisappear(perform: commitCompletedLimit)
            } header: {
                Text("Menu bar")
            } footer: {
                Text("The counter next to ▸ shows running tasks plus active subagents; hiding it keeps the ▸ indicator itself visible. The completed group shows finished tasks you haven't viewed yet in the ZCode client; 0 hides the group. Range: 0–10.")
            }

            Section {
                TextField("Quota poll interval (seconds)", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commit)
                    .onDisappear(perform: commit)
                TextField("Task status refresh interval (seconds)", text: $taskIntervalDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitTaskInterval)
                    .onDisappear(perform: commitTaskInterval)
            } header: {
                Text("Polling")
            } footer: {
                Text("Quota poll: 10–3600 seconds; changes apply on the next cycle. Task status: how often the local ZCode task list and session log are re-read (1–600 seconds) — a local read, safe to keep small.")
            }

            Section {
                Toggle("Enabled", isOn: $store.adaptivePollingEnabled)
                if store.adaptivePollingEnabled {
                    TextField("Fast-poll threshold (%)", text: $fastThresholdDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(commitFastThreshold)
                        .onDisappear(perform: commitFastThreshold)
                    TextField("Fast interval (seconds)", text: $fastIntervalDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(commitFastInterval)
                        .onDisappear(perform: commitFastInterval)
                }
            } header: {
                Text("Adaptive quota polling")
            } footer: {
                Text("When enabled: at or below the fast threshold, or within 2 minutes before a quota reset, the fast interval applies; right after a reset passes, a fixed 15-second poll runs until the next fetch. Otherwise the configured quota interval is used. When disabled, the configured interval is always used.")
            }

            Section {
                Toggle("Alert when 5-hour quota is low", isOn: lowQuotaBinding)
                TextField("Low-quota threshold (%)", text: $thresholdDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitThreshold)
                    .onDisappear(perform: commitThreshold)
                Toggle("Alert on 5-hour reset", isOn: $store.resetAlertsEnabled)
            } header: {
                Text("Notifications")
            } footer: {
                Text("Low-quota alerts fire once when the remaining percent drops below the threshold; reset alerts fire when the 5-hour window refreshes. Threshold range: 1–90.")
            }

            Section {
                Toggle("Automatically check for updates", isOn: Binding(
                    get: { updaterState.automaticallyChecksForUpdates },
                    set: { updaterState.setAutomaticallyChecks($0) }
                ))
                Button("Check for Updates Now") {
                    updaterState.startUserInitiatedCheck()
                }
                .disabled(!updaterState.canCheckForUpdates)
            } header: {
                Text("Updates")
            } footer: {
                Text("Checks the appcast on GitHub Releases once a day, or on demand here. Each update is verified against the EdDSA public key built into the app and is installed only after you confirm.")
            }

            Section {
                HStack {
                    Text("Version")
                    Spacer()
                    Text(versionText)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        // Selectable, so the version can be copied for
                        // bug reports.
                        .textSelection(.enabled)
                }
            } header: {
                Text("About")
            } footer: {
                Text("Updates arrive automatically via GitHub Releases; see the Updates section above.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .padding()
    }

    /// The app's version from the built bundle: short version plus build
    /// number, e.g. "1.0.1 (202612290617)". Missing or empty keys are
    /// skipped defensively; when neither exists the text is just "–".
    private var versionText: String {
        func bundleValue(_ key: String) -> String? {
            guard let text = Bundle.main.infoDictionary?[key] as? String, !text.isEmpty else {
                return nil
            }
            return text
        }
        let version = bundleValue("CFBundleShortVersionString")
        let build = bundleValue("CFBundleVersion")
        // The getter has preceding statements, so the switch expression
        // needs an explicit return (implicit return is single-statement only).
        return switch (version, build) {
        case let (short?, build?): "\(short) (\(build))"
        case let (short?, nil): short
        case let (nil, build?): build
        case (nil, nil): "–"
        }
    }

    /// Enabling low-quota alerts asks for notification permission first; the
    /// toggle reverts when authorization is denied.
    private var lowQuotaBinding: Binding<Bool> {
        Binding(
            get: { store.lowQuotaAlertsEnabled },
            set: { enabled in
                guard enabled else {
                    store.lowQuotaAlertsEnabled = false
                    return
                }
                Task { @MainActor in
                    let granted = await QuotaNotifier.requestAuthorizationIfNeeded()
                    store.lowQuotaAlertsEnabled = granted
                }
            }
        )
    }

    private func commit() {
        if let seconds = Int(draft.trimmingCharacters(in: .whitespaces)) {
            store.pollIntervalSeconds = seconds
        }
        draft = String(store.pollIntervalSeconds)
    }

    private func commitTaskInterval() {
        if let seconds = Int(taskIntervalDraft.trimmingCharacters(in: .whitespaces)) {
            store.taskPollIntervalSeconds = seconds
        }
        taskIntervalDraft = String(store.taskPollIntervalSeconds)
    }

    private func commitThreshold() {
        if let percent = Int(thresholdDraft.trimmingCharacters(in: .whitespaces)) {
            store.lowQuotaThresholdPercent = percent
        }
        thresholdDraft = String(store.lowQuotaThresholdPercent)
    }

    private func commitFastThreshold() {
        if let percent = Int(fastThresholdDraft.trimmingCharacters(in: .whitespaces)) {
            store.fastPollLowThresholdPercent = percent
        }
        fastThresholdDraft = String(store.fastPollLowThresholdPercent)
    }

    private func commitFastInterval() {
        if let seconds = Int(fastIntervalDraft.trimmingCharacters(in: .whitespaces)) {
            store.fastPollIntervalSeconds = seconds
        }
        fastIntervalDraft = String(store.fastPollIntervalSeconds)
    }

    private func commitCompletedLimit() {
        if let limit = Int(completedLimitDraft.trimmingCharacters(in: .whitespaces)) {
            store.completedTasksLimit = limit
        }
        completedLimitDraft = String(store.completedTasksLimit)
    }
}
