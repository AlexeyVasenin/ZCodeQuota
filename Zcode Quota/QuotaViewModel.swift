import Foundation
import Observation
import os

/// Owns the quota state for the menu bar UI.
///
/// `start()` begins polling: one fetch immediately, then one every
/// `currentPollInterval()` until `stop()`. `refresh()` performs one immediate
/// fetch on demand: while a fetch is already in flight it returns without
/// starting another (overlapping refreshes are coalesced rather than queued)
/// and it does not disturb the polling cadence.
///
/// The last successful snapshot is kept across transient failures so the menu
/// bar keeps showing the last known percentage; the menu lists the failure
/// alongside it. Until the first success the label shows a neutral
/// placeholder. `now` ticks every 30 seconds while polling so countdowns stay
/// fresh between fetches.
@MainActor @Observable
final class QuotaViewModel {
    private static let log = Logger(subsystem: "dev.zcode-quota", category: "poll")

    private(set) var snapshot: QuotaSnapshot?
    private(set) var error: QuotaError?
    private(set) var isFetching = false
    private(set) var lastUpdated: Date?
    /// Wall clock used for countdown rendering; ticks every 30 s while polling.
    private(set) var now = Date()

    private let service: any QuotaService
    private let pollInterval: Duration
    private let livePollInterval: (@MainActor () -> Duration)?
    private let settings: SettingsStore?
    private var pollTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?

    /// - Parameters:
    ///   - settings: live settings (adaptive polling, alerts); nil keeps the
    ///     legacy fixed-interval behavior.
    ///   - service: where quota snapshots come from.
    ///   - pollInterval: fallback sleep between fetches.
    ///   - livePollInterval: legacy live-interval hook (used only when
    ///     `settings` is nil).
    init(
        settings: SettingsStore? = nil,
        service: any QuotaService = ZaiQuotaService(),
        pollInterval: Duration = .seconds(60),
        livePollInterval: (@MainActor () -> Duration)? = nil
    ) {
        self.settings = settings
        self.service = service
        self.pollInterval = pollInterval
        self.livePollInterval = livePollInterval
    }

