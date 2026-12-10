//
//  MTQueryReminderTool.swift
//  FlowDown
//
//  Created by XZB-1248 on 5/10/26.
//

import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTQueryReminderTool: ConfigurableModelTool, @unchecked Sendable {
    var interfaceName: String {
        String(localized: "Query Reminders")
    }

    var argumentOrder: [String] {
        [
            "status",
            "list_name",
            "query",
            "due_start_date",
            "due_end_date",
            "alert_start_date",
            "alert_end_date",
            "completed_start_date",
            "completed_end_date",
        ]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "query_reminders",
            description: """
            Query reminders by completion status, list name, text search, and optional date ranges over due date, alarm time, and completion date.
            Results always include the list of available Reminders lists and reminder IDs for updating or deleting reminders.
            Omit any filter you do not need. Active date ranges are ANDed (max 365 days each) and accept local YYYY-MM-DD, YYYY-MM-DD HH:mm, or ISO 8601.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "status": [
                        "type": "string",
                        "enum": ["incomplete", "completed", "all"],
                        "description": "Which reminders to return (default: \"incomplete\").",
                    ],
                    "list_name": [
                        "type": "string",
                        "description": "Filter to one Reminders list by name (case-insensitive). Omit to search all lists.",
                    ],
                    "query": [
                        "type": "string",
                        "description": "Case-insensitive text filter matching title or notes.",
                    ],
                    "due_start_date": [
                        "type": "string",
                        "description": "Due date lower bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "due_end_date": [
                        "type": "string",
                        "description": "Due date upper bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "alert_start_date": [
                        "type": "string",
                        "description": "Alarm time lower bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "alert_end_date": [
                        "type": "string",
                        "description": "Alarm time upper bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "completed_start_date": [
                        "type": "string",
                        "description": "Completion date lower bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "completed_end_date": [
                        "type": "string",
                        "description": "Completion date upper bound. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                ],
                "required": [],
                "additionalProperties": false,
            ],
            strict: false,
        )
    }

    static var controlObject: ConfigurableObject {
        .init(
            icon: "checklist",
            title: "Query Reminders",
            explain: "Allows LLM to read your reminders.",
            key: "wiki.qaq.ModelTools.QueryReminderTool.enabled",
            defaultValue: true,
            annotation: .toggle,
        )
    }

    var access: ModelToolAccess {
        .privateData
    }

    var group: ModelToolGroup? {
        .reminders
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        guard arguments.object != nil else {
            throw ModelToolError.invalidArguments(String(localized: "Invalid input parameters"))
        }

        let status = try Self.parseStatus(arguments.nonEmptyString("status"))
        let listName = arguments.nonEmptyString("list_name") ?? ""
        let query = arguments.nonEmptyString("query")

        let dueRange = try Self.parseRange(
            prefix: "due",
            startString: arguments.optionalString("due_start_date") ?? "",
            endString: arguments.optionalString("due_end_date") ?? "",
        )
        let alertRange = try Self.parseRange(
            prefix: "alert",
            startString: arguments.optionalString("alert_start_date") ?? "",
            endString: arguments.optionalString("alert_end_date") ?? "",
        )
        let completedRange = try Self.parseRange(
            prefix: "completed",
            startString: arguments.optionalString("completed_start_date") ?? "",
            endString: arguments.optionalString("completed_end_date") ?? "",
        )

        try await ReminderToolsShared.requireAccess()

        let eventStore = EKEventStore()
        let calendars: [EKCalendar]? = if listName.isEmpty {
            nil
        } else {
            try [ReminderToolsShared.resolveCalendarRequiringName(
                named: listName,
                eventStore: eventStore,
            )]
        }
        let catalog = ReminderToolsShared.listSummaries(in: eventStore)

        let result = await fetchReminders(
            eventStore: eventStore,
            calendars: calendars,
            status: status,
            query: query,
            due: dueRange,
            alert: alertRange,
            completed: completedRange,
            catalog: catalog,
        )
        return ModelToolOutput(text: result)
    }

    static func parseStatus(_ raw: String?) throws -> String {
        guard let raw, !raw.isEmpty else { return "incomplete" }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["incomplete", "completed", "all"].contains(normalized) else {
            throw ModelToolError.invalidArguments(
                String(localized: "Invalid status. Use \"incomplete\", \"completed\", or \"all\"."),
            )
        }
        return normalized
    }

    static func matchesQuery(_ query: String?, title: String?, notes: String?) -> Bool {
        guard let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        return [title, notes].contains { field in
            guard let field, !field.isEmpty else { return false }
            return field.localizedCaseInsensitiveContains(trimmed)
        }
    }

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

    static func parseRange(
        prefix: String,
        startString: String,
        endString: String,
        calendar: Calendar = .current,
    ) throws -> DateRange {
        let trimmedStart = startString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEnd = endString.trimmingCharacters(in: .whitespacesAndNewlines)

        let start: Date?
        if trimmedStart.isEmpty {
            start = nil
        } else {
            guard let parsed = ModelToolDateParser.localDayStart(from: trimmedStart, calendar: calendar) else {
                throw ModelToolDateParser.invalidDateError(field: "\(prefix)_start_date")
            }
            start = parsed
        }

        let end: Date?
        if trimmedEnd.isEmpty {
            end = nil
        } else {
            guard let parsed = ModelToolDateParser.localDayInclusiveEnd(from: trimmedEnd, calendar: calendar) else {
                throw ModelToolDateParser.invalidDateError(field: "\(prefix)_end_date")
            }
            end = parsed
        }

        if let start, let end {
            if end < start {
                throw ModelToolError.invalidArguments(
                    "\(prefix): " + String(localized: "start_date must be on or before end_date."),
                )
            }
            let days = calendar.dateComponents([.day], from: start, to: end).day ?? 0
            if days > 365 {
                throw ModelToolError.invalidArguments(
                    "\(prefix): " + String(localized: "Date range cannot exceed 365 days"),
                )
            }
        }

        return DateRange(start: start, end: end)
    }

    /// The matching reminders, formatted for the model.
    private func fetchReminders(
        eventStore: EKEventStore,
        calendars: [EKCalendar]?,
        status: String,
        query: String?,
        due: DateRange,
        alert: DateRange,
        completed: DateRange,
        catalog: [ReminderToolsShared.ReminderListSummary],
    ) async -> String {
        let predicate: NSPredicate
        switch status {
        case "completed":
            predicate = eventStore.predicateForCompletedReminders(
                withCompletionDateStarting: nil,
                ending: nil,
                calendars: calendars,
            )
        case "all":
            predicate = eventStore.predicateForReminders(in: calendars)
        default:
            predicate = eventStore.predicateForIncompleteReminders(
                withDueDateStarting: nil,
                ending: nil,
                calendars: calendars,
            )
        }

        return await withCheckedContinuation { continuation in
            eventStore.fetchReminders(matching: predicate) { reminders in
                let filtered = Self.applyFilters(
                    reminders ?? [],
                    query: query,
                    due: due,
                    alert: alert,
                    completed: completed,
                )
                continuation.resume(returning: ReminderToolsShared.formatReminders(filtered, catalog: catalog))
            }
        }
    }

    static func applyDateFilters(
        _ reminders: [EKReminder],
        due: DateRange,
        alert: DateRange,
        completed: DateRange,
    ) -> [EKReminder] {
        applyFilters(reminders, query: nil, due: due, alert: alert, completed: completed)
    }

    static func applyFilters(
        _ reminders: [EKReminder],
        query: String?,
        due: DateRange,
        alert: DateRange,
        completed: DateRange,
    ) -> [EKReminder] {
        reminders.filter { reminder in
            if !matchesQuery(query, title: reminder.title, notes: reminder.notes) {
                return false
            }
            if due.isActive {
                guard let date = ReminderToolsShared.dueDate(of: reminder),
                      due.contains(date)
                else { return false }
            }
            if alert.isActive {
                let alarmDates = (reminder.alarms ?? []).compactMap(\.absoluteDate)
                guard alarmDates.contains(where: alert.contains) else { return false }
            }
            if completed.isActive {
                guard let date = reminder.completionDate, completed.contains(date) else { return false }
            }
            return true
        }
    }
}
