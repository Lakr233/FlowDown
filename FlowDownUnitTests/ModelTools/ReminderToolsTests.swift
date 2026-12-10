@testable import FlowDown
import Foundation
import Testing

struct ReminderToolsTests {
    @Test
    func `parseISODate and parseLocalDay handle valid and invalid inputs`() throws {
        let utcDate = try #require(ReminderToolsShared.parseISODate("2026-05-11T12:34:56Z"))
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: utcDate)
        #expect(c.year == 2026 && c.month == 5 && c.day == 11 && c.hour == 12 && c.minute == 34 && c.second == 56)

        let local = try #require(ReminderToolsShared.parseISODate("2026-05-11 20:34", calendar: MTTest.shanghai))
        let lc = MTTest.shanghai.dateComponents([.year, .month, .day, .hour, .minute], from: local)
        #expect(lc.hour == 20 && lc.minute == 34)

        let fractional = try #require(ReminderToolsShared.parseISODate("2026-05-11T12:34:56.789Z"))
        let trimmed = try #require(ReminderToolsShared.parseISODate("  2026-05-11T12:34:56Z  "))
        #expect(abs(fractional.timeIntervalSince(trimmed) - 0.789) < 0.001)

        for bad in ["", "   ", "not a date", "11 May 2026"] { #expect(ReminderToolsShared.parseISODate(bad) == nil) }
        for bad in ["", "next tuesday"] { #expect(ReminderToolsShared.dueDateComponents(from: bad, calendar: MTTest.ny) == nil) }
        for ts in ["2026-10-05T15:30:00Z", "2026-10-05T15:30:00.250Z", "2026-10-05T15:30:00", "2026-10-05T15:30", "2026-10-05 15:30"] {
            #expect(ReminderToolsShared.parseLocalDay(ts, calendar: MTTest.ny) == nil)
        }
    }

    @Test(arguments: [
        ("America/New_York", "2026-10-05", 2026, 10, 5, nil as Int?, nil as Int?),
        ("Asia/Shanghai", " 2026-10-05 ", 2026, 10, 5, nil, nil),
        ("America/New_York", "2026-10-05T15:30:00Z", 2026, 10, 5, 11, 30),
        ("America/New_York", "2026-10-05 15:30", 2026, 10, 5, 15, 30),
        ("America/New_York", "2026-10-05T15:30:00", 2026, 10, 5, 15, 30),
    ])
    func `dueDateComponents parses date-only UTC and local timestamps`(row: (tz: String, input: String, year: Int, month: Int, day: Int, hour: Int?, minute: Int?)) throws {
        let comps = try #require(ReminderToolsShared.dueDateComponents(from: row.input, calendar: MTTest.calendar(row.tz)))
        #expect(comps.year == row.year && comps.month == row.month && comps.day == row.day && comps.hour == row.hour && comps.minute == row.minute)
    }

    @Test
    func `priority catalog errors and add reminder parsing`() throws {
        for (input, expected) in [("none", 0), ("", 0), ("high", 1), ("HIGH", 1), ("medium", 5), ("low", 9)] { #expect(try ReminderToolsShared.parsePriority(input) == expected) }
        for value in [0, 1, 5, 9] { #expect(try ReminderToolsShared.parsePriority(value) == value) }
        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority("urgent") }
        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority(-1) }
        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority(3) }
        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority(true) }

        for (priority, label) in [(0, String(localized: "None")), (1, String(localized: "High")), (4, String(localized: "High")), (5, String(localized: "Medium")), (6, String(localized: "Low")), (9, String(localized: "Low")), (99, "99"), (-1, "-1")] {
            #expect(ReminderToolsShared.priorityLabel(priority) == label)
        }

        let catalog = ReminderToolsShared.formatListCatalog([.init(title: "Inbox", isDefault: true), .init(title: "Work", isDefault: false)])
        #expect(catalog.contains("Inbox (\(String(localized: "default")))") && catalog.contains("Work"))
        #expect(ReminderToolsShared.formatListCatalog([]) == String(localized: "Reminders lists: none"))

        let notFound = ReminderToolsShared.listNotFoundError("My Made-Up List", availableNames: ["Work", "Inbox"])
        #expect(notFound.domain == ReminderToolsShared.errorDomain && notFound.code == 404 && notFound.localizedDescription.contains("My Made-Up List") && notFound.localizedDescription.contains("Inbox") && notFound.localizedDescription.contains("Work"))
        let denied = ReminderToolsShared.authorizationDeniedError()
        #expect(denied.domain == ReminderToolsShared.errorDomain && denied.code == 403 && !denied.localizedDescription.isEmpty)

