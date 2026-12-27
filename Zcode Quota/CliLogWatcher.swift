import Foundation

/// One session event extracted from the ZCode CLI JSONL log. Subagent
/// events carry the FULL parent session id (a nested subagent points at
/// its immediate subagent parent — chains resolve at rollup time in
/// `TaskMonitor.subagentActivity`); main-session events never carry one.
nonisolated struct CliSessionEvent: Equatable, Sendable {
    var sessionId: String
    var event: String
    var date: Date
    /// Parent session id on subagent events; nil on main-session events
    /// (and on subagent lines that lack the field). Defaults to nil so
    /// existing memberwise call sites keep compiling.
    var parentSessionId: String? = nil
}

/// Minimal parsing of CLI JSONL lines (string-scan based — no JSONDecoder:
/// allocation-light and tolerant of unknown fields).
nonisolated enum CliLogParsing {
    /// Session-id prefix identifying subagent sessions. The canonical
    /// constant (`TaskMonitor.subagentIDPrefix` forwards to it).
    static let subagentIDPrefix = "sess_subagent_agent_"

    /// Gregorian calendar pinned to UTC for `timestamp` parsing. Built
    /// once and shared: `Calendar` is an immutable `Sendable` value, so
    /// this `static let` is safe to use from any thread, and no formatter
    /// or calendar is allocated per line.
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        // secondsFromGMT: 0 cannot fail; guarded anyway per the defensive
        // style (no force unwraps).
        if let utc = TimeZone(secondsFromGMT: 0) {
            calendar.timeZone = utc
        }
        return calendar
    }()

    /// Extracts session events from complete lines; lines missing either the
    /// `event` or `sessionId` field are skipped. Subagent session ids pass
    /// through verbatim, and subagent lines additionally pick up
    /// `parentSessionId` when present — main-session lines are not scanned
    /// for it (the field only ever appears on subagent events). Each event
    /// is dated by its own `timestamp` — the verified real CLI format is an
    /// ISO-8601 UTC string, `yyyy-MM-ddTHH:mm:ss` optionally followed by
    /// 1–6 fractional digits and/or `Z`. A legacy unquoted `ts`
    /// (milliseconds epoch) is honored when `timestamp` is absent or
    /// malformed; only when neither field parses does the fallback date
    /// (consumption time) apply.
    static func parseEvents(inChunk chunk: String, fallbackDate: Date) -> [CliSessionEvent] {
        var events: [CliSessionEvent] = []
        for line in chunk.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = String(line)
            guard let event = fieldValue(in: text, key: "event"),
                  let sessionId = fieldValue(in: text, key: "sessionId") else {
                continue
            }
            var date = fallbackDate
            if let stamp = fieldValue(in: text, key: "timestamp"), let parsed = isoUTCDate(stamp) {
                date = parsed
            } else if let ts = numericFieldValue(in: text, key: "ts"), ts.isFinite, ts > 0 {
                date = Date(timeIntervalSince1970: ts / 1000)
            }
            // Only subagent lines carry the parent context; scanning every
            // line would waste a pass and risk noise matches on
            // main-session lines.
            let parentSessionId = sessionId.hasPrefix(subagentIDPrefix)
                ? fieldValue(in: text, key: "parentSessionId")
                : nil
            events.append(CliSessionEvent(
                sessionId: sessionId,
                event: event,
                date: date,
                parentSessionId: parentSessionId
            ))
        }
        return events
    }

    /// Parses the verified `timestamp` format — ISO-8601 UTC
    /// `yyyy-MM-ddTHH:mm:ss`, optionally followed by 1–6 fractional
    /// digits and/or `Z` — into a `Date`; nil for anything else (missing
    /// separators, non-digits, 7+ fraction digits, a `±hh:mm` offset, an
    /// impossible day-of-month such as Feb 31 — `Calendar` would silently
    /// normalize it into the next month), so the caller can fall back to
    /// the legacy `ts`. Times are UTC by definition of the format; no
    /// local-timezone conversion ever applies.
    private static func isoUTCDate(_ stamp: String) -> Date? {
        let chars = Array(stamp)
        guard chars.count >= 19,
              chars[4] == "-", chars[7] == "-", chars[10] == "T",
              chars[13] == ":", chars[16] == ":",
              let year = number(chars, at: 0, length: 4),
              let month = number(chars, at: 5, length: 2),
              let day = number(chars, at: 8, length: 2),
              let hour = number(chars, at: 11, length: 2),
              let minute = number(chars, at: 14, length: 2),
              let second = number(chars, at: 17, length: 2),
              (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute),
              (0...60).contains(second),
              // Day-of-month cross-check: without it, "2026-02-31" would
              // silently parse as March 3 — impossible dates are
              // malformed like every other rule violation here, so they
              // fall through to the legacy `ts` (and then the fallback).
              day <= days(inMonth: month, year: year) else {
            return nil
        }
        var rest = chars[19...]
        var nanosecond = 0
        if rest.first == "." {
            rest = rest.dropFirst()
            // 1–6 fractional digits, scaled to nanoseconds while
            // scanning: ".2" → 200_000_000, ".262162" → 262_162_000.
            var digits = 0
            var scale = 1_000_000_000
            while let first = rest.first, digits < 6, let digit = asciiDigit(first) {
                nanosecond = nanosecond * 10 + digit
                scale /= 10
                digits += 1
                rest = rest.dropFirst()
            }
            guard digits > 0 else { return nil } // a lone "." is malformed
            nanosecond *= scale
        }
        // Nothing but an optional UTC designator may follow (real logs
        // are always Z).
        guard rest.isEmpty || (rest.count == 1 && rest.first == "Z") else {
            return nil
        }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        components.nanosecond = nanosecond
        components.timeZone = TimeZone(secondsFromGMT: 0)
        return utcCalendar.date(from: components)
    }

    /// The integer value of `length` ASCII digits starting at `offset`;
    /// nil when any character in the span is not an ASCII digit.
    private static func number(_ chars: [Character], at offset: Int, length: Int) -> Int? {
        var value = 0
        for char in chars[offset..<(offset + length)] {
            guard let digit = asciiDigit(char) else {
                return nil
            }
            value = value * 10 + digit
        }
        return value
    }

    /// The numeric value of a single ASCII digit character; nil otherwise.
    private static func asciiDigit(_ char: Character) -> Int? {
        guard let ascii = char.asciiValue,
              (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(ascii) else {
            return nil
        }
        return Int(ascii - UInt8(ascii: "0"))
    }

    /// Days in the given month of the given Gregorian year (leap-year-aware
    /// February: 29 in years divisible by 4, excluding centuries not
    /// divisible by 400). Callers validate the month first; the
    /// unreachable default (0) rejects everything defensively.
    private static func days(inMonth month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        default: 0 // unreachable: the guard validates month 1...12 first
        }
    }

    /// Extracts the string value for `"key":` via range searches; nil when
    /// the key or the quoted value is absent. Simple token values only
    /// (session ids and event names contain no escapes).
    private static func fieldValue(in line: String, key: String) -> String? {
        guard var rest = valueStart(in: line, key: key), rest.first == "\"" else {
            return nil
        }
        rest = rest.dropFirst()
        var value = ""
        while let first = rest.first, first != "\"" {
            value.append(first)
            rest = rest.dropFirst()
        }
        guard rest.first == "\"" else {
            return nil
        }
        return value
    }

    /// Extracts a bare numeric token for `"key":` (e.g. `"ts":1766…`);
    /// nil when the key is absent or the value is not an unquoted number.
    private static func numericFieldValue(in line: String, key: String) -> Double? {
        guard var rest = valueStart(in: line, key: key) else {
            return nil
        }
        var digits = ""
        while let first = rest.first, first.isNumber || first == "-" || first == "+" {
            digits.append(first)
            rest = rest.dropFirst()
        }
        guard !digits.isEmpty else {
            return nil
        }
        return Double(digits)
    }

    /// Positions just past `"key":` (skipping whitespace); nil when the key
    /// is absent or not followed by a colon.
    private static func valueStart(in line: String, key: String) -> Substring? {
        guard let keyRange = line.range(of: "\"\(key)\"") else {
            return nil
        }
        var rest = line[keyRange.upperBound...]
        while let first = rest.first, first == " " || first == "\t" {
            rest = rest.dropFirst()
        }
        guard rest.first == ":" else {
            return nil
        }
        rest = rest.dropFirst()
        while let first = rest.first, first == " " || first == "\t" {
            rest = rest.dropFirst()
        }
        return rest
    }
}

