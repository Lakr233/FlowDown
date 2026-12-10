@testable import FlowDown
import Foundation
import Testing

struct ReminderToolsLogicTests {
    // MARK: - parseISODate / ModelToolDateParser bridge

    @Test
    func `parseISODate accepts canonical UTC timestamp and local date-time`() throws {
        let date = try #require(ReminderToolsShared.parseISODate("2026-05-11T12:34:56Z"))
        let components = Calendar(identifier: .gregorian).dateComponents(
            in: TimeZone(identifier: "UTC")!,
            from: date,
        )
        #expect(components.year == 2026)
        #expect(components.month == 5)
        #expect(components.day == 11)
        #expect(components.hour == 12)
        #expect(components.minute == 34)
        #expect(components.second == 56)

        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let local = try #require(ReminderToolsShared.parseISODate("2026-05-11 20:34", calendar: shanghai))
        let localComponents = shanghai.dateComponents([.year, .month, .day, .hour, .minute], from: local)
        #expect(localComponents.hour == 20)
        #expect(localComponents.minute == 34)
    }

    @Test
    func `parseISODate accepts fractional seconds and trims whitespace`() throws {
        let date = try #require(ReminderToolsShared.parseISODate("2026-05-11T12:34:56.789Z"))
        let canonical = try #require(ReminderToolsShared.parseISODate("  2026-05-11T12:34:56Z  "))
        #expect(abs(date.timeIntervalSince(canonical) - 0.789) < 0.001)
    }

    @Test
    func `parseISODate rejects empty and malformed inputs`() {
        #expect(ReminderToolsShared.parseISODate("") == nil)
        #expect(ReminderToolsShared.parseISODate("   ") == nil)
        #expect(ReminderToolsShared.parseISODate("not a date") == nil)
        #expect(ReminderToolsShared.parseISODate("11 May 2026") == nil)
    }

    // MARK: - Priority parsing & labels

