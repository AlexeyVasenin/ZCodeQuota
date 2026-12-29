import Foundation
import os

/// Parses usage-API response bodies into `QuotaSnapshot` values.
nonisolated enum QuotaParser {
    /// Diagnostic logging for limit matching (no tokens are ever logged).
    private static let log = Logger(subsystem: "dev.zcode-quota", category: "quota")
    /// Parses the JSON body of `GET https://api.z.ai/api/monitor/usage/quota/limit`.
    ///
    /// Verified shape (unknown extra fields such as `success` are ignored):
    ///
    ///     {
    ///       "code": 200, "msg": "ok", "success": true,
    ///       "data": {
    ///         "limits": [
    ///           { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 12000,
    ///             "currentValue": 5441, "remaining": 6558, "percentage": 45,
    ///             "nextResetTime": 1795821952789 },
    ///           ...
    ///         ],
    ///         "level": "pro"
    ///       }
    ///     }
    ///
    /// Matching mirrors ZCode's UI: `TOKENS_LIMIT` and `CREDIT_LIMIT` are
    /// interchangeable; unit 3 / number 5 is the 5-hour window and unit 6 /
    /// number 1 is the weekly window. `nextResetTime` is a MILLISECONDS
    /// epoch. A body `code` other than 200 is an error (401 maps to
    /// `unauthorized`). A missing `percentage` is derived from
    /// `currentValue / usage` when `usage` is positive.
    static func parse(_ data: Data) throws -> QuotaSnapshot {
        let root: RootDTO
        do {
            let decoder = JSONDecoder()
            root = try decoder.decode(RootDTO.self, from: data)
        } catch {
            throw QuotaError.malformedResponse(String(describing: error))
        }

        guard root.code == 200 else {
            if root.code == 401 {
                throw QuotaError.unauthorized
            }
            throw QuotaError.api(code: root.code, message: root.msg ?? "")
        }

        let limits = root.data?.limits ?? []
        for limit in limits {
            log.debug("limit: \(Self.describe(limit), privacy: .public)")
        }
        guard let fiveHourLimit = limits.first(where: Self.isFiveHour) else {
            log.debug("fiveHour: no matching limit")
            throw QuotaError.malformedResponse(
                "no 5-hour limit (type \(matchedLimitTypes.sorted().joined(separator: "|")), unit \(fiveHourUnit), number \(fiveHourNumber)) in response")
        }
        log.debug("fiveHour matched: \(Self.describe(fiveHourLimit), privacy: .public)")
        let weekLimit = limits.first(where: Self.isWeek)
        if let weekLimit {
            log.debug("week matched: \(Self.describe(weekLimit), privacy: .public)")
        } else {
            log.debug("week: no matching limit")
        }
        let week = weekLimit.map(Self.window(from:))

        return QuotaSnapshot(
            fiveHour: Self.window(from: fiveHourLimit),
            week: week,
            level: root.data?.level
        )
    }

    // MARK: - Limit matching

    private static let matchedLimitTypes: Set<String> = ["TOKENS_LIMIT", "CREDIT_LIMIT"]
    private static let fiveHourUnit = 3
    private static let fiveHourNumber = 5
    private static let weekUnit = 6
    private static let weekNumber = 1

    private static func isFiveHour(_ limit: LimitDTO) -> Bool {
        guard hasUsableCounts(limit),
              let unit = limit.unit, let number = limit.number else {
            return false
        }
        return matchedLimitTypes.contains(limit.type ?? "")
            && unit == fiveHourUnit
            && number == fiveHourNumber
    }

    private static func isWeek(_ limit: LimitDTO) -> Bool {
        guard hasUsableCounts(limit),
              let unit = limit.unit, let number = limit.number else {
            return false
        }
        return matchedLimitTypes.contains(limit.type ?? "") && unit == weekUnit && number == weekNumber
    }

    /// Limits that cannot produce a window are skipped: they need
    /// currentValue/usage, and either a reported percentage or a positive usage
    /// to derive it from.
    private static func hasUsableCounts(_ limit: LimitDTO) -> Bool {
        guard let usage = limit.usage, limit.currentValue != nil else {
            return false
        }
        if limit.percentage != nil {
            return true
        }
        return usage > 0
    }

    /// Human-readable identity of a limit entry for diagnostic logging.
    private static func describe(_ limit: LimitDTO) -> String {
        let unit = limit.unit.map { String($0) } ?? "nil"
        let number = limit.number.map { String($0) } ?? "nil"
        return "type=\(limit.type ?? "nil") unit=\(unit) number=\(number)"
    }

    private static func window(from limit: LimitDTO) -> QuotaSnapshot.Window {
        let usage = limit.usage ?? 0
        let currentValue = limit.currentValue ?? 0
        let remaining = limit.remaining ?? max(usage - currentValue, 0)
        let usedPercent: Double
        if let percentage = limit.percentage {
            usedPercent = percentage
        } else {
            usedPercent = (currentValue / usage * 100).rounded()
        }
        return QuotaSnapshot.Window(
            used: toInt(currentValue),
            total: toInt(usage),
            remaining: toInt(remaining),
            usedPercent: toInt(usedPercent),
            nextResetAt: limit.nextResetTime.map { Date(timeIntervalSince1970: $0 / 1000) }
        )
    }

    /// Network-supplied counts clamped into a sane Int range: `Int(Double)`
    /// traps on non-finite or out-of-range values, which would crash the poll
    /// loop on hostile/buggy server data.
    private static func toInt(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(max(value, 0), 1_000_000_000))
    }

    // MARK: - DTOs

    // Explicitly `nonisolated` so the default MainActor isolation cannot apply
    // to the nested types (their synthesized Decodable inits must remain
    // nonisolated regardless of how the compiler treats nested-type inference).
    private nonisolated struct RootDTO: Decodable {
        let code: Int
        let msg: String?
        let data: DataDTO?
    }

    private nonisolated struct DataDTO: Decodable {
        let limits: [LimitDTO]?
        let level: String?
    }

    private nonisolated struct LimitDTO: Decodable {
        let type: String?
        let unit: Int?
        let number: Int?
        let usage: Double?
        let currentValue: Double?
        let remaining: Double?
        let percentage: Double?
        let nextResetTime: Double?
    }
}
