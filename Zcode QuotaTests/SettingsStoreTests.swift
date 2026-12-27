import Foundation
import Testing
@testable import Zcode_Quota

@Suite
struct SettingsStoreTests {
    @Test
    func clampsToSupportedRange() {
        #expect(SettingsStore.clampInterval(Int.min) == 10)
        #expect(SettingsStore.clampInterval(0) == 10)
        #expect(SettingsStore.clampInterval(9) == 10)
        #expect(SettingsStore.clampInterval(10) == 10)
        #expect(SettingsStore.clampInterval(60) == 60)
        #expect(SettingsStore.clampInterval(123) == 123)
        #expect(SettingsStore.clampInterval(3600) == 3600)
        #expect(SettingsStore.clampInterval(3601) == 3600)
        #expect(SettingsStore.clampInterval(1_000_000) == 3600)
        #expect(SettingsStore.clampInterval(Int.max) == 3600)
    }

    @Test
    @MainActor
    func defaultIntervalIsSixtySeconds() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)

        #expect(store.pollIntervalSeconds == 60)
    }

    @Test
    @MainActor
    func settingClampsAndPersistsAcrossInstances() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)

        store.pollIntervalSeconds = 120
        #expect(store.pollIntervalSeconds == 120)

        // Out-of-range values are clamped on set, not rejected.
        store.pollIntervalSeconds = 5
        #expect(store.pollIntervalSeconds == 10)
        store.pollIntervalSeconds = 9999
        #expect(store.pollIntervalSeconds == 3600)

        // A fresh store reading the same suite sees the persisted value.
        let reloaded = SettingsStore(defaults: suite)
        #expect(reloaded.pollIntervalSeconds == 3600)
    }

    @Test
    @MainActor
    func initClampsStoredValue() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(3, forKey: "pollIntervalSeconds")
        #expect(SettingsStore(defaults: suite).pollIntervalSeconds == 10)

        suite.set(7_000, forKey: "pollIntervalSeconds")
        #expect(SettingsStore(defaults: suite).pollIntervalSeconds == 3600)
    }

    // MARK: - New persisted properties

    @Test
    @MainActor
    func newPropertyDefaults() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)

        #expect(store.lowQuotaAlertsEnabled == false)
        #expect(store.lowQuotaThresholdPercent == 20)
        #expect(store.resetAlertsEnabled == false)
        #expect(store.showWeekInMenuBar == true)
        #expect(store.showResetCountdown == true)
        #expect(store.showSessionCount == true)
        #expect(store.fiveHourDotHex == "#0A84FF")
        #expect(store.weekDotHex == "#30D158")
    }

    @Test
    @MainActor
    func thresholdClampsAndPersists() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)

        store.lowQuotaThresholdPercent = 0
        #expect(store.lowQuotaThresholdPercent == 1)
        store.lowQuotaThresholdPercent = 100
        #expect(store.lowQuotaThresholdPercent == 90)
        store.lowQuotaThresholdPercent = 45
        #expect(store.lowQuotaThresholdPercent == 45)

        let reloaded = SettingsStore(defaults: suite)
        #expect(reloaded.lowQuotaThresholdPercent == 45)
    }

    @Test
    @MainActor
    func togglesPersistAcrossInstances() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)
        store.lowQuotaAlertsEnabled = true
        store.resetAlertsEnabled = true
        store.showWeekInMenuBar = false
        store.showResetCountdown = false
        store.showSessionCount = false

        let reloaded = SettingsStore(defaults: suite)
        #expect(reloaded.lowQuotaAlertsEnabled == true)
        #expect(reloaded.resetAlertsEnabled == true)
        #expect(reloaded.showWeekInMenuBar == false)
        #expect(reloaded.showResetCountdown == false)
        #expect(reloaded.showSessionCount == false)
    }

    @Test
    @MainActor
    func dotHexPersistsAndFallsBackToDefaults() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)

        store.fiveHourDotHex = "#123456"
        #expect(store.fiveHourDotHex == "#123456")
        store.weekDotHex = "30d158"
        #expect(store.weekDotHex == "#30D158")

        // Garbage falls back to the defaults.
        store.fiveHourDotHex = "zzz"
        #expect(store.fiveHourDotHex == "#0A84FF")
        store.weekDotHex = "#1234"
        #expect(store.weekDotHex == "#30D158")

        let reloaded = SettingsStore(defaults: suite)
        #expect(reloaded.fiveHourDotHex == "#0A84FF")
        #expect(reloaded.weekDotHex == "#30D158")
    }

    @Test
    func hexColorHelpersRoundTrip() throws {
        #expect(SettingsStore.validHex("#30D158") == "#30D158")
        #expect(SettingsStore.validHex("30d158") == "#30D158")
        #expect(SettingsStore.validHex("  #0a84ff ") == "#0A84FF")
        #expect(SettingsStore.validHex("nope") == nil)
        #expect(SettingsStore.validHex("#12345") == nil)
        #expect(SettingsStore.validHex("#1234567") == nil)

        let green = try #require(SettingsStore.color(fromHex: "#30D158"))
        #expect(SettingsStore.hex(fromColor: green) == "#30D158")
        let blue = try #require(SettingsStore.color(fromHex: "#0A84FF"))
        #expect(SettingsStore.hex(fromColor: blue) == "#0A84FF")
        #expect(SettingsStore.color(fromHex: "zzz") == nil)
    }

    @Test
    @MainActor
    func taskPollIntervalDefaultsClampsAndPersists() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)
        #expect(store.taskPollIntervalSeconds == 3)

        // Clamps 1...600 on set.
        store.taskPollIntervalSeconds = 0
        #expect(store.taskPollIntervalSeconds == 1)
        store.taskPollIntervalSeconds = 10_000
        #expect(store.taskPollIntervalSeconds == 600)
        store.taskPollIntervalSeconds = 5
        #expect(store.taskPollIntervalSeconds == 5)

        let reloaded = SettingsStore(defaults: suite)
        #expect(reloaded.taskPollIntervalSeconds == 5)
    }

    // MARK: - Adaptive quota polling

    @Test
    @MainActor
    func adaptivePollingDefaults() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)
        #expect(store.adaptivePollingEnabled == true)
        #expect(store.fastPollLowThresholdPercent == 25)
        #expect(store.fastPollIntervalSeconds == 30)
    }

    @Test
    @MainActor
    func adaptivePollingClamps() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)

        // Fast interval clamps (10...3600).
        store.fastPollIntervalSeconds = 5
        #expect(store.fastPollIntervalSeconds == 10)
        store.fastPollIntervalSeconds = 4_000
        #expect(store.fastPollIntervalSeconds == 3600)

        // Fast threshold clamps (1...100).
        store.fastPollLowThresholdPercent = 0
        #expect(store.fastPollLowThresholdPercent == 1)
        store.fastPollLowThresholdPercent = 150
        #expect(store.fastPollLowThresholdPercent == 100)
        store.fastPollLowThresholdPercent = 40
        #expect(store.fastPollLowThresholdPercent == 40)
    }

    @Test
    @MainActor
    func adaptivePollingPersistsAcrossInstances() {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let store = SettingsStore(defaults: suite)
        store.adaptivePollingEnabled = false
        store.fastPollLowThresholdPercent = 40
        store.fastPollIntervalSeconds = 20

        let reloaded = SettingsStore(defaults: suite)
        #expect(reloaded.adaptivePollingEnabled == false)
        #expect(reloaded.fastPollLowThresholdPercent == 40)
        #expect(reloaded.fastPollIntervalSeconds == 20)
    }

    // MARK: - Launch at login

    @Test
    @MainActor
    func launchAtLoginToggleAppliesAndRevertsOnFailure() async throws {
        let name = "zcode-quota-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }

        let state = LaunchState()
        let store = SettingsStore(
            defaults: suite,
            launchAtLoginIsEnabled: { state.enabled },
            launchAtLoginApply: { value in
                state.append(value)
                state.enabled = value
            }
        )
        #expect(store.launchAtLoginEnabled == false)

        store.launchAtLoginEnabled = true
        try await waitUntil(timeout: .seconds(1)) {
            store.launchAtLoginEnabled == true && state.applied == [true]
        }

        // A failing apply reverts the flag to the actual system state.
        let failing = SettingsStore(
            defaults: suite,
            launchAtLoginIsEnabled: { state.enabled },
            launchAtLoginApply: { value in
                state.append(value)
                throw LaunchAtLoginError.failed("boom")
            }
        )
        #expect(failing.launchAtLoginEnabled == true)

        failing.launchAtLoginEnabled = false
        try await waitUntil(timeout: .seconds(1)) { state.applied.count == 2 }
        #expect(failing.launchAtLoginEnabled == true) // reverted to actual state
    }
}

/// Mutable launch state shared with the injected settings closures.
///
/// `@unchecked Sendable` is justified: all mutable state is guarded by `lock`.
private nonisolated final class LaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var _enabled = false
    private var _applied: [Bool] = []

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }

    var applied: [Bool] {
        lock.withLock { _applied }
    }

    func append(_ value: Bool) {
        lock.withLock { _applied.append(value) }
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