        let req = try MTAddReminderTool.parse(ModelToolArguments(object: [
            "title": "Submit expense report", "notes": "Include hotel receipts", "due_date": "2026-12-15",
            "alert_date": "2026-12-15 09:00", "priority": "high", "list_name": "Work",
        ]), calendar: MTTest.shanghai)
        #expect(req.title == "Submit expense report" && req.notes == "Include hotel receipts" && req.dueDateComponents?.day == 15 && req.dueDateComponents?.hour == nil && req.alertDate != nil && req.priority == 1 && req.listName == "Work")
        let summary = req.summaryLines(calendar: MTTest.shanghai, locale: MTTest.enUS).joined(separator: "\n")
        #expect(summary.contains("Submit expense report") && summary.contains("Work") && summary.contains(String(localized: "High")))
    }

    @Test(arguments: [
        ("", ["Inbox"], ReminderToolsShared.CalendarMatch.useDefault),
        ("   ", ["Inbox"], .useDefault),
        ("work", ["Inbox", "Work", "Personal"], .matched(1)),
        ("WORK", ["Inbox", "Work", "Personal"], .matched(1)),
        ("  Personal  ", ["Inbox", "Work", "Personal"], .matched(2)),
        ("typo", ["Inbox", "Work"], .notFound),
        ("Inbox", [], .notFound),
    ])
    func `matchCalendarTitle handles empty trimming case-insensitivity and missing`(row: (name: String, titles: [String], expected: ReminderToolsShared.CalendarMatch)) {
        #expect(ReminderToolsShared.matchCalendarTitle(row.name, in: row.titles) == row.expected)
    }

    @Test(arguments: [
        (nil as String?, "Milk", nil as String?, true),
        ("milk", "Buy Milk", nil, true),
        ("organic", "Buy Milk", "Organic 2L", true),
        ("bread", "Buy Milk", "Organic 2L", false),
    ])
    func `query reminder matchesQuery filters title and notes`(row: (query: String?, title: String, notes: String?, expected: Bool)) {
        #expect(MTQueryReminderTool.matchesQuery(row.query, title: row.title, notes: row.notes) == row.expected)
    }

    @Test
    func `parseRange and DateRange handle empty single-sided 365-day local-day and bound semantics`() throws {
        let empty = try MTQueryReminderTool.parseRange(prefix: "due", startString: "", endString: "")
        #expect(!empty.isActive && empty.start == nil && empty.end == nil)
        let lower = try MTQueryReminderTool.parseRange(prefix: "due", startString: "2026-05-01T00:00:00Z", endString: "")
        #expect(lower.isActive && lower.start != nil && lower.end == nil)
        let upper = try MTQueryReminderTool.parseRange(prefix: "due", startString: "", endString: "2026-05-30T00:00:00Z")
        #expect(upper.isActive && upper.start == nil && upper.end != nil)
        #expect(try MTQueryReminderTool.parseRange(prefix: "completed", startString: "2026-01-01T00:00:00Z", endString: "2027-01-01T00:00:00Z").isActive)
        #expect(try MTQueryReminderTool.parseRange(prefix: "due", startString: "2026-01-01", endString: "2027-01-01", calendar: MTTest.ny).isActive)

        let localTimed = try MTQueryReminderTool.parseRange(prefix: "due", startString: "2026-10-05 09:00", endString: "2026-10-05T15:30:00", calendar: MTTest.ny)
        #expect(localTimed.start == MTTest.instant("2026-10-05T13:00:00Z") && localTimed.end == MTTest.instant("2026-10-05T19:30:00Z"))

        let wholeDay = try MTQueryReminderTool.parseRange(prefix: "due", startString: "2026-10-05", endString: "2026-10-05", calendar: MTTest.ny)
        let midnight = MTTest.instant("2026-10-05T04:00:00Z")
        let afternoon = MTTest.instant("2026-10-05T15:00:00Z")
        #expect(wholeDay.start == midnight && wholeDay.contains(midnight) && wholeDay.contains(afternoon) && wholeDay.contains(MTTest.instant("2026-10-06T03:59:00Z")))
        #expect(!wholeDay.contains(MTTest.instant("2026-10-06T04:00:00Z")) && !wholeDay.contains(MTTest.instant("2026-10-05T03:59:00Z")))
        #expect(try MTQueryReminderTool.parseRange(prefix: "due", startString: "", endString: "2026-10-05", calendar: MTTest.ny).contains(afternoon))

        let (start, end, mid, before, after) = (
            MTTest.instant("2026-05-11T00:00:00Z"), MTTest.instant("2026-05-12T00:00:00Z"),
            MTTest.instant("2026-05-11T12:00:00Z"), MTTest.instant("2026-05-10T23:59:59Z"), MTTest.instant("2026-05-12T00:00:01Z"),
        )
        let bounded = MTQueryReminderTool.DateRange(start: start, end: end)
        #expect(bounded.contains(mid) && bounded.contains(start) && bounded.contains(end) && !bounded.contains(before) && !bounded.contains(after))
        let unbounded = MTQueryReminderTool.DateRange(start: nil, end: nil)
        #expect(!unbounded.isActive && unbounded.contains(mid) && unbounded.contains(before) && unbounded.contains(after))
    }

    @Test(arguments: [
        ("due", "yesterday", ""),
        ("alert", "", "tomorrow-ish"),
        ("due", "2026-05-30T00:00:00Z", "2026-05-01T00:00:00Z"),
        ("completed", "2025-01-01T00:00:00Z", "2026-06-01T00:00:00Z"),
    ])
    func `parseRange rejects malformed inverted and over-365-day spans`(row: (prefix: String, start: String, end: String)) {
        #expect(throws: NSError.self) { try MTQueryReminderTool.parseRange(prefix: row.prefix, startString: row.start, endString: row.end) }
    }

    @Test
    func `update reminder parseChanges and approval summaries`() throws {
        let unchanged = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "notes": NSNull(), "due_date": NSNull(), "alert_date": NSNull(), "priority": NSNull(), "completed": NSNull()])
        #expect(unchanged.isEmpty && unchanged.newTitle == nil && unchanged.newListName == nil && unchanged.completed == nil)
        #expect(unchanged.notes == .unchanged && unchanged.dueDate == .unchanged && unchanged.alertDate == .unchanged && unchanged.priority == .unchanged)

        let cleared = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "notes": "", "due_date": "", "alert_date": "", "priority": "none"])
        #expect(!cleared.isEmpty && cleared.notes == .clear && cleared.dueDate == .clear && cleared.alertDate == .clear && cleared.priority == .clear)
        #expect(try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "priority": ""]).priority == .clear)

        let set = try MTUpdateReminderTool.parseChanges(from: [
            "reminder_id": "id-1", "title": "Buy oat milk", "notes": "2L whole", "due_date": "2026-05-12 09:00",
            "alert_date": "2026-05-12 08:30", "priority": "medium", "list_name": "Groceries", "completed": true,
        ], calendar: MTTest.shanghai)
        #expect(set.newTitle == "Buy oat milk" && set.notes == .set("2L whole") && set.priority == .set(5) && set.newListName == "Groceries" && set.completed == true && !set.isCompletionOnly)
        if case let .set(due) = set.dueDate { #expect(!due.isDateOnly) } else { Issue.record("Expected dueDate to be set") }
        if case let .set(alert) = set.alertDate { #expect(!alert.isDateOnly) } else { Issue.record("Expected alertDate to be set") }
        #expect(try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "priority": 1]).priority == .set(1))

        let done = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "completed": true])
        #expect(done.isCompletionOnly && MTUpdateReminderTool.approvalSummaryText(for: done, current: .init(title: "Pay electricity bill")) == "\(String(localized: "Mark as Done"))\nPay electricity bill")
        let undone = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "completed": false])
        #expect(MTUpdateReminderTool.approvalSummaryText(for: undone, current: .init(title: "Pay electricity bill")) == "\(String(localized: "Mark as Not Done"))\nPay electricity bill")

        let clearedLines = MTUpdateReminderTool.summarizeChanges(.init(notes: .clear, dueDate: .clear, alertDate: .clear, priority: .clear), current: .init(title: "Existing"), calendar: MTTest.shanghai)
        #expect(clearedLines.count == 4 && clearedLines.allSatisfy { $0.contains(String(localized: "(cleared)")) })

        let setChanges = try MTUpdateReminderTool.parseChanges(from: [
            "reminder_id": "id-1", "title": "Buy oat milk", "notes": "2L whole", "due_date": "2026-05-12T09:00:00Z", "priority": "high", "list_name": "Groceries",
        ], calendar: MTTest.shanghai)
        let lines = MTUpdateReminderTool.summarizeChanges(setChanges, current: .init(title: "Buy milk", priority: 9, listName: "Inbox"), calendar: MTTest.shanghai, locale: MTTest.enUS)
        #expect(lines.count == 5 && lines.contains { $0.contains("Buy milk") && $0.contains("Buy oat milk") } && lines.contains { $0.contains("2L whole") })
        #expect(lines.allSatisfy { !$0.contains("2026-05-12T09:00:00Z") } && lines.contains { $0.contains("May 12, 2026") })
        #expect(lines.contains { $0.contains(String(localized: "Low")) && $0.contains(String(localized: "High")) } && lines.contains { $0.contains("Inbox") && $0.contains("Groceries") })
    }

    @Test(arguments: [
        #"{"reminder_id":"id-1","title":""}"#,
        #"{"reminder_id":"id-1","list_name":"   "}"#,
        #"{"reminder_id":"id-1","due_date":"next tuesday"}"#,
        #"{"reminder_id":"id-1","alert_date":"later"}"#,
        #"{"reminder_id":"id-1","completed":"yes"}"#,
    ])
    func `parseChanges rejects invalid field values`(json: String) {
        #expect(throws: NSError.self) { try MTUpdateReminderTool.parseChanges(from: ModelToolArguments(json: json)) }
    }
}
