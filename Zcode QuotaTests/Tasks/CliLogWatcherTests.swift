import Foundation
import Testing
@testable import Zcode_Quota

@Suite
struct CliLogWatcherTests {
    private func makeLogDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-cli-log-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    @Test
    func parsingExtractsEventsAndSessionIds() {
        let fallback = Date(timeIntervalSince1970: 1_800_000_000)
        let chunk = """
        {"ts":1799999999000,"event":"turn.started","sessionId":"sess_abc12345"}
        {"event":"model.request.completed","sessionId":"sess_subagent_agent_1111-2222","other":true}
        {"ts":"not-a-number","event":"tool.permission.resolved","sessionId":"sess_abc12345"}
        not json at all
        {"event":"turn.completed"}
        {"sessionId":"sess_x"}
        """

        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallback)

        #expect(events.count == 3) // lines without both fields are skipped
        // ts (ms epoch) dates the event; missing/invalid ts falls back to
        // the consumption time.
        #expect(events[0] == CliSessionEvent(
            sessionId: "sess_abc12345",
            event: "turn.started",
            date: Date(timeIntervalSince1970: 1_799_999_999)
        ))
        #expect(events[1].sessionId == "sess_subagent_agent_1111-2222") // subagent id passes through
        #expect(events[1].date == fallback)
        #expect(events[2].event == "tool.permission.resolved")
        #expect(events[2].date == fallback) // non-numeric ts → fallback
    }

    @Test
    func parsingExtractsParentSessionIdFromSubagentLines() {
        let fallback = Date(timeIntervalSince1970: 1_800_000_000)
        let chunk = """
        {"ts":1799999999000,"event":"turn.started","sessionId":"sess_subagent_agent_a1","parentSessionId":"sess_main1"}
        {"event":"model.request.completed","sessionId":"sess_subagent_agent_a2","parentSessionId":"sess_main2"}
        {"event":"turn.started","sessionId":"sess_subagent_agent_a3","parentSessionId":"sess_main3","other":true}
        """

        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallback)

        #expect(events.count == 3)
        // Any event type on a subagent session carries the parent through.
        #expect(events[0].parentSessionId == "sess_main1")
        #expect(events[1].parentSessionId == "sess_main2")
        #expect(events[2].parentSessionId == "sess_main3")
    }

    @Test
    func parsingNeverScansMainSessionLinesForParent() {
        let fallback = Date(timeIntervalSince1970: 1_800_000_000)
        // A main-session line that happens to contain a parentSessionId
        // key must not pick it up: only subagent ids are scanned.
        let chunk = """
        {"ts":1799999999000,"event":"turn.started","sessionId":"sess_main1","parentSessionId":"sess_elsewhere"}
        {"ts":1799999999001,"event":"turn.completed","sessionId":"sess_main2"}
        """

        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallback)

        #expect(events.count == 2)
        #expect(events.allSatisfy { $0.parentSessionId == nil })
    }

    @Test
    func offsetTrackingReadsOnlyNewLines() throws {
        let dir = try makeLogDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("zcode-2026-12-24.jsonl")
        try write(
            "{\"event\":\"turn.started\",\"sessionId\":\"sess_a\"}\n" +
            "{\"event\":\"model.request.started\",\"sessionId\":\"sess_a\"}\n",
            to: file
        )

        let watcher = CliLogWatcher(directory: dir)
        let now = Date()
        let first = watcher.consumeNewEvents(now: now)
        #expect(first.map(\.event) == ["turn.started", "model.request.started"])
        // Nothing new → nothing reported.
        #expect(watcher.consumeNewEvents(now: now).isEmpty)

        // Appending yields only the new line.
        try append("{\"event\":\"turn.completed\",\"sessionId\":\"sess_a\"}\n", to: file)
        let second = watcher.consumeNewEvents(now: now)
        #expect(second.map(\.event) == ["turn.completed"])
    }

    @Test
    func partialLineWaitsForCompletion() throws {
        let dir = try makeLogDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("zcode-2026-12-24.jsonl")
        try write("{\"event\":\"turn.started\",\"sessionId\":\"sess_a\"}\n", to: file)

        let watcher = CliLogWatcher(directory: dir)
        _ = watcher.consumeNewEvents(now: Date())

        // A fragment without a trailing newline is held back…
        try append("{\"event\":\"model.request.sta", to: file)
        #expect(watcher.consumeNewEvents(now: Date()).isEmpty)

        // …and delivered once the line completes.
        try append("rted\",\"sessionId\":\"sess_a\"}\n", to: file)
        let events = watcher.consumeNewEvents(now: Date())
        #expect(events.map(\.event) == ["model.request.started"])
    }

    @Test
    func rolloverToNewDateFile() throws {
        let dir = try makeLogDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let day1 = dir.appendingPathComponent("zcode-2026-12-24.jsonl")
        try write("{\"event\":\"turn.started\",\"sessionId\":\"sess_night\"}\n", to: day1)

        let watcher = CliLogWatcher(directory: dir)
        _ = watcher.consumeNewEvents(now: Date())

        // Local midnight: the new date's file appears (name wins over the
        // still-existing old file); active sessions continue there.
        let day2 = dir.appendingPathComponent("zcode-2026-12-25.jsonl")
        try write("{\"event\":\"model.request.completed\",\"sessionId\":\"sess_night\"}\n", to: day2)

        let events = watcher.consumeNewEvents(now: Date())
        #expect(events.map(\.event) == ["model.request.completed"])
    }

    @Test
    func shrunkenFileResetsToTail() throws {
        let dir = try makeLogDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("zcode-2026-12-24.jsonl")
        try write(
            "{\"event\":\"turn.started\",\"sessionId\":\"sess_1\"}\n" +
            "{\"event\":\"turn.started\",\"sessionId\":\"sess_2\"}\n" +
            "{\"event\":\"turn.completed\",\"sessionId\":\"sess_1\"}\n",
            to: file
        )

        let watcher = CliLogWatcher(directory: dir)
        _ = watcher.consumeNewEvents(now: Date()) // consumed everything

        // The file is rewritten smaller (rotation-like truncation).
        try write("{\"event\":\"turn.started\",\"sessionId\":\"sess_3\"}\n", to: file)

        let events = watcher.consumeNewEvents(now: Date())
        #expect(events.map(\.sessionId) == ["sess_3"])
    }

    @Test
    func startupTailInitialization() throws {
        let dir = try makeLogDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("zcode-2026-12-24.jsonl")
        var payload = String(repeating: "{\"filler\":true}\n", count: 20_000) // ~332 KiB
        payload += "{\"event\":\"turn.started\",\"sessionId\":\"sess_active\"}\n"
        try write(payload, to: file)

        let events = CliLogWatcher(directory: dir).consumeNewEvents(now: Date())
        // The startup tail still catches the active session at the end.
        #expect(events.map(\.sessionId) == ["sess_active"])
    }

    @Test
    func missingDirectoryYieldsNothing() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-cli-log-tests-missing-\(UUID().uuidString)", isDirectory: true)
        #expect(CliLogWatcher(directory: missing).consumeNewEvents().isEmpty)
    }

    // MARK: - timestamp dating (verified real CLI format)

    /// A fixed fallback date (consumption time) — any test below that
    /// expects `fallback` proves the event was NOT dated by `timestamp`.
    private let fallbackDate = Date(timeIntervalSince1970: 1_800_000_000)

    /// The exact Date the parser produces for the given UTC components
    /// (built the same way the parser builds it, avoiding the ~1e-10
    /// drift a `timeIntervalSince1970` literal would introduce, so
    /// equality assertions can stay exact).
    private func utcDate(
        _ year: Int, _ month: Int, _ day: Int,
        _ hour: Int, _ minute: Int, _ second: Int,
        nanosecond: Int = 0
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        components.nanosecond = nanosecond
        return calendar.date(from: components)!
    }

    /// 2026-12-25T03:25:31.262Z, exactly as real CLI logs carry it.
    private let realFormatLine =
        "{\"event\":\"turn.started\",\"sessionId\":\"sess_iso\",\"timestamp\":\"2026-12-25T03:25:31.262Z\"}"

    @Test
    func timestampISODatesEventsExactlyIncludingFractionalSeconds() {
        let events = CliLogParsing.parseEvents(
            inChunk: realFormatLine + "\n",
            fallbackDate: fallbackDate
        )
        #expect(events.count == 1)
        // Exact Date equality: 2026-12-25T03:25:31.262Z.
        #expect(events[0].date == utcDate(2026, 12, 25, 3, 25, 31, nanosecond: 262_000_000))
        #expect(events[0].date != fallbackDate)
    }

    @Test
    func timestampWithoutFractionAndWithoutZDesignatorParseExactly() {
        // Real logs always carry Z, but the parser also accepts the bare
        // second-precision form without the UTC designator.
        let chunk = """
        {"event":"turn.started","sessionId":"sess_a","timestamp":"2026-12-25T03:25:31Z"}
        {"event":"turn.completed","sessionId":"sess_b","timestamp":"2026-12-25T03:25:31"}
        """
        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallbackDate)
        #expect(events[0].date == utcDate(2026, 12, 25, 3, 25, 31))
        #expect(events[1].date == utcDate(2026, 12, 25, 3, 25, 31))
    }

    @Test
    func timestampAcceptsOneAndSixFractionDigitsWithExactNanoseconds() {
        // ".5" → 500 ms; ".123456" → 123456 µs; both exact.
        let chunk = """
        {"event":"model.request.started","sessionId":"sess_a","timestamp":"2026-12-25T03:25:31.5Z"}
        {"event":"model.request.completed","sessionId":"sess_b","timestamp":"2026-12-25T03:25:31.123456Z"}
        """
        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallbackDate)
        #expect(events[0].date == utcDate(2026, 12, 25, 3, 25, 31, nanosecond: 500_000_000))
        #expect(events[1].date == utcDate(2026, 12, 25, 3, 25, 31, nanosecond: 123_456_000))
    }

    @Test
    func malformedTimestampFallsThroughToLegacyTs() {
        // Offset form, 7 fraction digits, and non-digit components are all
        // malformed → the legacy `ts` on the same line dates the event.
        // The offset line's ts deliberately differs from its wall-clock
        // text (03:24:31 vs 03:25:31): a parser that wrongly accepted the
        // offset form would produce a different Date, so only a true
        // fall-through to ts satisfies the assertion.
        let chunk = """
        {"ts":1798169071000,"event":"turn.started","sessionId":"sess_off","timestamp":"2026-12-25T03:25:31+02:00"}
        {"ts":1798169132000,"event":"turn.completed","sessionId":"sess_frac","timestamp":"2026-12-25T03:25:31.2621621Z"}
        {"ts":1798169133000,"event":"model.request.started","sessionId":"sess_alpha","timestamp":"2026-12-25T03:AB:31Z"}
        """
        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallbackDate)
        #expect(events[0].date == utcDate(2026, 12, 25, 3, 24, 31))
        #expect(events[1].date == Date(timeIntervalSince1970: 1798169132.0))
        #expect(events[2].date == Date(timeIntervalSince1970: 1798169133.0))
        #expect(events.allSatisfy { $0.date != fallbackDate })
    }

    @Test
    func malformedTimestampWithoutTsFallsBackToConsumptionTime() {
        let chunk = """
        {"event":"turn.started","sessionId":"sess_empty","timestamp":""}
        {"event":"turn.completed","sessionId":"sess_short","timestamp":"2026-12-25T3:25:31Z"}
        {"event":"model.request.started","sessionId":"sess_trailing","timestamp":"2026-12-25T03:25:31.2621621Z"}
        {"event":"model.request.completed","sessionId":"sess_dot","timestamp":"2026-12-25T03:25:31.Z"}
        """
        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallbackDate)
        #expect(events.count == 4)
        #expect(events.allSatisfy { $0.date == fallbackDate })
    }

    @Test
    func impossibleDayOfMonthTimestampFallsBackToConsumptionTime() {
        // Days-in-month validation: Feb 31 and non-leap Feb 29 are
        // impossible → malformed → no `ts` on the line → fallbackDate.
        let chunk = """
        {"event":"turn.started","sessionId":"sess_feb31","timestamp":"2026-02-31T03:25:31.262Z"}
        {"event":"turn.completed","sessionId":"sess_feb29","timestamp":"2027-02-29T03:25:31Z"}
        """
        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallbackDate)
        #expect(events.count == 2)
        #expect(events.allSatisfy { $0.date == fallbackDate })
    }

    @Test
    func leapYearFeb29TimestampParsesExactly() {
        // 2028 is a leap year, so Feb 29 is a real date and must parse.
        let chunk = """
        {"event":"turn.started","sessionId":"sess_leap","timestamp":"2028-02-29T03:25:31.262Z"}
        """
        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallbackDate)
        #expect(events.count == 1)
        #expect(events[0].date == utcDate(2028, 2, 29, 3, 25, 31, nanosecond: 262_000_000))
        #expect(events[0].date != fallbackDate)
    }

    @Test
    func legacyTsStillDatesEventsWhenTimestampIsAbsent() {
        // Old fixtures with only the numeric ms-epoch `ts` keep working.
        let chunk = """
        {"ts":1798169131000,"event":"turn.started","sessionId":"sess_legacy"}
        """
        let events = CliLogParsing.parseEvents(inChunk: chunk, fallbackDate: fallbackDate)
        #expect(events[0].date == utcDate(2026, 12, 25, 3, 25, 31))
    }

    @Test
    func wholeLineTimestampReplayPreservesExactDates() throws {
        // End-to-end: a startup-tail-shaped file in the REAL format is
        // dated from the log, not from consumption time.
        let dir = try makeLogDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("zcode-2026-12-25.jsonl")
        try write(
            "{\"event\":\"turn.started\",\"sessionId\":\"sess_hist\",\"timestamp\":\"2026-12-25T03:25:31.262Z\"}\n" +
            "{\"event\":\"turn.completed\",\"sessionId\":\"sess_hist\",\"timestamp\":\"2026-12-25T03:25:59Z\"}\n",
            to: file
        )
        let events = CliLogWatcher(directory: dir).consumeNewEvents(
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        #expect(events[0].date == utcDate(2026, 12, 25, 3, 25, 31, nanosecond: 262_000_000))
        #expect(events[1].date == utcDate(2026, 12, 25, 3, 25, 59))
    }
}
