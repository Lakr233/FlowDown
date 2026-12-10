@testable import FlowDown
import EventKit
import Foundation
import Testing

struct CalendarToolsCRUDTests {
    // MARK: - CalendarToolsShared catalog & errors

    @Test
    func `calendar catalog marks default and read-only calendars`() {
        let catalog = CalendarToolsShared.formatCalendarCatalog([
            .init(title: "Personal", isDefault: true, isWritable: true),
            .init(title: "Work", isDefault: false, isWritable: true),
            .init(title: "US Holidays", isDefault: false, isWritable: false),
        ])
        #expect(catalog.contains("Personal (\(String(localized: "default")))"))
        #expect(catalog.contains("Work"))
        #expect(catalog.contains("US Holidays (\(String(localized: "read-only")))"))

        #expect(CalendarToolsShared.formatCalendarCatalog([]) == String(localized: "Calendars: none"))
    }

    @Test
    func `calendar errors list available writable calendars`() {
        let missing = CalendarToolsShared.calendarNotFoundError(
            "TypoCal",
            availableNames: ["Work", "Personal"],
            writableOnly: true,
        )
        #expect(missing.code == 404)
        #expect(missing.localizedDescription.contains("TypoCal"))
        #expect(missing.localizedDescription.contains("Personal"))
        #expect(missing.localizedDescription.contains("Work"))

        let readOnly = CalendarToolsShared.readOnlyCalendarError(
            "Birthdays",
            writableNames: ["Personal", "Work"],
        )
        #expect(readOnly.code == 403)
        #expect(readOnly.localizedDescription.contains("Birthdays"))
        #expect(readOnly.localizedDescription.contains("Personal"))
        #expect(readOnly.localizedDescription.contains("Work"))
    }

    // MARK: - MTUpdateCalendarTool

    @Test
    func `update calendar leaves omitted and NSNull fields unchanged`() throws {
        let request = try MTUpdateCalendarTool.parse(
            ModelToolArguments(object: [
                "event_id": "evt-1",
                "location": NSNull(),
                "notes": NSNull(),
                "url": NSNull(),
                "alert_minutes": NSNull(),
            ]),
        )
        #expect(request.eventId == "evt-1")
        #expect(!request.changes.hasFieldChanges)
        #expect(request.changes.span == .thisEvent)
    }

    @Test
    func `update calendar clears fields with empty strings and alert_minutes -1`() throws {
        let request = try MTUpdateCalendarTool.parse(
            ModelToolArguments(object: [
                "event_id": "evt-1",
                "location": "",
                "notes": "",
                "url": "",
                "alert_minutes": -1,
                "span": "future",
            ]),
        )
        #expect(request.changes.hasFieldChanges)
        #expect(request.changes.location == .clear)
        #expect(request.changes.notes == .clear)
        #expect(request.changes.url == .clear)
        #expect(request.changes.alertMinutes == .clear)
        #expect(request.changes.span == .futureEvents)
    }

    @Test
    func `update calendar parses partial field changes and validates bad inputs`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let request = try MTUpdateCalendarTool.parse(
            ModelToolArguments(object: [
                "event_id": "evt-1",
                "title": "Renamed Sync",
                "start_date": "2026-12-15 10:00",
                "end_date": "2026-12-15 11:30",
                "all_day": false,
                "calendar_name": "Work",
                "location": "Room 2C",
                "notes": "Bring laptop",
                "url": "https://example.com/meet",
                "alert_minutes": 30,
            ]),
            calendar: shanghai,
        )
        #expect(request.changes.title == "Renamed Sync")
        #expect(request.changes.allDay == false)
        #expect(request.changes.calendarName == "Work")
        #expect(request.changes.location == .set("Room 2C"))
        #expect(request.changes.notes == .set("Bring laptop"))
        #expect(request.changes.url == .set(URL(string: "https://example.com/meet")!))
        #expect(request.changes.alertMinutes == .set(30))

        // Reject invalid inputs
        #expect(throws: NSError.self) {
            try MTUpdateCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-1", "title": ""]))
        }
        #expect(throws: NSError.self) {
            try MTUpdateCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-1", "alert_minutes": -2]))
        }
        #expect(throws: NSError.self) {
            try MTUpdateCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-1", "span": "all"]))
        }
        #expect(throws: NSError.self) {
            try MTUpdateCalendarTool.parse(
                ModelToolArguments(object: [
                    "event_id": "evt-1",
                    "start_date": "2026-12-15 15:00",
                    "end_date": "2026-12-15 14:00",
                ]),
                calendar: shanghai,
            )
        }
    }

    @Test
    func `update calendar approval summary shows only changed fields as Old to New or cleared`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let oldStart = try instant("2026-12-15T02:00:00Z")
        let oldEnd = try instant("2026-12-15T03:00:00Z")

        let changes = try MTUpdateCalendarTool.parseChanges(
            from: ModelToolArguments(object: [
                "title": "New Title",
                "location": "",
                "alert_minutes": -1,
                "span": "future",
            ]),
            calendar: shanghai,
        )
        let snapshot = MTUpdateCalendarTool.EventSnapshot(
            title: "Old Title",
            startDate: oldStart,
            endDate: oldEnd,
            isAllDay: false,
            calendarName: "Work",
            location: "Room 1A",
            notes: "Old notes",
            alertMinutes: 15,
        )

        let summary = MTUpdateCalendarTool.approvalSummaryText(
            for: changes,
            current: snapshot,
            calendar: shanghai,
            locale: Locale(identifier: "en_US"),
        )
        #expect(summary.contains("Old Title → New Title"))
        #expect(summary.contains(String(localized: "(cleared)")))
        #expect(summary.contains(String(localized: "Applies to this and future events.")))
        // Unchanged fields like Notes / Calendar are not listed
        #expect(!summary.contains("Old notes"))
        #expect(!summary.contains("Work"))
    }

    // MARK: - MTDeleteCalendarTool

    @Test
    func `delete calendar parses span and formats irreversible approval summary`() throws {
        let shanghai = try calendar("Asia/Shanghai")
        let defaultReq = try MTDeleteCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-1"]))
        #expect(defaultReq.span == .thisEvent)

        let futureReq = try MTDeleteCalendarTool.parse(ModelToolArguments(object: [
            "event_id": "evt-2",
            "span": "future",
        ]))
        #expect(futureReq.span == .futureEvents)

        let summary = MTDeleteCalendarTool.formatApprovalSummary(
            title: "Weekly Standup",
            startDate: try instant("2026-12-15T02:00:00Z"),
            endDate: try instant("2026-12-15T02:30:00Z"),
            isAllDay: false,
            calendarName: "Work",
            span: .futureEvents,
            calendar: shanghai,
            locale: Locale(identifier: "en_US"),
        )
        #expect(summary.contains("Weekly Standup"))
        #expect(summary.contains("Work"))
        #expect(summary.contains(String(localized: "Applies to this and future events.")))
        #expect(summary.contains(String(localized: "This cannot be undone.")))
    }
}

private extension CalendarToolsCRUDTests {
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