/// Incrementally tails the newest `zcode-*.jsonl` CLI log, emitting the
/// session events seen since the previous call.
///
/// The newest file is chosen by the date in its NAME (`zcode-YYYY-MM-DD`,
/// ISO dates sort lexicographically) with an mtime fallback, so the local-
/// midnight rollover is picked up automatically. On (re)opening a file —
/// including startup — only the last 256 KiB are read to initialize; each
/// subsequent call reads from the stored offset to EOF, keeping only whole
/// lines. A shrunken or absent file resets the offset to a fresh tail.
/// Replayed tail events are dated by their own `timestamp` (ISO-8601 UTC
/// string; the legacy `ts` ms epoch is the fallback), so startup history
/// cannot fabricate fresh liveness (see `TaskMonitor.fold`).
final class CliLogWatcher {
    static let defaultLogDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".zcode/cli/log", isDirectory: true)

    private static let startupTailBytes: UInt64 = 256 * 1024
    private static let maxReadBytes: UInt64 = 1_048_576

    private let directory: URL
    private var watchedURL: URL?
    private var byteOffset: UInt64 = 0

    init(directory: URL = CliLogWatcher.defaultLogDirectory) {
        self.directory = directory
    }

    /// Returns the session events from log lines appended since the previous
    /// call (whole lines only; a trailing partial line waits for the next
    /// call; lines without a usable `timestamp` — or legacy `ts` — are
    /// dated `now`). Never throws — filesystem problems yield an empty
    /// list.
    func consumeNewEvents(now: Date = Date()) -> [CliSessionEvent] {
        guard let url = currentFileURL() else {
            watchedURL = nil
            byteOffset = 0
            return []
        }

        let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if watchedURL != url || size < byteOffset {
            // New file (rollover/startup) or truncated file: re-init from a
            // 256 KiB tail so active sessions are recognized.
            watchedURL = url
            byteOffset = size > Self.startupTailBytes ? size - Self.startupTailBytes : 0
        }
        guard size > byteOffset else {
            return []
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return []
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: byteOffset)
            let readLength = Int(min(size - byteOffset, Self.maxReadBytes))
            guard let data = try handle.read(upToCount: readLength), !data.isEmpty else {
                return []
            }
            // Keep only complete lines; the remainder waits for the next call.
            guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else {
                return []
            }
            let complete = data[data.startIndex...lastNewline]
            byteOffset += UInt64(complete.count)
            let chunk = String(decoding: complete, as: UTF8.self)
            return CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: now)
        } catch {
            return []
        }
    }

    /// The newest `zcode-*.jsonl` in the directory: by the date in the name,
    /// falling back to modification time; nil when nothing matches.
    private func currentFileURL() -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return nil
        }
        func nameDateKey(_ url: URL) -> String {
            let stem = url.deletingPathExtension().lastPathComponent
            guard stem.hasPrefix("zcode-") else { return "" }
            return String(stem.dropFirst("zcode-".count))
        }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
        }
        let candidates = files.filter { $0.pathExtension == "jsonl" }
        guard !candidates.isEmpty else {
            return nil
        }
        if let byName = candidates.max(by: { nameDateKey($0) < nameDateKey($1) }),
           !nameDateKey(byName).isEmpty {
            return byName
        }
        return candidates.max(by: { modified($0) < modified($1) })
    }
}
