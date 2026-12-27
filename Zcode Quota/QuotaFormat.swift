import Foundation

/// Pure formatting helpers for the quota menu.
nonisolated enum QuotaFormat {
    /// Renders a duration like "2h 13m" (or "13m" under an hour), rounded down
    /// to whole minutes. Returns nil when `later` is not after `earlier`, so an
    /// already-elapsed reset renders without a countdown.
    static func timeUntilString(from earlier: Date, to later: Date) -> String? {
        let seconds = later.timeIntervalSince(earlier)
        guard seconds > 0 else { return nil }
        let totalMinutes = Int(seconds / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    /// Short "H:MM" countdown (e.g. "2:05", "0:47"), rounded down to whole
    /// minutes. Returns nil when `to` is not after `from`.
    static func countdownShort(from earlier: Date, to later: Date) -> String? {
        let seconds = later.timeIntervalSince(earlier)
        guard seconds > 0 else { return nil }
        let totalMinutes = Int(seconds / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return String(format: "%d:%02d", hours, minutes)
    }

    /// Human-friendly short duration label: whole seconds under a minute
    /// ("30s"), otherwise minutes plus seconds ("1m 0s", "5m 30s"); anything
    /// non-positive renders as "0s".
    static func secondsLabel(_ seconds: Int) -> String {
        guard seconds > 0 else { return "0s" }
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes > 0 {
            return "\(minutes)m \(remainder)s"
        }
        return "\(seconds)s"
    }

    /// Compact relative age of `earlier` as of `later`: "now" (under a
    /// minute, including future/zero), then "5m", "2h", "3d" — floored to
    /// the largest whole unit. Ages beyond 30 days render as "30d+" so
    /// zero-epoch rows never show absurd day counts.
    static func relativeTimeAgo(from earlier: Date, to later: Date) -> String {
        let seconds = later.timeIntervalSince(earlier)
        guard seconds > 0, seconds >= 60 else { return "now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h"
        }
        let days = hours / 24
        if days > 30 {
            return "30d+"
        }
        return "\(days)d"
    }

    /// Wall-clock "HH:mm" for a moment in the given time zone (the user's
    /// current zone by default). Deterministic for a fixed time zone.
    static func timeString(_ date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else {
            return ""
        }
        return String(format: "%02d:%02d", hour, minute)
    }

    /// Fixed English month abbreviations (the UI language), keyed by
    /// month number.
    private static let monthAbbreviations: [Int: String] = [
        1: "Jan", 2: "Feb", 3: "Mar", 4: "Apr", 5: "May", 6: "Jun",
        7: "Jul", 8: "Aug", 9: "Sep", 10: "Oct", 11: "Nov", 12: "Dec"
    ]

    /// "28 Dec 16:50" — day-of-month (no leading zero), abbreviated
    /// English month, and wall-clock "HH:mm" in the given time zone (the
    /// user's current zone by default, the same convention as
    /// `timeString`). Deterministic for a fixed time zone; the month
    /// abbreviations are fixed English.
    static func dateAndTimeString(_ date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.day, .month, .hour, .minute], from: date)
        guard let day = components.day,
              let month = components.month,
              let hour = components.hour,
              let minute = components.minute else {
            return ""
        }
        let monthText = Self.monthAbbreviations[month] ?? ""
        return "\(day) \(monthText) \(String(format: "%02d:%02d", hour, minute))"
    }
}
