import Foundation
import Testing
@testable import Zcode_Quota

@Suite
struct QuotaParserTests {
    /// The live response shape verified against the quota endpoint.
    private static let verifiedJSON = """
    {
      "code": 200,
      "msg": "ok",
      "success": true,
      "data": {
        "limits": [
          { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 12000, "currentValue": 5441, "remaining": 6558, "percentage": 45, "nextResetTime": 1795821952789 },
          { "type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 60000, "currentValue": 32900, "remaining": 27099, "percentage": 54, "nextResetTime": 1796212215983 }
        ],
        "level": "pro"
      }
    }
    """

    @Test
    func parsesVerifiedQuotaResponse() throws {
        let snapshot = try QuotaParser.parse(Data(Self.verifiedJSON.utf8))

        #expect(snapshot.fiveHour.used == 5441)
        #expect(snapshot.fiveHour.total == 12000)
        #expect(snapshot.fiveHour.remaining == 6558)
        #expect(snapshot.fiveHour.usedPercent == 45)
        // nextResetTime is milliseconds since epoch.
        #expect(snapshot.fiveHour.nextResetAt == Date(timeIntervalSince1970: 1_795_821_952.789))
        #expect(snapshot.week?.used == 32900)
        #expect(snapshot.week?.total == 60000)
        #expect(snapshot.week?.remaining == 27099)
        #expect(snapshot.week?.usedPercent == 54)
        #expect(snapshot.week?.nextResetAt == Date(timeIntervalSince1970: 1_796_212_215.983))
        #expect(snapshot.level == "pro")
        // percentage is the USED percent; remaining is its complement.
        #expect(snapshot.percentRemaining == 55)
    }

    @Test
    func treatsTokensLimitAsEquivalentToCreditLimit() throws {
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "TOKENS_LIMIT", "unit": 3, "number": 5, "usage": 100, "currentValue": 25, "remaining": 75, "percentage": 25 }
          ] }
        }
        """
        let snapshot = try QuotaParser.parse(Data(json.utf8))

        #expect(snapshot.fiveHour.usedPercent == 25)
        #expect(snapshot.fiveHour.used == 25)
        #expect(snapshot.fiveHour.total == 100)
        #expect(snapshot.week == nil)
    }

    @Test
    func weeklyRequiresNumberOne() throws {
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10 },
            { "type": "CREDIT_LIMIT", "unit": 6, "number": 2, "usage": 20, "currentValue": 2, "remaining": 18, "percentage": 20 },
            { "type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 30, "currentValue": 3, "remaining": 27, "percentage": 30 }
          ] }
        }
        """
        let snapshot = try QuotaParser.parse(Data(json.utf8))

        // The unit-6/number-2 decoy must be ignored; only number 1 is weekly.
        #expect(snapshot.week?.total == 30)
        #expect(snapshot.week?.usedPercent == 30)
    }

    @Test
    func toleratesMissingWeekAndLevel() throws {
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10 }
          ] }
        }
        """
        let snapshot = try QuotaParser.parse(Data(json.utf8))

        #expect(snapshot.week == nil)
        #expect(snapshot.level == nil)
        #expect(snapshot.fiveHour.usedPercent == 10)
    }

    @Test
    func toleratesMissingDataObject() {
        // No 5-hour limit at all: must throw, not crash.
        let json = """
        { "code": 200, "msg": "ok", "data": null }
        """
        #expect(throws: QuotaError.self) {
            _ = try QuotaParser.parse(Data(json.utf8))
        }
    }

    @Test
    func throwsWhenFiveHourLimitMissing() {
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10 }
          ] }
        }
        """
        #expect(throws: QuotaError.self) {
            _ = try QuotaParser.parse(Data(json.utf8))
        }
    }

    @Test
    func ignoresLimitsWithWrongUnitOrNumber() throws {
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 1, "usage": 10, "currentValue": 1, "remaining": 9, "percentage": 10 },
            { "type": "CREDIT_LIMIT", "unit": 4, "number": 5, "usage": 20, "currentValue": 2, "remaining": 18, "percentage": 10 },
            { "type": "OTHER_LIMIT", "unit": 3, "number": 5, "usage": 30, "currentValue": 3, "remaining": 27, "percentage": 10 },
            { "type": "TOKENS_LIMIT", "unit": 3, "number": 5, "usage": 40, "currentValue": 4, "remaining": 36, "percentage": 11 }
          ] }
        }
        """
        let snapshot = try QuotaParser.parse(Data(json.utf8))

        // Only the last entry matches (type in set, unit 3, number 5).
        #expect(snapshot.fiveHour.total == 40)
        #expect(snapshot.fiveHour.usedPercent == 11)
        #expect(snapshot.week == nil)
    }

    @Test
    func mapsBodyCode401ToUnauthorized() {
        let json = """
        { "code": 401, "msg": "token expired", "success": false }
        """
        #expect(throws: QuotaError.unauthorized) {
            _ = try QuotaParser.parse(Data(json.utf8))
        }
    }

    @Test
    func rejectsNonSuccessBodyCodes() {
        let json = """
        { "code": 0, "msg": "legacy-style success", "success": true }
        """
        #expect(throws: QuotaError.api(code: 0, message: "legacy-style success")) {
            _ = try QuotaParser.parse(Data(json.utf8))
        }
    }

    @Test
    func mapsOtherBodyCodesToApiError() {
        let json = """
        { "code": 500, "msg": "boom" }
        """
        #expect(throws: QuotaError.api(code: 500, message: "boom")) {
            _ = try QuotaParser.parse(Data(json.utf8))
        }
    }

    @Test
    func throwsOnMalformedJSON() {
        #expect(throws: QuotaError.self) {
            _ = try QuotaParser.parse(Data("<html>not json</html>".utf8))
        }
    }

    @Test
    func clampsOutOfRangeCounts() throws {
        // `Int(1e300 as Double)` would trap; parsing must clamp instead.
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 1e300, "currentValue": 1e300, "remaining": 1e300, "percentage": 1e300 }
          ] }
        }
        """
        let snapshot = try QuotaParser.parse(Data(json.utf8))

        #expect(snapshot.fiveHour.total == 1_000_000_000)
        #expect(snapshot.fiveHour.used == 1_000_000_000)
        #expect(snapshot.fiveHour.remaining == 1_000_000_000)
        #expect(snapshot.fiveHour.usedPercent == 1_000_000_000)
        #expect(snapshot.percentRemaining == 0)
    }

    @Test
    func defaultsRemainingToTotalMinusUsed() throws {
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 1000, "currentValue": 250, "percentage": 25 }
          ] }
        }
        """
        let snapshot = try QuotaParser.parse(Data(json.utf8))

        #expect(snapshot.fiveHour.remaining == 750)
        #expect(snapshot.fiveHour.nextResetAt == nil)
    }

    @Test
    func derivesUsedPercentWhenPercentageMissing() throws {
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 800, "currentValue": 200, "remaining": 600 }
          ] }
        }
        """
        let snapshot = try QuotaParser.parse(Data(json.utf8))

        #expect(snapshot.fiveHour.usedPercent == 25)
        #expect(snapshot.percentRemaining == 75)
    }

    @Test
    func skipsEntriesWithoutPercentageOrValidUsage() {
        // Neither entry can yield a window: one has usage 0, the other no
        // usage at all — both must be skipped, leaving no 5-hour limit.
        let json = """
        {
          "code": 200, "msg": "ok",
          "data": { "limits": [
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 0, "currentValue": 5, "remaining": 0 },
            { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "currentValue": 5, "percentage": 10 }
          ] }
        }
        """
        #expect(throws: QuotaError.self) {
            _ = try QuotaParser.parse(Data(json.utf8))
        }
    }
}

