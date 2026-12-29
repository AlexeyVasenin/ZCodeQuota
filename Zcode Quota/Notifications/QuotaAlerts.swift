import Foundation

/// Conditions worth notifying the user about.
nonisolated enum QuotaAlert: Equatable {
    /// The 5-hour remaining percent crossed down through the threshold.
    case lowQuota(percent: Int)
    /// The 5-hour window refreshed.
    case quotaReset
}

/// Pure evaluation of which alerts a fetch transition produces.
nonisolated enum QuotaAlerts {
    /// Evaluates the previous→current snapshot transition.
    ///
    /// - `lowQuota` fires on a DOWNWARD crossing of `thresholdPercent`
    ///   (previous >= threshold, current < threshold). Staying below the
    ///   threshold never repeats; recovery above it (or a window reset, which
    ///   lifts the percent) re-arms the crossing naturally.
    /// - `quotaReset` fires when the remaining percent jumps to >= 95 from
    ///   below it (the window refreshed).
    /// - Disabled toggles (and thresholds below 1) gate their alerts out.
    ///   At most one of each alert is returned per evaluation.
    static func evaluate(
        previous: QuotaSnapshot?,
        current: QuotaSnapshot,
        thresholdPercent: Int,
        lowEnabled: Bool,
        resetEnabled: Bool
    ) -> [QuotaAlert] {
        guard let previous else {
            return []
        }

        var alerts: [QuotaAlert] = []

        if resetEnabled,
           previous.percentRemaining < 95,
           current.percentRemaining >= 95 {
            alerts.append(.quotaReset)
        }

        if lowEnabled,
           thresholdPercent >= 1,
           previous.percentRemaining >= thresholdPercent,
           current.percentRemaining < thresholdPercent {
            alerts.append(.lowQuota(percent: current.percentRemaining))
        }

        return alerts
    }
}
