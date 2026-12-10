@testable import FlowDown
import Foundation
import Testing

struct QueryCalendarToolTests {
    @Test
    func `omitting both dates defaults to today through 7 days later`() throws {
        let la = try calendar("America/Los_Angeles")
        let now = try instant("2026-10-02T19:30:00Z") // 12:30 PM local on Oct 2
        let window = try MTQueryCalendarTool.queryWindow(
            start: nil,
            end: nil,
            now: now,
            calendar: la,
        )
        let expectedStart = try instant("2026-10-02T07:00:00Z")
        let nextWeekMidnight = try instant("2026-10-09T07:00:00Z")
        #expect(window.start == expectedStart)
        #expect(window.end < nextWeekMidnight)
        #expect(nextWeekMidnight.timeIntervalSince(window.end) < 1)
    }

    @Test
    func `same-day bare bounds cover whole local day in Los Angeles and Shanghai`() throws {
        let laWindow = try MTQueryCalendarTool.queryWindow(
            start: "2026-10-02",
            end: "2026-10-02",
            calendar: calendar("America/Los_Angeles"),
        )
        let laStart = try instant("2026-10-02T07:00:00Z")
        let laNextDay = try instant("2026-10-03T07:00:00Z")
        #expect(laWindow.start == laStart)
        #expect(laWindow.end < laNextDay)
        #expect(laNextDay.timeIntervalSince(laWindow.end) < 1)

        let shWindow = try MTQueryCalendarTool.queryWindow(
            start: "2026-10-02",
            end: "2026-10-02",
            calendar: calendar("Asia/Shanghai"),
        )
        let shStart = try instant("2026-10-01T16:00:00Z")
        let shNextDay = try instant("2026-10-02T16:00:00Z")
        #expect(shWindow.start == shStart)
        #expect(shWindow.end < shNextDay)
        #expect(shNextDay.timeIntervalSince(shWindow.end) < 1)
    }

    @Test
    func `daylight saving end single day spans twenty five hours`() throws {
        let window = try MTQueryCalendarTool.queryWindow(
            start: "2026-11-01",
            end: "2026-11-01",
            calendar: calendar("America/Los_Angeles"),
        )
        let expectedStart = try instant("2026-11-01T07:00:00Z")
        let nextDay = try instant("2026-11-02T08:00:00Z")
        #expect(window.start == expectedStart)
        #expect(window.end < nextDay)
        #expect(abs(window.end.timeIntervalSince(window.start) - 25 * 3600) < 1)
    }

    @Test
    func `allows up to 365 days and rejects longer or reversed ranges`() throws {
        let la = try calendar("America/Los_Angeles")
        let fullYear = try MTQueryCalendarTool.queryWindow(
            start: "2026-01-01",
            end: "2027-01-01",
            calendar: la,
        )
        #expect(fullYear.end > fullYear.start)

        #expect(throws: NSError.self) {
            try MTQueryCalendarTool.queryWindow(
                start: "2026-01-01",
                end: "2027-01-03",
                calendar: la,
            )
        }

        #expect(throws: NSError.self) {
            try MTQueryCalendarTool.queryWindow(
                start: "2026-10-05",
                end: "2026-10-02",
                calendar: la,
            )
        }
    }

    @Test
    func `malformed dates throw actionable error with examples`() throws {
        let la = try calendar("America/Los_Angeles")
        do {
            _ = try MTQueryCalendarTool.queryWindow(start: "Oct 2", end: nil, calendar: la)
            Issue.record("Expected error for malformed start_date")
        } catch {
            #expect(error.localizedDescription.contains("2026-12-15"))
        }
    }

    @Test
    func `matchesQuery searches title location notes and url case-insensitively`() {
        let url = URL(string: "https://meet.example.com/standup")
        #expect(MTQueryCalendarTool.matchesQuery(nil, title: "Sync", location: nil, notes: nil, url: nil))
        #expect(MTQueryCalendarTool.matchesQuery("sync", title: "Weekly Sync", location: nil, notes: nil, url: nil))
        #expect(MTQueryCalendarTool.matchesQuery("room 3", title: "Sync", location: "Room 3A", notes: nil, url: nil))
        #expect(MTQueryCalendarTool.matchesQuery("agenda", title: "Sync", location: nil, notes: "Agenda items", url: nil))
        #expect(MTQueryCalendarTool.matchesQuery("standup", title: "Sync", location: nil, notes: nil, url: url))
        #expect(!MTQueryCalendarTool.matchesQuery("dentist", title: "Sync", location: "Room 3A", notes: "Agenda", url: url))
    }

    @Test
    func `parse supports optional filters and compact approval summary`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let request = try MTQueryCalendarTool.parse(
            ModelToolArguments(object: [
                "start_date": "2026-12-15",
                "end_date": "2026-12-20",
                "calendar_name": "Work",
                "query": "standup",
                "include_all_day": false,
            ]),
            calendar: shanghai,
        )
        #expect(request.calendarName == "Work")
        #expect(request.query == "standup")
        #expect(!request.includeAllDay)

        let summary = MTQueryCalendarTool.formatApprovalSummary(request, calendar: shanghai, locale: Locale(identifier: "en_US"))
        #expect(summary.contains("Work"))
        #expect(summary.contains("standup"))
        #expect(summary.contains(String(localized: "All-day events excluded")))
    }
}

private extension QueryCalendarToolTests {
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
