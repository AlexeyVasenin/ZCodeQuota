import Foundation

/// A snapshot of the coding-plan usage quota.
///
/// The quota endpoint reports one or two windows: the 5-hour window (always
/// expected in a successful response) and, when applicable, a weekly window.
/// `usedPercent` carries the API's USED percentage; the menu bar label shows
/// the REMAINING percentage (`percentRemaining`), the same arithmetic ZCode's
/// own UI uses.
nonisolated struct QuotaSnapshot: Equatable, Sendable {
    /// One usage window.
    nonisolated struct Window: Equatable, Sendable {
        /// Consumed credits (`currentValue` in the API response).
        var used: Int
        /// Window size in credits (`usage` in the API response).
        var total: Int
        /// Remaining credits (`remaining` in the API response).
        var remaining: Int
        /// Used percentage as reported by the API (`percentage`).
        var usedPercent: Int
        /// When the window resets (`nextResetTime`, milliseconds since epoch).
        var nextResetAt: Date?

        /// Remaining percentage of this window: `100 - usedPercent`, clamped
        /// to 0...100.
        var percentRemaining: Int {
            min(max(100 - usedPercent, 0), 100)
        }
    }

    var fiveHour: Window
    var week: Window?
    var level: String?

    /// Remaining percentage of the 5-hour window.
    var percentRemaining: Int {
        fiveHour.percentRemaining
    }

    /// Remaining fraction of the 5-hour window in 0...1 (drives the red label
    /// rule at under 10 percent).
    var remainingFraction: Double {
        Double(percentRemaining) / 100
    }
}
