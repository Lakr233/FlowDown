@testable import FlowDown
import Foundation
import Testing

struct ModelToolDateParserTests {
    @Test
    func `bare date parses in calendar time zone with isDateOnly true`() throws {
        let la = try calendar("America/Los_Angeles")
        let shanghai = try calendar("Asia/Shanghai")

        let laParsed = try #require(ModelToolDateParser.parse("2026-12-15", calendar: la))
        #expect(laParsed.isDateOnly)
        #expect(laParsed.date == (try instant("2026-12-15T08:00:00Z")))

        let shParsed = try #require(ModelToolDateParser.parse("  2026-12-15  ", calendar: shanghai))
        #expect(shParsed.isDateOnly)
        #expect(shParsed.date == (try instant("2026-12-14T16:00:00Z")))
    }

    @Test
    func `local date-time without timezone parses in calendar time zone with isDateOnly false`() throws {
        let shanghai = try calendar("Asia/Shanghai")

        let formats = [
            "2026-12-15 14:30",
            "2026-12-15 14:30:00",
            "2026-12-15T14:30",
            "2026-12-15T14:30:00",
        ]
        let expected = try instant("2026-12-15T06:30:00Z")
        for input in formats {
            let parsed = try #require(ModelToolDateParser.parse(input, calendar: shanghai), "Failed on \(input)")
            #expect(!parsed.isDateOnly, "Expected isDateOnly == false for \(input)")
            #expect(parsed.date == expected, "Mismatch for \(input)")
        }

        let withSeconds = try #require(ModelToolDateParser.parse("2026-12-15 14:30:45", calendar: shanghai))
        #expect(withSeconds.date == (try instant("2026-12-15T06:30:45Z")))
    }

    @Test
    func `ISO 8601 with Z or offset and optional fractional seconds parses accurately`() throws {
        let utc = try #require(ModelToolDateParser.parse("2026-12-15T06:30:00Z"))
        #expect(!utc.isDateOnly)
        #expect(utc.date == (try instant("2026-12-15T06:30:00Z")))

        let offset = try #require(ModelToolDateParser.parse("2026-12-15T14:30:00+08:00"))
        #expect(!offset.isDateOnly)
        #expect(offset.date == utc.date)

        let negativeOffset = try #require(ModelToolDateParser.parse("2026-12-15T01:30:00-05:00"))
        #expect(negativeOffset.date == utc.date)

        let fractional = try #require(ModelToolDateParser.parse("2026-12-15T06:30:00.500Z"))
        #expect(abs(fractional.date.timeIntervalSince(utc.date) - 0.5) < 0.001)

        let shortISO = try #require(ModelToolDateParser.parse("2026-12-15T14:30+08:00"))
        #expect(shortISO.date == utc.date)
    }

    @Test
    func `localDayStart and localDayInclusiveEnd respect DST boundary`() throws {
        let la = try calendar("America/Los_Angeles")
        // 2026-11-01 is DST fallback day in America/Los_Angeles (25 hours).
        let start = try #require(ModelToolDateParser.localDayStart(from: "2026-11-01", calendar: la))
        let end = try #require(ModelToolDateParser.localDayInclusiveEnd(from: "2026-11-01", calendar: la))
        let nextMidnight = try instant("2026-11-02T08:00:00Z")

        #expect(start == (try instant("2026-11-01T07:00:00Z")))
        #expect(end < nextMidnight)
        #expect(abs(end.timeIntervalSince(start) - 25 * 3600) < 1)

        // Timestamps preserve exact instant for both helpers.
        let exact = try instant("2026-11-01T18:15:00Z")
        #expect(ModelToolDateParser.localDayStart(from: "2026-11-01T18:15:00Z", calendar: la) == exact)
        #expect(ModelToolDateParser.localDayInclusiveEnd(from: "2026-11-01T18:15:00Z", calendar: la) == exact)
    }

    @Test
    func `dueDateComponents distinguishes bare date from timed date`() throws {
        let ny = try calendar("America/New_York")
        let bare = try #require(ModelToolDateParser.dueDateComponents(from: "2026-12-15", calendar: ny))
        #expect(bare.year == 2026 && bare.month == 12 && bare.day == 15)
        #expect(bare.hour == nil && bare.minute == nil)

        let localTimed = try #require(ModelToolDateParser.dueDateComponents(from: "2026-12-15 09:45", calendar: ny))
        #expect(localTimed.year == 2026 && localTimed.month == 12 && localTimed.day == 15)
        #expect(localTimed.hour == 9 && localTimed.minute == 45)
    }

    @Test
    func `invalid dates return nil and error message includes valid examples`() throws {
        let la = try calendar("America/Los_Angeles")
        for bad in ["", "   ", "2026-02-30", "2026-13-01", "2026-12-15 25:00", "next tuesday", "15/12/2026", "2026-02-30T10:00:00Z"] {
            #expect(ModelToolDateParser.parse(bad, calendar: la) == nil, "Expected nil for \(bad)")
        }

        let err = ModelToolDateParser.invalidDateError(field: "start_date")
        #expect(err.localizedDescription.contains("start_date"))
        #expect(err.localizedDescription.contains("2026-12-15"))
        #expect(err.localizedDescription.contains("2026-12-15 14:30"))
    }
}

private extension ModelToolDateParserTests {
    func calendar(_ identifier: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: identifier))
        return calendar
    }

    func instant(_ string: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try #require(formatter.date(from: string))
    }
}
