import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTQueryReminderTool: ReminderModelTool, @unchecked Sendable {
    struct DateRange {
        let start: Date?
        let end: Date?
        var isActive: Bool { start != nil || end != nil }

        func contains(_ date: Date) -> Bool {
            if let start, date < start { return false }
            if let end, date > end { return false }
            return true
        }
    }

    var toolName: String { "query_reminders" }
    var toolDescription: String {
        "Query reminders by completion status, list name, text search, and optional date ranges over due date, alarm time, and completion date.\nResults always include the list of available Reminders lists and reminder IDs for updating or deleting reminders.\nOmit any filter you do not need. Active date ranges are ANDed (max 365 days each) and accept local YYYY-MM-DD, YYYY-MM-DD HH:mm, or ISO 8601."
    }
    var parameters: [ModelToolParameter] {
        [
            .choices("status", ["incomplete", "completed", "all"], "Which reminders to return (default: \"incomplete\")."),
            .str("list_name", "Filter to one Reminders list by name (case-insensitive). Omit to search all lists."),
            .str("query", "Case-insensitive text filter matching title or notes."),
            .str("due_start_date", "Due date lower bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("due_end_date", "Due date upper bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("alert_start_date", "Alarm time lower bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("alert_end_date", "Alarm time upper bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("completed_start_date", "Completion date lower bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("completed_end_date", "Completion date upper bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("checklist", "Query Reminders", "Allows LLM to read your reminders.", "wiki.qaq.ModelTools.QueryReminderTool.enabled")
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        try arguments.requireObject()
        let status = arguments.nonEmptyString("status")?.lowercased() ?? "incomplete"
        guard ["incomplete", "completed", "all"].contains(status) else {
            throw ModelToolError.invalidArguments(String(localized: "Invalid status. Use \"incomplete\", \"completed\", or \"all\"."))
        }
        let listName = arguments.nonEmptyString("list_name") ?? ""
        let query = arguments.nonEmptyString("query")
        let due = try Self.parseRange(prefix: "due", startString: arguments.string("due_start_date") ?? "", endString: arguments.string("due_end_date") ?? "")
        let alert = try Self.parseRange(prefix: "alert", startString: arguments.string("alert_start_date") ?? "", endString: arguments.string("alert_end_date") ?? "")
        let completed = try Self.parseRange(prefix: "completed", startString: arguments.string("completed_start_date") ?? "", endString: arguments.string("completed_end_date") ?? "")

        try await ReminderToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let calendars = try listName.isEmpty ? nil : [ReminderToolsShared.resolveCalendarRequiringName(named: listName, eventStore: eventStore)]
        let catalog = ReminderToolsShared.listSummaries(in: eventStore)
        let predicate: NSPredicate = switch status {
        case "completed": eventStore.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: calendars)
        case "all": eventStore.predicateForReminders(in: calendars)
        default: eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
        }
        let text = await withCheckedContinuation { continuation in
            eventStore.fetchReminders(matching: predicate) { reminders in
                let filtered = (reminders ?? []).filter { reminder in
                    Self.matchesQuery(query, title: reminder.title, notes: reminder.notes)
                        && (!due.isActive || (ReminderToolsShared.dueDate(of: reminder).map(due.contains) ?? false))
                        && (!alert.isActive || (reminder.alarms ?? []).compactMap(\.absoluteDate).contains(where: alert.contains))
                        && (!completed.isActive || (reminder.completionDate.map(completed.contains) ?? false))
                }
                continuation.resume(returning: ReminderToolsShared.formatReminders(filtered, catalog: catalog))
            }
        }
        return ModelToolOutput(text: text)
    }

    static func matchesQuery(_ query: String?, title: String?, notes: String?) -> Bool {
        EventKitToolsShared.matchesQuery(query, fields: [title, notes])
    }

    static func parseRange(prefix: String, startString: String, endString: String, calendar: Calendar = .current) throws -> DateRange {
        let start = try startString.nilIfEmpty.map { raw -> Date in
            guard let date = ModelToolDateParser.localDayStart(from: raw, calendar: calendar) else { throw ModelToolDateParser.invalidDateError(field: "\(prefix)_start_date") }
            return date
        }
        let end = try endString.nilIfEmpty.map { raw -> Date in
            guard let date = ModelToolDateParser.localDayInclusiveEnd(from: raw, calendar: calendar) else { throw ModelToolDateParser.invalidDateError(field: "\(prefix)_end_date") }
            return date
        }
        if let start, let end {
            if end < start { throw ModelToolError.invalidArguments("\(prefix): " + String(localized: "start_date must be on or before end_date.")) }
            if (calendar.dateComponents([.day], from: start, to: end).day ?? 0) > 365 {
                throw ModelToolError.invalidArguments("\(prefix): " + String(localized: "Date range cannot exceed 365 days"))
            }
        }
        return DateRange(start: start, end: end)
    }
}
