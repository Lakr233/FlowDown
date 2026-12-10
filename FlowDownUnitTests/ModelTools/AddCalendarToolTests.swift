@testable import FlowDown
import Foundation
import Testing

struct AddCalendarToolTests {
    @Test
    func `bare start_date infers all-day single-day event`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let request = try MTAddCalendarTool.parse(
            ModelToolArguments(object: [
                "title": "Team Offsite",
                "start_date": "2026-12-15",
            ]),
            calendar: shanghai,
        )

        #expect(request.title == "Team Offsite")
        #expect(request.allDay)
        #expect(request.startDate == (try instant("2026-12-14T16:00:00Z")))
        #expect(request.endDate == request.startDate)
    }

    @Test
    func `bare start and end dates infer multi-day all-day event`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let request = try MTAddCalendarTool.parse(
            ModelToolArguments(object: [
                "title": "Conference",
                "start_date": "2026-12-15",
                "end_date": "2026-12-17",
            ]),
            calendar: shanghai,
        )

        #expect(request.allDay)
        #expect(request.startDate == (try instant("2026-12-14T16:00:00Z")))
        #expect(request.endDate == (try instant("2026-12-16T16:00:00Z")))
    }

    @Test
    func `local timed start_date defaults end_date to one hour later`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let request = try MTAddCalendarTool.parse(
            ModelToolArguments(object: [
                "title": "Lunch",
                "start_date": "2026-12-15 12:30",
                "location": "Noodle House",
                "notes": "Bring receipts",
                "url": "https://example.com/menu",
                "alert_minutes": 15,
                "calendar_name": "Personal",
            ]),
            calendar: shanghai,
        )

        #expect(!request.allDay)
        #expect(request.startDate == (try instant("2026-12-15T04:30:00Z")))
        #expect(request.endDate == (try instant("2026-12-15T05:30:00Z")))
        #expect(request.location == "Noodle House")
        #expect(request.notes == "Bring receipts")
        #expect(request.url?.absoluteString == "https://example.com/menu")
        #expect(request.alertMinutes == 15)
        #expect(request.calendarName == "Personal")
    }

    @Test
    func `explicit all_day false on bare date creates timed event with one hour default`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let request = try MTAddCalendarTool.parse(
            ModelToolArguments(object: [
                "title": "Midnight Deploy",
                "start_date": "2026-12-15",
                "all_day": false,
            ]),
            calendar: shanghai,
        )

        #expect(!request.allDay)
        #expect(request.startDate == (try instant("2026-12-14T16:00:00Z")))
        #expect(request.endDate == (try instant("2026-12-14T17:00:00Z")))
    }

    @Test
    func `end_date before start_date throws`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        #expect(throws: NSError.self) {
            try MTAddCalendarTool.parse(
                ModelToolArguments(object: [
                    "title": "Invalid",
                    "start_date": "2026-12-15 15:00",
                    "end_date": "2026-12-15 14:00",
                ]),
                calendar: shanghai,
            )
        }
    }

    @Test
    func `missing title or invalid url or negative alert_minutes throws`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        #expect(throws: NSError.self) {
            try MTAddCalendarTool.parse(
                ModelToolArguments(object: ["title": "   ", "start_date": "2026-12-15"]),
                calendar: shanghai,
            )
        }
        #expect(throws: NSError.self) {
            try MTAddCalendarTool.parse(
                ModelToolArguments(object: ["title": "Link", "start_date": "2026-12-15", "url": "not-a-url"]),
                calendar: shanghai,
            )
        }
        #expect(throws: NSError.self) {
            try MTAddCalendarTool.parse(
                ModelToolArguments(object: ["title": "Alert", "start_date": "2026-12-15", "alert_minutes": -5]),
                calendar: shanghai,
            )
        }
    }

    @Test
    func `summary lines include structured fields without raw ISO strings`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let request = try MTAddCalendarTool.parse(
            ModelToolArguments(object: [
                "title": "Design Review",
                "start_date": "2026-12-15 14:00",
                "end_date": "2026-12-15 15:00",
                "calendar_name": "Work",
                "location": "Room 4B",
                "alert_minutes": 10,
                "url": "https://example.com/spec",
                "notes": "Bring slides",
            ]),
            calendar: shanghai,
        )
        let summary = request.summaryLines(calendar: shanghai, locale: Locale(identifier: "en_US")).joined(separator: "\n")
        #expect(summary.contains("Design Review"))
        #expect(summary.contains("Work"))
        #expect(summary.contains("Room 4B"))
        #expect(summary.contains("10"))
        #expect(summary.contains("https://example.com/spec"))
        #expect(summary.contains("Bring slides"))
    }
}

private extension AddCalendarToolTests {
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
