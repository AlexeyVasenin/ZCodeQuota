import Foundation
import Testing
@testable import Zcode_Quota

@Suite
struct QuotaViewModelTests {
    @Test
    @MainActor
    func refreshStoresSnapshotAndClearsError() async throws {
        let snapshot = QuotaSnapshot(
            fiveHour: QuotaSnapshot.Window(
                used: 450, total: 1000, remaining: 550, usedPercent: 45,
                nextResetAt: Date(timeIntervalSince1970: 1_795_821_952.789)
            ),
            week: QuotaSnapshot.Window(
                used: 540, total: 1000, remaining: 460, usedPercent: 54,
                nextResetAt: nil
            ),
            level: "pro"
        )
        let model = QuotaViewModel(service: MockQuotaService(snapshot: snapshot))

        await model.refresh()

        #expect(model.snapshot == snapshot)
        #expect(model.error == nil)
        #expect(model.lastUpdated != nil)
        #expect(!model.isFetching)
    }

    @Test
    @MainActor
    func refreshSurfacesCredentialErrors() async throws {
        let model = QuotaViewModel(
            service: MockQuotaService(failure: .credentialsFileMissing(path: "/tmp/missing.json"))
        )

        await model.refresh()

        #expect(model.snapshot == nil)
        #expect(model.error == .credentialsFileMissing(path: "/tmp/missing.json"))
        #expect(model.error?.isCredentialIssue == true)
    }

    @Test
    @MainActor
    func transientFailureKeepsLastSnapshot() async throws {
        let snapshot = QuotaSnapshot(
            fiveHour: QuotaSnapshot.Window(
                used: 100, total: 1000, remaining: 900, usedPercent: 10, nextResetAt: nil
            ),
            week: nil,
            level: nil
        )
        let model = QuotaViewModel(service: ScriptedQuotaService([
            .success(snapshot),
            .failure(QuotaError.network("offline")),
        ]))

        await model.refresh()
        #expect(model.snapshot == snapshot)
        #expect(model.error == nil)

        await model.refresh()
        // The stale snapshot is kept so the label still shows a percentage.
        #expect(model.snapshot == snapshot)
        #expect(model.error == .network("offline"))
    }

    // The polling-loop tests below use the injected short poll interval to
    // stay fast and deterministic; production keeps the 60 s default.

    @Test
    @MainActor
    func startFetchesImmediately() async throws {
        let snapshot = QuotaSnapshot(
            fiveHour: QuotaSnapshot.Window(
                used: 1, total: 4, remaining: 3, usedPercent: 25, nextResetAt: nil
            ),
            week: nil,
            level: nil
        )
        let service = ScriptedQuotaService([.success(snapshot)])
        let model = QuotaViewModel(service: service, pollInterval: .seconds(60))

        model.start()
        try await waitUntil { service.fetchCount == 1 }

        #expect(model.snapshot == snapshot)
        model.stop()
    }

    @Test
    @MainActor
    func startIsIdempotent() async throws {
        let service = BlockingQuotaService()
        let model = QuotaViewModel(service: service, pollInterval: .milliseconds(50))

        model.start()
        try await waitUntil { service.fetchCount == 1 }
        // A second call must not spawn a second loop (or a second fetch).
        model.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(service.fetchCount == 1)

        service.openGate()
        model.stop()
    }

    @Test
    @MainActor
    func stopCancelsPolling() async throws {
        let service = BlockingQuotaService()
        service.openGate()
        let model = QuotaViewModel(service: service, pollInterval: .milliseconds(50))

        model.start()
        try await waitUntil { service.fetchCount >= 2 }
        let fetchesAtStop = service.fetchCount
        model.stop()
        try await Task.sleep(for: .milliseconds(250))
        // At most one fetch may already have been in flight when stop() landed;
        // without cancellation ~5 more would have run in that window.
        #expect(service.fetchCount - fetchesAtStop <= 1)
    }

    @Test
    @MainActor
    func refreshCoalescesWhileFetching() async throws {
        let service = BlockingQuotaService()
        let model = QuotaViewModel(service: service, pollInterval: .seconds(60))

        model.start()
        try await waitUntil { service.fetchCount == 1 }
        #expect(model.isFetching)

        // Coalesced: returns without starting a second fetch.
        await model.refresh()
        #expect(service.fetchCount == 1)

        service.openGate()
        try await waitUntil { !model.isFetching }
        #expect(service.fetchCount == 1)
        model.stop()
    }

    // MARK: - Adaptive polling

    /// Shorthand for the full adaptive signature with classic defaults.
    private func adaptive(
        configured: Int,
        enabled: Bool = true,
        fastLow: Int = 25,
        fast: Int = 30,
        percent: Int?,
        untilReset: TimeInterval? = nil
    ) -> Int {
        QuotaViewModel.adaptiveInterval(
            configuredSeconds: configured,
            adaptiveEnabled: enabled,
            fastLowThresholdPercent: fastLow,
            fastIntervalSeconds: fast,
            percentRemaining: percent,
            secondsUntilReset: untilReset
        )
    }

