import SwiftUI

/// Settings form: menu bar contents, polling (quota + task), adaptive quota
/// polling, notifications, startup.
///
/// Text fields edit local drafts and commit on submit/leave so partial input
/// is never clamped mid-typing; the color pickers (visible in colored-dots
/// mode) commit on change (the store setter just persists a hex string).
struct SettingsView: View {
    @Bindable var store: SettingsStore
    @State private var draft: String
    @State private var taskIntervalDraft: String
    @State private var thresholdDraft: String
    @State private var fastThresholdDraft: String
    @State private var fastIntervalDraft: String
    @State private var fiveHourColor: Color
    @State private var weekColor: Color

    init(store: SettingsStore) {
        self.store = store
        _draft = State(initialValue: String(store.pollIntervalSeconds))
        _taskIntervalDraft = State(initialValue: String(store.taskPollIntervalSeconds))
        _thresholdDraft = State(initialValue: String(store.lowQuotaThresholdPercent))
        _fastThresholdDraft = State(initialValue: String(store.fastPollLowThresholdPercent))
        _fastIntervalDraft = State(initialValue: String(store.fastPollIntervalSeconds))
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
            } header: {
                Text("Menu bar")
            } footer: {
                Text("The counter next to ▸ shows running tasks plus active subagents; hiding it keeps the ▸ indicator itself visible.")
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
                Toggle("Launch at login", isOn: $store.launchAtLoginEnabled)
            } header: {
                Text("Startup")
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .padding()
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
}
