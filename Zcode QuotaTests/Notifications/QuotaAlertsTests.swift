import Foundation
import Testing
@testable import Zcode_Quota

@Suite
struct QuotaAlertsTests {
    private static func snapshot(usedPercent: Int, total: Int = 1000) -> QuotaSnapshot {
        // Derive remaining credits from the used percent so the fixture is
        // self-consistent (remaining == total - used, matching usedPercent).
        let remaining = total * (100 - usedPercent) / 100
        return QuotaSnapshot(
            fiveHour: QuotaSnapshot.Window(
                used: total - remaining,
                total: total,
                remaining: remaining,
                usedPercent: usedPercent,
                nextResetAt: Date(timeIntervalSince1970: 1_795_821_952.789)
            ),
            week: nil,
            level: nil
        )
    }

    @Test
    func noAlertsWithoutPreviousSnapshot() {
        let alerts = QuotaAlerts.evaluate(
            previous: nil,
            current: Self.snapshot(usedPercent: 5),
            thresholdPercent: 20,
            lowEnabled: true,
            resetEnabled: true
        )
        #expect(alerts.isEmpty)
    }

    @Test
    func downwardCrossingFires() {
        // Remaining percent falls 25 → 15, crossing the 20 threshold.
        let alerts = QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 75),
            current: Self.snapshot(usedPercent: 85),
            thresholdPercent: 20,
            lowEnabled: true,
            resetEnabled: true
        )
        #expect(alerts == [.lowQuota(percent: 15)])
    }

    @Test
    func thresholdBoundaryEqualityFires() {
        // previous == threshold, current == threshold - 1 → fires.
        let alerts = QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 80),
            current: Self.snapshot(usedPercent: 81),
            thresholdPercent: 20,
            lowEnabled: true,
            resetEnabled: false
        )
        #expect(alerts == [.lowQuota(percent: 19)])
    }

    @Test
    func belowThresholdDoesNotRepeat() {
        // Remaining stays below the threshold (15% → 10%): no repeat.
        let alerts = QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 85),
            current: Self.snapshot(usedPercent: 90),
            thresholdPercent: 20,
            lowEnabled: true,
            resetEnabled: false
        )
        #expect(alerts.isEmpty)
    }

    @Test
    func reArmsAfterRecovery() {
        func evaluate(previous: Int, current: Int) -> [QuotaAlert] {
            QuotaAlerts.evaluate(
                previous: Self.snapshot(usedPercent: previous),
                current: Self.snapshot(usedPercent: current),
                thresholdPercent: 20,
                lowEnabled: true,
                resetEnabled: false
            )
        }
        // Crossing down fires…
        #expect(evaluate(previous: 75, current: 85) == [.lowQuota(percent: 15)])
        // …staying below does not…
        #expect(evaluate(previous: 85, current: 90).isEmpty)
        // …recovery does not alert…
        #expect(evaluate(previous: 90, current: 40).isEmpty)
        // …and a subsequent crossing fires again.
        #expect(evaluate(previous: 60, current: 81) == [.lowQuota(percent: 19)])
    }

    @Test
    func windowChangeAloneDoesNotFireBelowThreshold() {
        // Even with a fresh window (remaining up), a stateless evaluation
        // only fires on a downward crossing through the threshold.
        let alerts = QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 85),
            current: Self.snapshot(usedPercent: 82),
            thresholdPercent: 20,
            lowEnabled: true,
            resetEnabled: false
        )
        #expect(alerts.isEmpty)
    }

    @Test
    func resetAlertFiresOnWindowRefresh() {
        let alerts = QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 90),
            current: Self.snapshot(usedPercent: 2),
            thresholdPercent: 20,
            lowEnabled: false,
            resetEnabled: true
        )
        #expect(alerts == [.quotaReset])
    }

    @Test
    func resetAlertRequiresJumpToAtLeast95() {
        // 50% remaining is below 95 → no reset alert.
        #expect(QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 20),
            current: Self.snapshot(usedPercent: 50),
            thresholdPercent: 20,
            lowEnabled: false,
            resetEnabled: true
        ).isEmpty)
        // previous at exactly 95 remaining is not "below 95" → no alert.
        #expect(QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 5),
            current: Self.snapshot(usedPercent: 0),
            thresholdPercent: 20,
            lowEnabled: false,
            resetEnabled: true
        ).isEmpty)
    }

    @Test
    func disabledTogglesProduceNoAlerts() {
        #expect(QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 75),
            current: Self.snapshot(usedPercent: 15),
            thresholdPercent: 20,
            lowEnabled: false,
            resetEnabled: true
        ).isEmpty)
        #expect(QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 90),
            current: Self.snapshot(usedPercent: 2),
            thresholdPercent: 20,
            lowEnabled: true,
            resetEnabled: false
        ).isEmpty)
    }

    @Test
    func thresholdBelowOneDisablesLowAlert() {
        #expect(QuotaAlerts.evaluate(
            previous: Self.snapshot(usedPercent: 75),
            current: Self.snapshot(usedPercent: 15),
            thresholdPercent: 0,
            lowEnabled: true,
            resetEnabled: false
        ).isEmpty)
    }
}
