//
//  MTAddReminderTool.swift
//  FlowDown
//
//  Created by XZB-1248 on 5/10/26.
//

import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTAddReminderTool: ConfigurableModelTool, @unchecked Sendable {
    /// The reminder a call asks for.
    struct Request: Equatable {
        let title: String
        let notes: String?
        let dueDateComponents: DateComponents?
        let alertDate: Date?
        let priority: Int
        let listName: String?

        /// The lines that describe the reminder on the approval card.
        func summaryLines(calendar: Calendar = .current, locale: Locale = .current) -> [String] {
            var lines = [String(localized: "Title: \(title)")]
            if let notes, !notes.isEmpty {
                lines.append(String(localized: "Notes: \(notes)"))
            }
            if let dueDateComponents, let dueDate = calendar.date(from: dueDateComponents) {
                let isDateOnly = dueDateComponents.hour == nil
                let formatted = ModelToolDateParser.formatDisplayDate(
                    dueDate,
                    isDateOnly: isDateOnly,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                lines.append(String(localized: "Due: \(formatted)"))
            }
            if let alertDate {
                let formatted = ModelToolDateParser.formatDisplayDate(
                    alertDate,
                    isDateOnly: false,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                lines.append(String(localized: "Alert: \(formatted)"))
            }
            if priority != 0 {
                lines.append(String(localized: "Priority: \(ReminderToolsShared.priorityLabel(priority))"))
            }
            if let listName, !listName.isEmpty {
                lines.append(String(localized: "List: \(listName)"))
            }
            return lines
        }
    }

    var interfaceName: String {
        String(localized: "Add to Reminders")
    }

    var argumentOrder: [String] {
        ["title", "notes", "due_date", "alert_date", "priority", "list_name"]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "add_reminder",
            description: """
            Create a reminder. Dates accept local YYYY-MM-DD (all-day due date), local YYYY-MM-DD HH:mm, or ISO 8601.
            Omit optional fields you do not need.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "title": [
                        "type": "string",
                        "description": "Reminder title, non-empty.",
                    ],
                    "notes": [
                        "type": "string",
                        "description": "Optional notes.",
                    ],
                    "due_date": [
                        "type": "string",
                        "description": "Due date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "alert_date": [
                        "type": "string",
                        "description": "Alarm date and time. Accepts YYYY-MM-DD HH:mm (local time), YYYY-MM-DD, or ISO 8601.",
                    ],
                    "priority": [
                        "type": "string",
                        "enum": ["none", "low", "medium", "high"],
                        "description": "Priority level: \"none\", \"low\", \"medium\", or \"high\".",
                    ],
                    "list_name": [
                        "type": "string",
                        "description": "Reminders list to add to (case-insensitive). Defaults to the user's default list.",
                    ],
                ],
                "required": ["title"],
                "additionalProperties": false,
            ],
            strict: false,
        )
    }

    static var controlObject: ConfigurableObject {
        .init(
            icon: "checklist",
            title: "Add to Reminders",
            explain: "Allows LLM to create reminders in your system Reminders.",
            key: "wiki.qaq.ModelTools.AddReminderTool.enabled",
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

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments) else { return nil }
        return request.summaryLines().joined(separator: "\n")
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await ReminderToolsShared.requireAccess()

        let eventStore = EKEventStore()
        let reminder = EKReminder(eventStore: eventStore)
        reminder.title = request.title
        if let notes = request.notes, !notes.isEmpty { reminder.notes = notes }
        if let dueDateComponents = request.dueDateComponents {
            reminder.dueDateComponents = dueDateComponents
        }
        if let alertDate = request.alertDate {
            reminder.addAlarm(EKAlarm(absoluteDate: alertDate))
        }
        if request.priority != 0 { reminder.priority = request.priority }
        reminder.calendar = try ReminderToolsShared.resolveCalendarRequiringName(
            named: request.listName ?? "",
            eventStore: eventStore,
        )
        do {
            try eventStore.save(reminder, commit: true)
        } catch {
            throw ModelToolError.failure(
                String(localized: "Failed to add reminder: \(error.localizedDescription)"),
            )
        }

        let id = reminder.calendarItemIdentifier
        return ModelToolOutput(text: String(localized: "Reminder added: \(request.title) [id: \(id)]"))
    }

    static func parse(
        _ arguments: ModelToolArguments,
        calendar: Calendar = .current,
    ) throws -> Request {
        guard let title = arguments.nonEmptyString("title") else {
            throw ModelToolError.invalidArguments(String(localized: "A non-empty title is required."))
        }

        let notes = arguments.nonEmptyString("notes")
        let listName = arguments.nonEmptyString("list_name")

        let dueDateComponents: DateComponents?
        if let dueDateString = arguments.nonEmptyString("due_date") {
            guard let components = ModelToolDateParser.dueDateComponents(from: dueDateString, calendar: calendar) else {
                throw ModelToolDateParser.invalidDateError(field: "due_date")
            }
            dueDateComponents = components
        } else {
            dueDateComponents = nil
        }

        let alertDate: Date?
        if let alertDateString = arguments.nonEmptyString("alert_date") {
            guard let parsed = ModelToolDateParser.parse(alertDateString, calendar: calendar) else {
                throw ModelToolDateParser.invalidDateError(field: "alert_date")
            }
            alertDate = parsed.date
        } else {
            alertDate = nil
        }

        let priority: Int
        if arguments.hasKey("priority"), let rawPriority = arguments["priority"] {
            priority = try ReminderToolsShared.parsePriority(rawPriority)
        } else {
            priority = 0
        }

        return Request(
            title: title,
            notes: notes,
            dueDateComponents: dueDateComponents,
            alertDate: alertDate,
            priority: priority,
            listName: listName,
        )
    }
}
