@testable import FlowDown
import EventKit
import Foundation
import Testing

struct CalendarToolsTests {
    @Test(arguments: [
        (#"{"title":"Team Offsite","start_date":"2026-12-15"}"#, "Team Offsite", true, "2026-12-14T16:00:00Z", "2026-12-14T16:00:00Z"),
        (#"{"title":"Conference","start_date":"2026-12-15","end_date":"2026-12-17"}"#, "Conference", true, "2026-12-14T16:00:00Z", "2026-12-16T16:00:00Z"),
        (#"{"title":"Midnight Deploy","start_date":"2026-12-15","all_day":false}"#, "Midnight Deploy", false, "2026-12-14T16:00:00Z", "2026-12-14T17:00:00Z"),
    ])
    func `add calendar bare date and all_day parsing`(row: (json: String, title: String, allDay: Bool, start: String, end: String)) throws {
        let req = try MTAddCalendarTool.parse(ModelToolArguments(json: row.json), calendar: MTTest.shanghai)
        #expect(req.title == row.title && req.allDay == row.allDay)
        #expect(req.startDate == MTTest.instant(row.start) && req.endDate == MTTest.instant(row.end))
    }

    @Test
    func `add calendar timed event defaults end_date and builds summary lines`() throws {
        let timed = try MTAddCalendarTool.parse(ModelToolArguments(object: [
            "title": "Lunch", "start_date": "2026-12-15 12:30", "location": "Noodle House",
            "notes": "Bring receipts", "url": "https://example.com/menu", "alert_minutes": 15, "calendar_name": "Personal",
        ]), calendar: MTTest.shanghai)
        #expect(!timed.allDay && timed.startDate == MTTest.instant("2026-12-15T04:30:00Z") && timed.endDate == MTTest.instant("2026-12-15T05:30:00Z"))
        #expect(timed.location == "Noodle House" && timed.notes == "Bring receipts" && timed.url?.absoluteString == "https://example.com/menu")
        #expect(timed.alertMinutes == 15 && timed.calendarName == "Personal")

        let review = try MTAddCalendarTool.parse(ModelToolArguments(object: [
            "title": "Design Review", "start_date": "2026-12-15 14:00", "end_date": "2026-12-15 15:00",
            "calendar_name": "Work", "location": "Room 4B", "alert_minutes": 10, "url": "https://example.com/spec", "notes": "Bring slides",
        ]), calendar: MTTest.shanghai)
        let summary = review.summaryLines(calendar: MTTest.shanghai, locale: MTTest.enUS).joined(separator: "\n")
        for token in ["Design Review", "Work", "Room 4B", "10", "https://example.com/spec", "Bring slides"] { #expect(summary.contains(token)) }
    }

    @Test(arguments: [
        #"{"title":"Invalid","start_date":"2026-12-15 15:00","end_date":"2026-12-15 14:00"}"#,
        #"{"title":"   ","start_date":"2026-12-15"}"#,
        #"{"title":"Link","start_date":"2026-12-15","url":"not-a-url"}"#,
        #"{"title":"Alert","start_date":"2026-12-15","alert_minutes":-5}"#,
    ])
    func `add calendar rejects invalid inputs`(json: String) {
        #expect(throws: NSError.self) { try MTAddCalendarTool.parse(ModelToolArguments(json: json), calendar: MTTest.shanghai) }
    }

    @Test(arguments: [
        ("America/Los_Angeles", "2026-10-02", "2026-10-02T07:00:00Z", "2026-10-03T07:00:00Z", 24.0),
        ("Asia/Shanghai", "2026-10-02", "2026-10-01T16:00:00Z", "2026-10-02T16:00:00Z", 24.0),
        ("America/Los_Angeles", "2026-11-01", "2026-11-01T07:00:00Z", "2026-11-02T08:00:00Z", 25.0),
    ])
    func `query window same-day bare bounds cover whole local day including DST`(row: (tz: String, day: String, start: String, nextDay: String, hours: Double)) throws {
        let window = try MTQueryCalendarTool.queryWindow(start: row.day, end: row.day, calendar: MTTest.calendar(row.tz))
        let nextDay = MTTest.instant(row.nextDay)
        #expect(window.start == MTTest.instant(row.start) && window.end < nextDay && nextDay.timeIntervalSince(window.end) < 1)
        #expect(abs(window.end.timeIntervalSince(window.start) - row.hours * 3600) < 1)
    }

    @Test
    func `query window defaults 7 days allows 365 days rejects invalid ranges and formats summary`() throws {
        let defaultWin = try MTQueryCalendarTool.queryWindow(start: nil, end: nil, now: MTTest.instant("2026-10-02T19:30:00Z"), calendar: MTTest.la)
        let nextWeek = MTTest.instant("2026-10-09T07:00:00Z")
        #expect(defaultWin.start == MTTest.instant("2026-10-02T07:00:00Z") && defaultWin.end < nextWeek && nextWeek.timeIntervalSince(defaultWin.end) < 1)

        let fullYear = try MTQueryCalendarTool.queryWindow(start: "2026-01-01", end: "2027-01-01", calendar: MTTest.la)
        #expect(fullYear.end > fullYear.start)
        #expect(throws: NSError.self) { try MTQueryCalendarTool.queryWindow(start: "2026-01-01", end: "2027-01-03", calendar: MTTest.la) }
        #expect(throws: NSError.self) { try MTQueryCalendarTool.queryWindow(start: "2026-10-05", end: "2026-10-02", calendar: MTTest.la) }
        do {
            _ = try MTQueryCalendarTool.queryWindow(start: "Oct 2", end: nil, calendar: MTTest.la)
            Issue.record("Expected error for malformed start_date")
        } catch {
            #expect(error.localizedDescription.contains("2026-12-15"))
        }

        let req = try MTQueryCalendarTool.parse(ModelToolArguments(object: [
            "start_date": "2026-12-15", "end_date": "2026-12-20", "calendar_name": "Work", "query": "standup", "include_all_day": false,
        ]), calendar: MTTest.shanghai)
        #expect(req.calendarName == "Work" && req.query == "standup" && !req.includeAllDay)
        let summary = MTQueryCalendarTool.formatApprovalSummary(req, calendar: MTTest.shanghai, locale: MTTest.enUS)
        #expect(summary.contains("Work") && summary.contains("standup") && summary.contains(String(localized: "All-day events excluded")))
    }

    @Test(arguments: [
        (nil as String?, "Sync", nil as String?, nil as String?, false, true),
        ("sync", "Weekly Sync", nil, nil, false, true),
        ("room 3", "Sync", "Room 3A", nil, false, true),
        ("agenda", "Sync", nil, "Agenda items", false, true),
        ("standup", "Sync", nil, nil, true, true),
        ("dentist", "Sync", "Room 3A", "Agenda", true, false),
    ])
    func `matchesQuery searches title location notes and url case-insensitively`(row: (query: String?, title: String, location: String?, notes: String?, withURL: Bool, expected: Bool)) {
        let url = row.withURL ? URL(string: "https://meet.example.com/standup") : nil
        #expect(MTQueryCalendarTool.matchesQuery(row.query, title: row.title, location: row.location, notes: row.notes, url: url) == row.expected)
    }

    @Test
    func `calendar catalog errors update semantics and approval summaries`() throws {
        let catalog = CalendarToolsShared.formatCalendarCatalog([
            .init(title: "Personal", isDefault: true, isWritable: true),
            .init(title: "Work", isDefault: false, isWritable: true),
            .init(title: "US Holidays", isDefault: false, isWritable: false),
        ])
        #expect(catalog.contains("Personal (\(String(localized: "default")))") && catalog.contains("Work") && catalog.contains("US Holidays (\(String(localized: "read-only")))"))
        #expect(CalendarToolsShared.formatCalendarCatalog([]) == String(localized: "Calendars: none"))

        let missing = CalendarToolsShared.calendarNotFoundError("TypoCal", availableNames: ["Work", "Personal"], writableOnly: true)
        #expect(missing.code == 404 && missing.localizedDescription.contains("TypoCal") && missing.localizedDescription.contains("Personal") && missing.localizedDescription.contains("Work"))
        let readOnly = CalendarToolsShared.readOnlyCalendarError("Birthdays", writableNames: ["Personal", "Work"])
        #expect(readOnly.code == 403 && readOnly.localizedDescription.contains("Birthdays") && readOnly.localizedDescription.contains("Personal") && readOnly.localizedDescription.contains("Work"))

        let unchanged = try MTUpdateCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-1", "location": NSNull(), "notes": NSNull(), "url": NSNull(), "alert_minutes": NSNull()]))
        #expect(unchanged.eventId == "evt-1" && !unchanged.changes.hasFieldChanges && unchanged.changes.span == .thisEvent)

        let cleared = try MTUpdateCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-1", "location": "", "notes": "", "url": "", "alert_minutes": -1, "span": "future"]))
        #expect(cleared.changes.hasFieldChanges && cleared.changes.location == .clear && cleared.changes.notes == .clear && cleared.changes.url == .clear && cleared.changes.alertMinutes == .clear && cleared.changes.span == .futureEvents)

        let updated = try MTUpdateCalendarTool.parse(ModelToolArguments(object: [
            "event_id": "evt-1", "title": "Renamed Sync", "start_date": "2026-12-15 10:00", "end_date": "2026-12-15 11:30",
            "all_day": false, "calendar_name": "Work", "location": "Room 2C", "notes": "Bring laptop", "url": "https://example.com/meet", "alert_minutes": 30,
        ]), calendar: MTTest.shanghai)
        #expect(updated.changes.title == "Renamed Sync" && updated.changes.allDay == false && updated.changes.calendarName == "Work")
        #expect(updated.changes.location == .set("Room 2C") && updated.changes.notes == .set("Bring laptop") && updated.changes.url == .set(URL(string: "https://example.com/meet")!) && updated.changes.alertMinutes == .set(30))

        let changes = try MTUpdateCalendarTool.parseChanges(from: ModelToolArguments(object: ["title": "New Title", "location": "", "alert_minutes": -1, "span": "future"]), calendar: MTTest.shanghai)
        let snapshot = MTUpdateCalendarTool.EventSnapshot(
            title: "Old Title", startDate: MTTest.instant("2026-12-15T02:00:00Z"), endDate: MTTest.instant("2026-12-15T03:00:00Z"),
            isAllDay: false, calendarName: "Work", location: "Room 1A", notes: "Old notes", alertMinutes: 15,
        )
        let updateSummary = MTUpdateCalendarTool.approvalSummaryText(for: changes, current: snapshot, calendar: MTTest.shanghai, locale: MTTest.enUS)
        #expect(updateSummary.contains("Old Title → New Title") && updateSummary.contains(String(localized: "(cleared)")) && updateSummary.contains(String(localized: "Applies to this and future events.")))
        #expect(!updateSummary.contains("Old notes") && !updateSummary.contains("Work"))

        #expect(try MTDeleteCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-1"])).span == .thisEvent)
        #expect(try MTDeleteCalendarTool.parse(ModelToolArguments(object: ["event_id": "evt-2", "span": "future"])).span == .futureEvents)
        let deleteSummary = MTDeleteCalendarTool.formatApprovalSummary(
            title: "Weekly Standup", startDate: MTTest.instant("2026-12-15T02:00:00Z"), endDate: MTTest.instant("2026-12-15T02:30:00Z"),
            isAllDay: false, calendarName: "Work", span: .futureEvents, calendar: MTTest.shanghai, locale: MTTest.enUS,
        )
        #expect(deleteSummary.contains("Weekly Standup") && deleteSummary.contains("Work") && deleteSummary.contains(String(localized: "Applies to this and future events.")) && deleteSummary.contains(String(localized: "This cannot be undone.")))
    }

    @Test(arguments: [
        #"{"event_id":"evt-1","title":""}"#,
        #"{"event_id":"evt-1","alert_minutes":-2}"#,
        #"{"event_id":"evt-1","span":"all"}"#,
        #"{"event_id":"evt-1","start_date":"2026-12-15 15:00","end_date":"2026-12-15 14:00"}"#,
    ])
    func `update calendar rejects invalid inputs`(json: String) {
        #expect(throws: NSError.self) { try MTUpdateCalendarTool.parse(ModelToolArguments(json: json), calendar: MTTest.shanghai) }
    }
}
