import Foundation
import Testing
@testable import Zcode_Quota

@Suite
struct QuotaFormatTests {
    private static let utc = TimeZone(identifier: "UTC")!

    @Test
    func countdownHoursAndMinutes() {
        // 2 h 13 m 15 s floors to "2h 13m".
        #expect(QuotaFormat.timeUntilString(
            from: Date(timeIntervalSince1970: 0),
            to: Date(timeIntervalSince1970: 2 * 3600 + 13 * 60 + 15)) == "2h 13m")
    }

    @Test
    func countdownWholeHoursIncludeZeroMinutes() {
        #expect(QuotaFormat.timeUntilString(
            from: Date(timeIntervalSince1970: 0),
            to: Date(timeIntervalSince1970: 3600)) == "1h 0m")
    }

    @Test
    func countdownMinutesOnly() {
        #expect(QuotaFormat.timeUntilString(
            from: Date(timeIntervalSince1970: 100),
            to: Date(timeIntervalSince1970: 100 + 45 * 60)) == "45m")
    }

    @Test
    func countdownUnderAMinuteIsZeroMinutes() {
        #expect(QuotaFormat.timeUntilString(
            from: Date(timeIntervalSince1970: 0),
            to: Date(timeIntervalSince1970: 59)) == "0m")
    }

    @Test
    func countdownNilForElapsedOrEqualTarget() {
        #expect(QuotaFormat.timeUntilString(
            from: Date(timeIntervalSince1970: 60),
            to: Date(timeIntervalSince1970: 0)) == nil)
        #expect(QuotaFormat.timeUntilString(
            from: Date(timeIntervalSince1970: 60),
            to: Date(timeIntervalSince1970: 60)) == nil)
    }

    @Test
    func countdownShortFormats() {
        #expect(QuotaFormat.countdownShort(
            from: Date(timeIntervalSince1970: 0),
            to: Date(timeIntervalSince1970: 2 * 3600 + 5 * 60)) == "2:05")
        #expect(QuotaFormat.countdownShort(
            from: Date(timeIntervalSince1970: 0),
            to: Date(timeIntervalSince1970: 47 * 60)) == "0:47")
        #expect(QuotaFormat.countdownShort(
            from: Date(timeIntervalSince1970: 0),
            to: Date(timeIntervalSince1970: 12 * 3600)) == "12:00")
    }

    @Test
    func countdownShortNilForPastOrEqual() {
        #expect(QuotaFormat.countdownShort(
            from: Date(timeIntervalSince1970: 60),
            to: Date(timeIntervalSince1970: 0)) == nil)
        #expect(QuotaFormat.countdownShort(
            from: Date(timeIntervalSince1970: 60),
            to: Date(timeIntervalSince1970: 60)) == nil)
    }

    @Test
    func secondsLabelFormats() {
        // Under a minute: whole seconds only.
        #expect(QuotaFormat.secondsLabel(30) == "30s")
        #expect(QuotaFormat.secondsLabel(45) == "45s")
        // A minute and above: "Nm Ss" composition (minutes stay unrolled —
        // the poll ceiling of 3600 s renders as "60m 0s").
        #expect(QuotaFormat.secondsLabel(60) == "1m 0s")
        #expect(QuotaFormat.secondsLabel(90) == "1m 30s")
        #expect(QuotaFormat.secondsLabel(300) == "5m 0s")
        #expect(QuotaFormat.secondsLabel(3600) == "60m 0s")
        // Non-positive collapses to "0s".
        #expect(QuotaFormat.secondsLabel(0) == "0s")
        #expect(QuotaFormat.secondsLabel(-5) == "0s")
    }

    @Test
    func relativeTimeAgoFormats() {
        func age(_ seconds: TimeInterval) -> String {
            QuotaFormat.relativeTimeAgo(
                from: Date(timeIntervalSince1970: 0),
                to: Date(timeIntervalSince1970: seconds)
            )
        }
        // Under a minute (and past/zero) → "now".
        #expect(age(0) == "now")
        #expect(age(59) == "now")
        #expect(age(-5) == "now")
        // Minutes, floored.
        #expect(age(60) == "1m")
        #expect(age(5 * 60) == "5m")
        #expect(age(59 * 60 + 59) == "59m")
        // Hours, floored.
        #expect(age(3600) == "1h")
        #expect(age(2 * 3600 + 300) == "2h")
        #expect(age(23 * 3600 + 3599) == "23h")
        // Days, floored; ages beyond 30 days cap to "30d+" so zero-epoch
        // rows never render absurd counts like "20491d". (30d + anything
        // under a day still floors to "30d".)
        #expect(age(86_400) == "1d")
        #expect(age(3 * 86_400 + 7_200) == "3d")
        #expect(age(30 * 86_400) == "30d")
        #expect(age(30 * 86_400 + 86_399) == "30d")
        #expect(age(31 * 86_400) == "30d+")
        #expect(age(1_795_000_000) == "30d+")
    }

    @Test
    func timeStringUTC() {
        #expect(QuotaFormat.timeString(
            Date(timeIntervalSince1970: 0), timeZone: Self.utc) == "00:00")
        // Arbitrary fixed epoch: 1_795_017_600 s is 16:00 UTC.
        #expect(QuotaFormat.timeString(
            Date(timeIntervalSince1970: 1_795_017_600), timeZone: Self.utc) == "16:00")
    }

    @Test
    func timeStringInFixedOffsetZone() {
        let plusOne = TimeZone(secondsFromGMT: 3600)!
        #expect(QuotaFormat.timeString(
            Date(timeIntervalSince1970: 0), timeZone: plusOne) == "01:00")

        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        #expect(QuotaFormat.timeString(
            Date(timeIntervalSince1970: 0), timeZone: tokyo) == "09:00")
    }

    @Test
    func timeStringDistinguishesMinutes() {
        // 05:59 must not round up to 06:00.
        #expect(QuotaFormat.timeString(
            Date(timeIntervalSince1970: 5 * 3600 + 59 * 60 + 59), timeZone: Self.utc) == "05:59")
    }

    @Test
    func dateAndTimeStringUTC() {
        #expect(QuotaFormat.dateAndTimeString(
            Date(timeIntervalSince1970: 0), timeZone: Self.utc) == "1 Jan 00:00")
        // Arbitrary fixed epoch: 1_795_017_600 s is 16:00 UTC (18 Nov) —
        // single-digit-free check is the "1" day in the first assertion.
        #expect(QuotaFormat.dateAndTimeString(
            Date(timeIntervalSince1970: 1_795_017_600), timeZone: Self.utc) == "18 Nov 16:00")
    }

    @Test
    func dateAndTimeStringInFixedOffsetZone() {
        let plusOne = TimeZone(secondsFromGMT: 3600)!
        #expect(QuotaFormat.dateAndTimeString(
            Date(timeIntervalSince1970: 0), timeZone: plusOne) == "1 Jan 01:00")

        // 1_790_596_800 s is 28 Sep 2026 12:00 UTC: two-digit day and a
        // longer month abbreviation than Jan.
        #expect(QuotaFormat.dateAndTimeString(
            Date(timeIntervalSince1970: 1_790_596_800), timeZone: plusOne) == "28 Sep 13:00")
    }
}