    /// Starts polling (and the countdown ticker). Safe to call repeatedly;
    /// only the first call has an effect.
    func start() {
        startTicking()
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.performFetch()
                do {
                    try await Task.sleep(for: self.currentPollInterval())
                } catch {
                    break // Task cancelled while sleeping.
                }
            }
        }
    }

    /// Stops polling and ticking. Any in-flight fetch finishes but its result
    /// is still stored.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        tickTask?.cancel()
        tickTask = nil
    }

    /// Fetches once, immediately (the menu's Refresh Now action).
    func refresh() async {
        await performFetch()
    }

    /// 30-second wall-clock tick so countdown labels stay fresh.
    private func startTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.now = Date()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    break
                }
            }
        }
    }

    private func performFetch() async {
        guard !isFetching else { return }
        isFetching = true
        defer { isFetching = false }
        do {
            let result = try await service.fetchQuota()
            // Evaluate alerts against the PREVIOUS snapshot before storing.
            if let settings {
                let alerts = QuotaAlerts.evaluate(
                    previous: snapshot,
                    current: result,
                    thresholdPercent: settings.lowQuotaThresholdPercent,
                    lowEnabled: settings.lowQuotaAlertsEnabled,
                    resetEnabled: settings.resetAlertsEnabled
                )
                for alert in alerts {
                    Task { await QuotaNotifier.post(alert) }
                }
            }
            snapshot = result
            error = nil
            lastUpdated = Date()
        } catch let quotaError as QuotaError {
            error = quotaError
        } catch let unexpected {
            error = QuotaError.network(unexpected.localizedDescription)
        }
    }

    // MARK: - Poll interval

    /// The adaptive inputs (percent remaining and seconds until the 5-hour
    /// reset), shared by the poll loop's debug log and the menu's
    /// "Next poll" line.
    private var adaptiveInputs: (percent: Int?, untilReset: TimeInterval?) {
        var untilReset: TimeInterval?
        if let resetAt = snapshot?.fiveHour.nextResetAt {
            untilReset = resetAt.timeIntervalSince(now)
        }
        return (snapshot?.percentRemaining, untilReset)
    }

    /// The interval the next cycle will sleep, in whole seconds. Computed
    /// (not stored): reflects the live snapshot, `now`, and settings.
    var nextPollIntervalSeconds: Int {
        guard let settings else {
            let duration = livePollInterval?() ?? pollInterval
            return Int(duration.components.seconds)
        }
        let inputs = adaptiveInputs
        return Self.adaptiveInterval(
            configuredSeconds: settings.pollIntervalSeconds,
            adaptiveEnabled: settings.adaptivePollingEnabled,
            fastLowThresholdPercent: settings.fastPollLowThresholdPercent,
            fastIntervalSeconds: settings.fastPollIntervalSeconds,
            percentRemaining: inputs.percent,
            secondsUntilReset: inputs.untilReset
        )
    }

    /// The sleep to use for the current cycle: the adaptive computation from
    /// settings when available, otherwise the legacy chain
    /// (`livePollInterval` then the fixed `pollInterval`). Logs the chosen
    /// value and the inputs that drove it once per cycle.
    private func currentPollInterval() -> Duration {
        if let settings {
            let inputs = adaptiveInputs
            let seconds = Self.adaptiveInterval(
                configuredSeconds: settings.pollIntervalSeconds,
                adaptiveEnabled: settings.adaptivePollingEnabled,
                fastLowThresholdPercent: settings.fastPollLowThresholdPercent,
                fastIntervalSeconds: settings.fastPollIntervalSeconds,
                percentRemaining: inputs.percent,
                secondsUntilReset: inputs.untilReset
            )
            let percentText = inputs.percent.map { String($0) } ?? "nil"
            let untilResetText = inputs.untilReset.map { String($0) } ?? "nil"
            Self.log.debug(
                "next poll in \(seconds, privacy: .public)s (percent=\(percentText, privacy: .public), untilReset=\(untilResetText, privacy: .public))"
            )
            return Duration.seconds(Double(seconds))
        }
        return livePollInterval?() ?? pollInterval
    }

    /// Adaptive poll interval in seconds, clamped to 10...3600.
    ///
    /// Rules, first match wins (only when `adaptiveEnabled`):
    /// - no snapshot yet → configured;
    /// - percent <= fastLowThresholdPercent (low quota) → fastIntervalSeconds;
    /// - reset moment passed (<= 0) → 15, to catch the fresh window fast;
    /// - reset within two minutes → fastIntervalSeconds;
    /// - otherwise (including anything above the fast threshold) → the
    ///   configured interval — smart rules only ever accelerate.
    ///
    /// When `adaptiveEnabled` is false → configured, always.
    static func adaptiveInterval(
        configuredSeconds: Int,
        adaptiveEnabled: Bool = true,
        fastLowThresholdPercent: Int = 25,
        fastIntervalSeconds: Int = 30,
        percentRemaining: Int?,
        secondsUntilReset: TimeInterval?
    ) -> Int {
        func clamped(_ seconds: Int) -> Int {
            min(max(seconds, 10), 3600)
        }

        guard adaptiveEnabled else {
            return clamped(configuredSeconds)
        }
        guard let percent = percentRemaining else {
            return clamped(configuredSeconds)
        }
        if percent <= fastLowThresholdPercent {
            return clamped(fastIntervalSeconds)
        }
        if let untilReset = secondsUntilReset, untilReset <= 0 {
            return 15
        }
        if let untilReset = secondsUntilReset, untilReset <= 120 {
            return clamped(fastIntervalSeconds)
        }
        return clamped(configuredSeconds)
    }
}
