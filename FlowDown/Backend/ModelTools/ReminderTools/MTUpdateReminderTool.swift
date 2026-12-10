//
//  MTUpdateReminderTool.swift
//  FlowDown
//
//  Created by XZB-1248 on 5/10/26.
//

import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTUpdateReminderTool: ConfigurableModelTool, @unchecked Sendable {
    enum FieldUpdate<Value: Equatable>: Equatable {
        case unchanged
        case clear
        case set(Value)
    }

    struct ParsedChanges: Equatable {
        var newTitle: String?
        var notes: FieldUpdate<String> = .unchanged
        var dueDate: FieldUpdate<ModelToolDateParser.ParsedDate> = .unchanged
        var alertDate: FieldUpdate<ModelToolDateParser.ParsedDate> = .unchanged
        var priority: FieldUpdate<Int> = .unchanged
        var newListName: String?
        var completed: Bool?

        var isEmpty: Bool {
            newTitle == nil
                && notes == .unchanged
                && dueDate == .unchanged
                && alertDate == .unchanged
                && priority == .unchanged
                && newListName == nil
                && completed == nil
        }

        var isCompletionOnly: Bool {
            completed != nil
                && newTitle == nil
                && notes == .unchanged
                && dueDate == .unchanged
                && alertDate == .unchanged
                && priority == .unchanged
                && newListName == nil
        }
    }

    struct Request: Equatable {
        let reminderId: String
        let changes: ParsedChanges
    }

    struct ReminderSnapshot: Equatable {
        let title: String?
        let notes: String?
        let dueDate: Date?
        let dueIsDateOnly: Bool
        let alertDate: Date?
        let priority: Int
        let listName: String?
        let isCompleted: Bool

        init(
            title: String? = nil,
            notes: String? = nil,
            dueDate: Date? = nil,
            dueIsDateOnly: Bool = false,
            alertDate: Date? = nil,
            priority: Int = 0,
            listName: String? = nil,
            isCompleted: Bool = false,
        ) {
            self.title = title
            self.notes = notes
            self.dueDate = dueDate
            self.dueIsDateOnly = dueIsDateOnly
            self.alertDate = alertDate
            self.priority = priority
            self.listName = listName
            self.isCompleted = isCompleted
        }

        init(reminder: EKReminder) {
            title = reminder.title
            notes = reminder.notes
            dueDate = ReminderToolsShared.dueDate(of: reminder)
            dueIsDateOnly = reminder.dueDateComponents?.hour == nil
            alertDate = (reminder.alarms ?? []).compactMap(\.absoluteDate).first
            priority = reminder.priority
            listName = reminder.calendar?.title
            isCompleted = reminder.isCompleted
        }
    }

    var interfaceName: String {
        String(localized: "Update Reminder")
    }

    var argumentOrder: [String] {
        ["reminder_id", "title", "notes", "due_date", "alert_date", "priority", "list_name", "completed"]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "update_reminder",
            description: """
            Update a reminder or mark it completed / uncompleted; get reminder_id from query_reminders first.
            Omit any field to leave it unchanged. Pass an empty string "" for notes, due_date, or alert_date to clear it, or priority="none" to clear priority.
            Dates accept local YYYY-MM-DD, YYYY-MM-DD HH:mm, or ISO 8601.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "reminder_id": [
                        "type": "string",
                        "description": "calendarItemIdentifier from query_reminders.",
                    ],
                    "title": [
                        "type": "string",
                        "description": "New title (must be non-empty if provided).",
                    ],
                    "notes": [
                        "type": "string",
                        "description": "New notes, or empty string \"\" to clear.",
                    ],
                    "due_date": [
                        "type": "string",
                        "description": "New due date (YYYY-MM-DD, YYYY-MM-DD HH:mm, or ISO 8601), or empty string \"\" to clear.",
                    ],
                    "alert_date": [
                        "type": "string",
                        "description": "New alarm date/time (YYYY-MM-DD HH:mm, YYYY-MM-DD, or ISO 8601), or empty string \"\" to clear all alarms.",
                    ],
                    "priority": [
                        "type": "string",
                        "enum": ["none", "low", "medium", "high"],
                        "description": "New priority: \"none\" clears priority; \"low\", \"medium\", or \"high\" sets it.",
                    ],
                    "list_name": [
                        "type": "string",
                        "description": "Move reminder to this existing Reminders list (case-insensitive).",
                    ],
                    "completed": [
                        "type": "boolean",
                        "description": "true marks the reminder completed; false marks it uncompleted.",
                    ],
                ],
                "required": ["reminder_id"],
                "additionalProperties": false,
            ],
            strict: false,
        )
    }

    static var controlObject: ConfigurableObject {
        .init(
            icon: "checklist",
            title: "Update Reminder",
            explain: "Allows LLM to modify reminders, including marking them as complete.",
            key: "wiki.qaq.ModelTools.UpdateReminderTool.enabled",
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
        return ReminderToolsShared.withExistingReminder(id: request.reminderId) { reminder in
            let snapshot = ReminderSnapshot(reminder: reminder)
            return Self.approvalSummaryText(for: request.changes, current: snapshot)
        }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await ReminderToolsShared.requireAccess()

        let eventStore = EKEventStore()
        let reminder = try ReminderToolsShared.requireReminder(id: request.reminderId, eventStore: eventStore)

        let changes = request.changes
        guard !changes.isEmpty else {
            return ModelToolOutput(text: String(localized: "No changes specified; reminder left untouched."))
        }

        try Self.apply(changes, to: reminder, eventStore: eventStore)
        do {
            try eventStore.save(reminder, commit: true)
        } catch {
            throw ModelToolError.failure(
                String(localized: "Failed to update reminder: \(error.localizedDescription)"),
            )
        }

        let title = ReminderToolsShared.displayTitle(of: reminder)
        if changes.isCompletionOnly, let completed = changes.completed {
            let message = completed
                ? String(localized: "Reminder marked completed: \(title)")
                : String(localized: "Reminder marked uncompleted: \(title)")
            return ModelToolOutput(text: message)
        }

        return ModelToolOutput(text: String(localized: "Reminder updated: \(title)"))
    }

    /// Writes `changes` onto `reminder` without saving it. Throws when the
    /// new list name matches no Reminders list.
    static func apply(
        _ changes: ParsedChanges,
        to reminder: EKReminder,
        eventStore: EKEventStore,
        calendar: Calendar = .current,
    ) throws {
        if let newTitle = changes.newTitle {
            reminder.title = newTitle
        }

        switch changes.notes {
        case .unchanged:
            break
        case .clear:
            reminder.notes = nil
        case let .set(value):
            reminder.notes = value
        }

        switch changes.dueDate {
        case .unchanged:
            break
        case .clear:
            reminder.dueDateComponents = nil
        case let .set(parsed):
            if parsed.isDateOnly {
                reminder.dueDateComponents = calendar.dateComponents([.year, .month, .day], from: parsed.date)
            } else {
                reminder.dueDateComponents = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: parsed.date)
            }
        }

        switch changes.alertDate {
        case .unchanged:
            break
        case .clear:
            for alarm in reminder.alarms ?? [] {
                reminder.removeAlarm(alarm)
            }
        case let .set(parsed):
            for alarm in reminder.alarms ?? [] {
                reminder.removeAlarm(alarm)
            }
            reminder.addAlarm(EKAlarm(absoluteDate: parsed.date))
        }

        switch changes.priority {
        case .unchanged:
            break
        case .clear:
            reminder.priority = 0
        case let .set(value):
            reminder.priority = value
        }

        if let newListName = changes.newListName {
            reminder.calendar = try ReminderToolsShared.resolveCalendarRequiringName(
                named: newListName,
                eventStore: eventStore,
            )
        }

        if let completed = changes.completed {
            reminder.isCompleted = completed
        }
    }

    static func parse(
        _ arguments: ModelToolArguments,
        calendar: Calendar = .current,
    ) throws -> Request {
        guard let reminderId = arguments.nonEmptyString("reminder_id") else {
            throw ModelToolError.invalidArguments(String(localized: "reminder_id is required."))
        }
        let changes = try parseChanges(from: arguments, calendar: calendar)
        return Request(reminderId: reminderId, changes: changes)
    }

    static func parseChanges(
        from json: [String: Any],
        calendar: Calendar = .current,
    ) throws -> ParsedChanges {
        try parseChanges(from: ModelToolArguments(object: json), calendar: calendar)
    }

    static func parseChanges(
        from arguments: ModelToolArguments,
        calendar: Calendar = .current,
    ) throws -> ParsedChanges {
        guard arguments.object != nil else {
            throw ModelToolError.invalidArguments(String(localized: "Invalid input parameters"))
        }

        var changes = ParsedChanges()

        if arguments.hasKey("title") {
            guard let title = arguments.nonEmptyString("title") else {
                throw ModelToolError.invalidArguments(String(localized: "title cannot be empty."))
            }
            changes.newTitle = title
        }

        if arguments.hasKey("notes") {
            guard let raw = arguments.optionalString("notes") else {
                throw ModelToolError.invalidArguments(String(localized: "notes must be a string."))
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            changes.notes = trimmed.isEmpty ? .clear : .set(raw)
        }

        if arguments.hasKey("due_date") {
            guard let raw = arguments.optionalString("due_date") else {
                throw ModelToolError.invalidArguments(String(localized: "due_date must be a string."))
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                changes.dueDate = .clear
            } else {
                guard let parsed = ModelToolDateParser.parse(trimmed, calendar: calendar) else {
                    throw ModelToolDateParser.invalidDateError(field: "due_date")
                }
                changes.dueDate = .set(parsed)
            }
        }

        if arguments.hasKey("alert_date") {
            guard let raw = arguments.optionalString("alert_date") else {
                throw ModelToolError.invalidArguments(String(localized: "alert_date must be a string."))
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                changes.alertDate = .clear
            } else {
                guard let parsed = ModelToolDateParser.parse(trimmed, calendar: calendar) else {
                    throw ModelToolDateParser.invalidDateError(field: "alert_date")
                }
                changes.alertDate = .set(parsed)
            }
        }

        if arguments.hasKey("priority"), let rawPriority = arguments["priority"] {
            let level = try ReminderToolsShared.parsePriority(rawPriority)
            changes.priority = level == 0 ? .clear : .set(level)
        }

        if arguments.hasKey("list_name") {
            guard let listName = arguments.nonEmptyString("list_name") else {
                throw ModelToolError.invalidArguments(String(localized: "list_name cannot be empty."))
            }
            changes.newListName = listName
        }

        if arguments.hasKey("completed") {
            guard let completed = arguments.optionalBool("completed") else {
                throw ModelToolError.invalidArguments(String(localized: "completed must be a boolean."))
            }
            changes.completed = completed
        }

        return changes
    }

    static func approvalSummaryText(
        for changes: ParsedChanges,
        current: ReminderSnapshot,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> String {
        let title = current.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? current.title!
            : String(localized: "Untitled")

        if changes.isCompletionOnly, let completed = changes.completed {
            let action = completed
                ? String(localized: "Mark as Done")
                : String(localized: "Mark as Not Done")
            return [action, title].joined(separator: "\n")
        }

        let lines = summarizeChanges(changes, current: current, calendar: calendar, locale: locale)
        guard !lines.isEmpty else { return title }
        return title + "\n\n" + lines.joined(separator: "\n")
    }

    static func summarizeChanges(
        _ changes: ParsedChanges,
        current: ReminderSnapshot,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> [String] {
        var lines: [String] = []
        let cleared = String(localized: "(cleared)")

        if let newTitle = changes.newTitle {
            lines.append(String(localized: "Title: \(current.title ?? "-") → \(newTitle)"))
        }

        switch changes.notes {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "Notes → \(cleared)"))
        case let .set(newNotes):
            lines.append(String(localized: "Notes → \(newNotes)"))
        }

        switch changes.dueDate {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "Due → \(cleared)"))
        case let .set(parsed):
            let newText = ModelToolDateParser.formatDisplayDate(
                parsed.date,
                isDateOnly: parsed.isDateOnly,
                locale: locale,
                timeZone: calendar.timeZone,
            )
            if let oldDue = current.dueDate {
                let oldText = ModelToolDateParser.formatDisplayDate(
                    oldDue,
                    isDateOnly: current.dueIsDateOnly,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                lines.append(String(localized: "Due: \(oldText) → \(newText)"))
            } else {
                lines.append(String(localized: "Due → \(newText)"))
            }
        }

        switch changes.alertDate {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "Alert → \(cleared)"))
        case let .set(parsed):
            let newText = ModelToolDateParser.formatDisplayDate(
                parsed.date,
                isDateOnly: false,
                locale: locale,
                timeZone: calendar.timeZone,
            )
            if let oldAlert = current.alertDate {
                let oldText = ModelToolDateParser.formatDisplayDate(
                    oldAlert,
                    isDateOnly: false,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                lines.append(String(localized: "Alert: \(oldText) → \(newText)"))
            } else {
                lines.append(String(localized: "Alert → \(newText)"))
            }
        }

        switch changes.priority {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "Priority → \(cleared)"))
        case let .set(newPriority):
            let newLabel = ReminderToolsShared.priorityLabel(newPriority)
            if current.priority != 0 {
                let oldLabel = ReminderToolsShared.priorityLabel(current.priority)
                lines.append(String(localized: "Priority: \(oldLabel) → \(newLabel)"))
            } else {
                lines.append(String(localized: "Priority → \(newLabel)"))
            }
        }

        if let newListName = changes.newListName {
            if let oldList = current.listName, !oldList.isEmpty {
                lines.append(String(localized: "List: \(oldList) → \(newListName)"))
            } else {
                lines.append(String(localized: "List → \(newListName)"))
            }
        }

        if let completed = changes.completed {
            let statusText = completed
                ? String(localized: "Mark as Done")
                : String(localized: "Mark as Not Done")
            lines.append(String(localized: "Status → \(statusText)"))
        }

        return lines
    }
}