    @Test
    func `parsePriority accepts semantic strings and legacy integers and rejects invalid inputs`() throws {
        #expect(try ReminderToolsShared.parsePriority("none") == 0)
        #expect(try ReminderToolsShared.parsePriority("") == 0)
        #expect(try ReminderToolsShared.parsePriority("high") == 1)
        #expect(try ReminderToolsShared.parsePriority("HIGH") == 1)
        #expect(try ReminderToolsShared.parsePriority("medium") == 5)
        #expect(try ReminderToolsShared.parsePriority("low") == 9)

        #expect(try ReminderToolsShared.parsePriority(0) == 0)
        #expect(try ReminderToolsShared.parsePriority(1) == 1)
        #expect(try ReminderToolsShared.parsePriority(5) == 5)
        #expect(try ReminderToolsShared.parsePriority(9) == 9)

        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority("urgent") }
        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority(-1) }
        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority(3) }
        #expect(throws: NSError.self) { try ReminderToolsShared.parsePriority(true) }
    }

    @Test
    func `priorityLabel covers EKReminder priority bands`() {
        #expect(ReminderToolsShared.priorityLabel(0) == String(localized: "None"))
        #expect(ReminderToolsShared.priorityLabel(1) == String(localized: "High"))
        #expect(ReminderToolsShared.priorityLabel(4) == String(localized: "High"))
        #expect(ReminderToolsShared.priorityLabel(5) == String(localized: "Medium"))
        #expect(ReminderToolsShared.priorityLabel(6) == String(localized: "Low"))
        #expect(ReminderToolsShared.priorityLabel(9) == String(localized: "Low"))
        #expect(ReminderToolsShared.priorityLabel(99) == "99")
        #expect(ReminderToolsShared.priorityLabel(-1) == "-1")
    }

    // MARK: - Catalog & list matching

    @Test
    func `formatListCatalog marks default list and handles empty`() {
        let catalog = ReminderToolsShared.formatListCatalog([
            .init(title: "Inbox", isDefault: true),
            .init(title: "Work", isDefault: false),
        ])
        #expect(catalog.contains("Inbox (\(String(localized: "default")))"))
        #expect(catalog.contains("Work"))

        let empty = ReminderToolsShared.formatListCatalog([])
        #expect(empty == String(localized: "Reminders lists: none"))
    }

    @Test
    func `matchCalendarTitle returns useDefault for empty or whitespace names`() {
        #expect(ReminderToolsShared.matchCalendarTitle("", in: ["Inbox"]) == .useDefault)
        #expect(ReminderToolsShared.matchCalendarTitle("   ", in: ["Inbox"]) == .useDefault)
    }

    @Test
    func `matchCalendarTitle matches case-insensitively and trims whitespace`() {
        let titles = ["Inbox", "Work", "Personal"]
        #expect(ReminderToolsShared.matchCalendarTitle("work", in: titles) == .matched(1))
        #expect(ReminderToolsShared.matchCalendarTitle("WORK", in: titles) == .matched(1))
        #expect(ReminderToolsShared.matchCalendarTitle("  Personal  ", in: titles) == .matched(2))
    }

    @Test
    func `matchCalendarTitle reports notFound for non-empty unknown names`() {
        #expect(ReminderToolsShared.matchCalendarTitle("typo", in: ["Inbox", "Work"]) == .notFound)
        #expect(ReminderToolsShared.matchCalendarTitle("Inbox", in: []) == .notFound)
    }

    @Test
    func `listNotFoundError carries the user-supplied name and available lists`() {
        let error = ReminderToolsShared.listNotFoundError("My Made-Up List", availableNames: ["Work", "Inbox"])
        #expect(error.domain == ReminderToolsShared.errorDomain)
        #expect(error.code == 404)
        let description = error.localizedDescription
        #expect(description.contains("My Made-Up List"))
        #expect(description.contains("Inbox"))
        #expect(description.contains("Work"))
    }

    @Test
    func `authorizationDeniedError uses the shared error domain`() {
        let error = ReminderToolsShared.authorizationDeniedError()
        #expect(error.domain == ReminderToolsShared.errorDomain)
        #expect(error.code == 403)
        #expect(!error.localizedDescription.isEmpty)
    }

    // MARK: - MTAddReminderTool.parse

    @Test
    func `add reminder parses alert_date semantic priority and optional fields`() throws {
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))

        let request = try MTAddReminderTool.parse(
            ModelToolArguments(object: [
                "title": "Submit expense report",
                "notes": "Include hotel receipts",
                "due_date": "2026-12-15",
                "alert_date": "2026-12-15 09:00",
                "priority": "high",
                "list_name": "Work",
            ]),
            calendar: shanghai,
        )
        #expect(request.title == "Submit expense report")
        #expect(request.notes == "Include hotel receipts")
        #expect(request.dueDateComponents?.day == 15)
        #expect(request.dueDateComponents?.hour == nil)
        #expect(request.alertDate != nil)
        #expect(request.priority == 1)
        #expect(request.listName == "Work")

        let summary = request.summaryLines(calendar: shanghai, locale: Locale(identifier: "en_US")).joined(separator: "\n")
        #expect(summary.contains("Submit expense report"))
        #expect(summary.contains("Work"))
        #expect(summary.contains(String(localized: "High")))
    }

    // MARK: - MTQueryReminderTool

    @Test
    func `matchesQuery filters by title and notes case-insensitively`() {
        #expect(MTQueryReminderTool.matchesQuery(nil, title: "Milk", notes: nil))
        #expect(MTQueryReminderTool.matchesQuery("milk", title: "Buy Milk", notes: nil))
        #expect(MTQueryReminderTool.matchesQuery("organic", title: "Buy Milk", notes: "Organic 2L"))
        #expect(!MTQueryReminderTool.matchesQuery("bread", title: "Buy Milk", notes: "Organic 2L"))
    }

    @Test
    func `parseRange returns empty range when both bounds are blank`() throws {
        let range = try MTQueryReminderTool.parseRange(prefix: "due", startString: "", endString: "")
        #expect(!range.isActive)
        #expect(range.start == nil)
        #expect(range.end == nil)
    }

    @Test
    func `parseRange accepts a single-sided range`() throws {
        let lowerOnly = try MTQueryReminderTool.parseRange(
            prefix: "due",
            startString: "2026-05-01T00:00:00Z",
            endString: "",
        )
        #expect(lowerOnly.isActive)
        #expect(lowerOnly.start != nil)
        #expect(lowerOnly.end == nil)

        let upperOnly = try MTQueryReminderTool.parseRange(
            prefix: "due",
            startString: "",
            endString: "2026-05-30T00:00:00Z",
        )
        #expect(upperOnly.isActive)
        #expect(upperOnly.start == nil)
        #expect(upperOnly.end != nil)
    }

    @Test
    func `parseRange rejects malformed dates, inverted ranges, and spans over 365 days`() {
        #expect(throws: NSError.self) {
            try MTQueryReminderTool.parseRange(prefix: "due", startString: "yesterday", endString: "")
        }
        #expect(throws: NSError.self) {
            try MTQueryReminderTool.parseRange(prefix: "alert", startString: "", endString: "tomorrow-ish")
        }
        #expect(throws: NSError.self) {
            try MTQueryReminderTool.parseRange(
                prefix: "due",
                startString: "2026-05-30T00:00:00Z",
                endString: "2026-05-01T00:00:00Z",
            )
        }
        #expect(throws: NSError.self) {
            try MTQueryReminderTool.parseRange(
                prefix: "completed",
                startString: "2025-01-01T00:00:00Z",
                endString: "2026-06-01T00:00:00Z",
            )
        }
    }

    @Test
    func `parseRange allows exactly 365 days`() throws {
        let range = try MTQueryReminderTool.parseRange(
            prefix: "completed",
            startString: "2026-01-01T00:00:00Z",
            endString: "2027-01-01T00:00:00Z",
        )
        #expect(range.isActive)
    }

    @Test
    func `DateRange contains reflects bound semantics`() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let start = formatter.date(from: "2026-05-11T00:00:00Z")!
        let end = formatter.date(from: "2026-05-12T00:00:00Z")!
        let mid = formatter.date(from: "2026-05-11T12:00:00Z")!
        let before = formatter.date(from: "2026-05-10T23:59:59Z")!
        let after = formatter.date(from: "2026-05-12T00:00:01Z")!

        let bounded = MTQueryReminderTool.DateRange(start: start, end: end)
        #expect(bounded.contains(mid))
        #expect(bounded.contains(start))
        #expect(bounded.contains(end))
        #expect(!bounded.contains(before))
        #expect(!bounded.contains(after))

        let unbounded = MTQueryReminderTool.DateRange(start: nil, end: nil)
        #expect(unbounded.contains(mid))
        #expect(unbounded.contains(before))
        #expect(unbounded.contains(after))
        #expect(!unbounded.isActive)
    }

    // MARK: - MTUpdateReminderTool.parseChanges (partial update semantics)

    @Test
    func `parseChanges leaves omitted and NSNull fields unchanged`() throws {
        let parsed = try MTUpdateReminderTool.parseChanges(from: [
            "reminder_id": "id-1",
            "notes": NSNull(),
            "due_date": NSNull(),
            "alert_date": NSNull(),
            "priority": NSNull(),
            "completed": NSNull(),
        ])
        #expect(parsed.isEmpty)
        #expect(parsed.newTitle == nil)
        #expect(parsed.notes == .unchanged)
        #expect(parsed.dueDate == .unchanged)
        #expect(parsed.alertDate == .unchanged)
        #expect(parsed.priority == .unchanged)
        #expect(parsed.newListName == nil)
        #expect(parsed.completed == nil)
    }

    @Test
    func `parseChanges treats empty strings as clear on clearable fields and none clears priority`() throws {
        let parsed = try MTUpdateReminderTool.parseChanges(from: [
            "reminder_id": "id-1",
            "notes": "",
            "due_date": "",
            "alert_date": "",
            "priority": "none",
        ])
        #expect(parsed.notes == .clear)
        #expect(parsed.dueDate == .clear)
        #expect(parsed.alertDate == .clear)
        #expect(parsed.priority == .clear)
        #expect(!parsed.isEmpty)

        let emptyPriority = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "priority": ""])
        #expect(emptyPriority.priority == .clear)
    }

    @Test
    func `parseChanges captures semantic priority, legacy integer priority, alert_date, and completed`() throws {
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))

        let parsed = try MTUpdateReminderTool.parseChanges(
            from: [
                "reminder_id": "id-1",
                "title": "Buy oat milk",
                "notes": "2L whole",
                "due_date": "2026-05-12 09:00",
                "alert_date": "2026-05-12 08:30",
                "priority": "medium",
                "list_name": "Groceries",
                "completed": true,
            ],
            calendar: shanghai,
        )
        #expect(parsed.newTitle == "Buy oat milk")
        #expect(parsed.notes == .set("2L whole"))
        if case let .set(due) = parsed.dueDate {
            #expect(!due.isDateOnly)
        } else {
            Issue.record("Expected dueDate to be set")
        }
        if case let .set(alert) = parsed.alertDate {
            #expect(!alert.isDateOnly)
        } else {
            Issue.record("Expected alertDate to be set")
        }
        #expect(parsed.priority == .set(5))
        #expect(parsed.newListName == "Groceries")
        #expect(parsed.completed == true)
        #expect(!parsed.isCompletionOnly)

        let legacy = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "priority": 1])
        #expect(legacy.priority == .set(1))
    }

    @Test
    func `parseChanges rejects empty title, empty list_name, malformed dates, and non-bool completed`() {
        #expect(throws: NSError.self) {
            try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "title": ""])
        }
        #expect(throws: NSError.self) {
            try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "list_name": "   "])
        }
        #expect(throws: NSError.self) {
            try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "due_date": "next tuesday"])
        }
        #expect(throws: NSError.self) {
            try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "alert_date": "later"])
        }
        #expect(throws: NSError.self) {
            try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "completed": "yes"])
        }
    }

    // MARK: - MTUpdateReminderTool approval summaries

    @Test
    func `completion-only update renders Mark as Done or Mark as Not Done with title`() throws {
        let doneChanges = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "completed": true])
        #expect(doneChanges.isCompletionOnly)
        let doneSummary = MTUpdateReminderTool.approvalSummaryText(
            for: doneChanges,
            current: .init(title: "Pay electricity bill"),
        )
        #expect(doneSummary == "\(String(localized: "Mark as Done"))\nPay electricity bill")

        let undoneChanges = try MTUpdateReminderTool.parseChanges(from: ["reminder_id": "id-1", "completed": false])
        let undoneSummary = MTUpdateReminderTool.approvalSummaryText(
            for: undoneChanges,
            current: .init(title: "Pay electricity bill"),
        )
        #expect(undoneSummary == "\(String(localized: "Mark as Not Done"))\nPay electricity bill")
    }

    @Test
    func `summarizeChanges renders cleared sentinels and formatted local dates`() throws {
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))

        let clearedChanges = MTUpdateReminderTool.ParsedChanges(
            notes: .clear,
            dueDate: .clear,
            alertDate: .clear,
            priority: .clear,
        )
        let clearedLines = MTUpdateReminderTool.summarizeChanges(
            clearedChanges,
            current: .init(title: "Existing"),
            calendar: shanghai,
        )
        #expect(clearedLines.count == 4)
        let cleared = String(localized: "(cleared)")
        #expect(clearedLines.allSatisfy { $0.contains(cleared) })

        let setChanges = try MTUpdateReminderTool.parseChanges(
            from: [
                "reminder_id": "id-1",
                "title": "Buy oat milk",
                "notes": "2L whole",
                "due_date": "2026-05-12T09:00:00Z",
                "priority": "high",
                "list_name": "Groceries",
            ],
            calendar: shanghai,
        )
        let lines = MTUpdateReminderTool.summarizeChanges(
            setChanges,
            current: .init(title: "Buy milk", priority: 9, listName: "Inbox"),
            calendar: shanghai,
            locale: Locale(identifier: "en_US"),
        )
        #expect(lines.count == 5)
        #expect(lines.contains { $0.contains("Buy milk") && $0.contains("Buy oat milk") })
        #expect(lines.contains { $0.contains("2L whole") })
        // Formatted local date, NOT raw ISO UTC string
        #expect(lines.allSatisfy { !$0.contains("2026-05-12T09:00:00Z") })
        #expect(lines.contains { $0.contains("May 12, 2026") })
        #expect(lines.contains { $0.contains(String(localized: "Low")) && $0.contains(String(localized: "High")) })
        #expect(lines.contains { $0.contains("Inbox") && $0.contains("Groceries") })
    }
}