@Suite
struct QuotaSnapshotPercentTests {
    private static func snapshot(usedPercent: Int) -> QuotaSnapshot {
        QuotaSnapshot(
            fiveHour: QuotaSnapshot.Window(
                used: 0, total: 1000, remaining: 1000, usedPercent: usedPercent, nextResetAt: nil
            ),
            week: nil,
            level: nil
        )
    }

    @Test
    func remainingIsComplementOfUsedPercent() {
        #expect(Self.snapshot(usedPercent: 45).percentRemaining == 55)
        #expect(Self.snapshot(usedPercent: 0).percentRemaining == 100)
        #expect(Self.snapshot(usedPercent: 100).percentRemaining == 0)
    }

    @Test
    func clampsOutOfRangeUsedPercent() {
        #expect(Self.snapshot(usedPercent: 150).percentRemaining == 0)
        #expect(Self.snapshot(usedPercent: -5).percentRemaining == 100)
    }

    @Test
    func remainingFractionMatchesPercent() {
        #expect(Self.snapshot(usedPercent: 45).remainingFraction == 0.55)
        // The <10 % red-label rule: below 10 remaining turns red, 10 stays neutral.
        #expect(Self.snapshot(usedPercent: 91).remainingFraction < 0.1)
        #expect(Self.snapshot(usedPercent: 90).remainingFraction == 0.1)
        #expect(Self.snapshot(usedPercent: 0).remainingFraction == 1)
        #expect(Self.snapshot(usedPercent: 100).remainingFraction == 0)
    }

    @Test
    func windowPercentRemainingIsComplementOfUsed() {
        let window = QuotaSnapshot.Window(
            used: 250, total: 1000, remaining: 750, usedPercent: 25, nextResetAt: nil
        )
        #expect(window.percentRemaining == 75)

        let full = QuotaSnapshot.Window(
            used: 0, total: 1000, remaining: 1000, usedPercent: 0, nextResetAt: nil
        )
        #expect(full.percentRemaining == 100)

        let empty = QuotaSnapshot.Window(
            used: 1000, total: 1000, remaining: 0, usedPercent: 100, nextResetAt: nil
        )
        #expect(empty.percentRemaining == 0)
    }

    @Test
    func windowPercentRemainingClampsOutOfRangeValues() {
        let over = QuotaSnapshot.Window(
            used: 0, total: 100, remaining: 100, usedPercent: 150, nextResetAt: nil
        )
        #expect(over.percentRemaining == 0)

        let negative = QuotaSnapshot.Window(
            used: 0, total: 100, remaining: 100, usedPercent: -5, nextResetAt: nil
        )
        #expect(negative.percentRemaining == 100)
    }
}