    @Test
    func adaptiveIntervalMatrix() {
        // No snapshot yet → configured (even with reset pressure pending).
        #expect(adaptive(configured: 60, percent: nil) == 60)
        #expect(adaptive(configured: 3600, percent: nil, untilReset: 500) == 3600)
        #expect(adaptive(configured: 60, percent: nil, untilReset: -3) == 60)

        // Low quota (at/below the fast threshold) → the fast interval.
        #expect(adaptive(configured: 60, percent: 25) == 30)
        #expect(adaptive(configured: 30, percent: 20) == 30)
        #expect(adaptive(configured: 10, percent: 5) == 30)

        // Above the fast threshold → the configured interval (smart rules
        // only ever accelerate; 26…100 all map to configured).
        #expect(adaptive(configured: 60, percent: 26) == 60)
        #expect(adaptive(configured: 90, percent: 26) == 90)
        #expect(adaptive(configured: 60, percent: 100) == 60)
        #expect(adaptive(configured: 300, percent: 100) == 300)

        // Reset moment passed → 15 (percent in the middle band).
        #expect(adaptive(configured: 60, percent: 50, untilReset: -3) == 15)
        #expect(adaptive(configured: 60, percent: 50, untilReset: 0) == 15)

        // Reset within two minutes → the fast interval.
        #expect(adaptive(configured: 60, percent: 50, untilReset: 120) == 30)
        #expect(adaptive(configured: 10, percent: 50, untilReset: 60) == 30)

        // Otherwise → configured.
        #expect(adaptive(configured: 60, percent: 50, untilReset: 500) == 60)
        #expect(adaptive(configured: 60, percent: 50) == 60)

        // The low-quota rule wins over the reset rules (first match).
        #expect(adaptive(configured: 60, percent: 25, untilReset: -5) == 30)

        // Nonsensical configured values clamp to 10...3600.
        #expect(adaptive(configured: 5, percent: nil) == 10)
        #expect(adaptive(configured: 5000, percent: nil) == 3600)
    }

    @Test
    func adaptiveIntervalDisabledUsesConfiguredAlways() {
        #expect(adaptive(configured: 60, enabled: false, percent: nil) == 60)
        #expect(adaptive(configured: 60, enabled: false, percent: 100) == 60)
        #expect(adaptive(configured: 60, enabled: false, percent: 5) == 60)
        #expect(adaptive(configured: 60, enabled: false, percent: 50, untilReset: -3) == 60)
        #expect(adaptive(configured: 120, enabled: false, percent: 50, untilReset: 60) == 120)
    }

    @Test
    func adaptiveIntervalHonorsCustomParameters() {
        // Custom fast threshold: 30 % is now "low".
        #expect(adaptive(configured: 60, fastLow: 40, percent: 30) == 30)
        #expect(adaptive(configured: 60, fastLow: 40, fast: 20, percent: 30) == 20)
        // Just above the fast threshold → configured.
        #expect(adaptive(configured: 60, fastLow: 40, percent: 41) == 60)

        // Reset catch-up stays fixed at 15 s even with custom values.
        #expect(adaptive(configured: 60, fastLow: 40, fast: 20, percent: 50, untilReset: -1) == 15)
        // Near-reset uses the custom fast interval.
        #expect(adaptive(configured: 60, fast: 20, percent: 50, untilReset: 100) == 20)

        // Custom fast interval clamps to 10...3600.
        #expect(adaptive(configured: 60, fast: 5, percent: 5) == 10)
        #expect(adaptive(configured: 60, fast: 9999, percent: 5) == 3600)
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

private nonisolated final class MockQuotaService: QuotaService {
    private let snapshot: QuotaSnapshot?
    private let failure: QuotaError?

    init(snapshot: QuotaSnapshot? = nil, failure: QuotaError? = nil) {
        self.snapshot = snapshot
        self.failure = failure
    }

    func fetchQuota() async throws -> QuotaSnapshot {
        if let failure {
            throw failure
        }
        guard let snapshot else {
            throw QuotaError.malformedResponse("mock has no snapshot configured")
        }
        return snapshot
    }
}

/// Serves a scripted sequence of results, one per fetch.
///
/// `@unchecked Sendable` is justified: the only mutable state is the result
/// queue and counter, and every access is serialized through `lock`.
private nonisolated final class ScriptedQuotaService: QuotaService, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<QuotaSnapshot, QuotaError>]
    private var _fetchCount = 0

    init(_ results: [Result<QuotaSnapshot, QuotaError>]) {
        self.results = results
    }

    var fetchCount: Int {
        lock.withLock { _fetchCount }
    }

    func fetchQuota() async throws -> QuotaSnapshot {
        try lock.withLock {
            _fetchCount += 1
            guard !results.isEmpty else {
                throw QuotaError.malformedResponse("no more scripted results")
            }
            return try results.removeFirst().get()
        }
    }
}

/// Completes each fetch only once its gate is opened, keeping one fetch
/// observably in flight.
///
/// `@unchecked Sendable` is justified: the only mutable state is guarded by
/// `lock`.
private nonisolated final class BlockingQuotaService: QuotaService, @unchecked Sendable {
    private let lock = NSLock()
    private var _fetchCount = 0
    private var gateOpen = false
    private let snapshot = QuotaSnapshot(
        fiveHour: QuotaSnapshot.Window(
            used: 0, total: 10, remaining: 10, usedPercent: 0, nextResetAt: nil
        ),
        week: nil,
        level: nil
    )

    var fetchCount: Int {
        lock.withLock { _fetchCount }
    }

    func openGate() {
        lock.withLock { gateOpen = true }
    }

    func fetchQuota() async throws -> QuotaSnapshot {
        lock.withLock { _fetchCount += 1 }
        while !lock.withLock({ gateOpen }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return snapshot
    }
}
