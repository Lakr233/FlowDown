import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTUpdateReminderTool: ReminderModelTool, @unchecked Sendable {
    typealias FieldUpdate<Value: Equatable> = ModelToolFieldUpdate<Value>

    struct ParsedChanges: Equatable {
        var newTitle: String?
        var notes: FieldUpdate<String> = .unchanged
        var dueDate: FieldUpdate<ModelToolDateParser.ParsedDate> = .unchanged
        var alertDate: FieldUpdate<ModelToolDateParser.ParsedDate> = .unchanged
        var priority: FieldUpdate<Int> = .unchanged
        var newListName: String?
        var completed: Bool?

        private var hasNonCompletionChanges: Bool {
            newTitle != nil || notes != .unchanged || dueDate != .unchanged
                || alertDate != .unchanged || priority != .unchanged || newListName != nil
        }
        var isEmpty: Bool { !hasNonCompletionChanges && completed == nil }
        var isCompletionOnly: Bool { !hasNonCompletionChanges && completed != nil }
    }

    struct Request: Equatable {
        let reminderId: String
        let changes: ParsedChanges
    }

    struct ReminderSnapshot: Equatable {
        var title: String?
        var notes: String?
        var dueDate: Date?
        var dueIsDateOnly = false
        var alertDate: Date?
        var priority = 0
        var listName: String?
        var isCompleted = false
    }

    var toolName: String { "update_reminder" }
    var toolDescription: String {
        "Update a reminder or mark it completed / uncompleted; get reminder_id from query_reminders first.\nOmit any field to leave it unchanged. Pass an empty string \"\" for notes, due_date, or alert_date to clear it, or priority=\"none\" to clear priority.\nDates accept local YYYY-MM-DD, YYYY-MM-DD HH:mm, or ISO 8601."
    }
    var parameters: [ModelToolParameter] {
        [
            .str("reminder_id", "calendarItemIdentifier from query_reminders.", required: true),
            .str("title", "New title (must be non-empty if provided)."),
            .str("notes", "New notes, or empty string \"\" to clear."),
            .str("due_date", "New due date (YYYY-MM-DD, YYYY-MM-DD HH:mm, or ISO 8601), or empty string \"\" to clear."),
            .str("alert_date", "New alarm date/time (YYYY-MM-DD HH:mm, YYYY-MM-DD, or ISO 8601), or empty string \"\" to clear all alarms."),
            .choices("priority", ["none", "low", "medium", "high"], "New priority: \"none\" clears priority; \"low\", \"medium\", or \"high\" sets it."),
            .str("list_name", "Move reminder to this existing Reminders list (case-insensitive)."),
            .bool("completed", "true marks the reminder completed; false marks it uncompleted."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("checklist", "Update Reminder", "Allows LLM to modify reminders, including marking them as complete.", "wiki.qaq.ModelTools.UpdateReminderTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments) else { return nil }
        return ReminderToolsShared.withExistingReminder(id: request.reminderId) {
            Self.approvalSummaryText(for: request.changes, current: ReminderSnapshot(reminder: $0))
        }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await ReminderToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let reminder = try ReminderToolsShared.requireReminder(id: request.reminderId, eventStore: eventStore)
        let changes = request.changes
        guard !changes.isEmpty else { return ModelToolOutput(text: String(localized: "No changes specified; reminder left untouched.")) }
        try Self.apply(changes, to: reminder, eventStore: eventStore)
        try EventKitToolsShared.perform({ try eventStore.save(reminder, commit: true) }) {
            String(localized: "Failed to update reminder: \($0.localizedDescription)")
        }
        let title = ReminderToolsShared.displayTitle(of: reminder)
        if changes.isCompletionOnly, let completed = changes.completed {
            let message = completed ? String(localized: "Reminder marked completed: \(title)") : String(localized: "Reminder marked uncompleted: \(title)")
            return ModelToolOutput(text: message)
        }
        return ModelToolOutput(text: String(localized: "Reminder updated: \(title)"))
    }

    static func apply(_ changes: ParsedChanges, to reminder: EKReminder, eventStore: EKEventStore, calendar: Calendar = .current) throws {
        if let newTitle = changes.newTitle { reminder.title = newTitle }
        changes.notes.apply(to: &reminder.notes)
        switch changes.dueDate {
        case .unchanged: break
        case .clear: reminder.dueDateComponents = nil
        case let .set(parsed): reminder.dueDateComponents = ModelToolDateParser.dueDateComponents(from: parsed, calendar: calendar)
        }
        changes.alertDate.applyAlarm(on: reminder) { EKAlarm(absoluteDate: $0.date) }
        switch changes.priority {
        case .unchanged: break
        case .clear: reminder.priority = 0
        case let .set(value): reminder.priority = value
        }
        if let newListName = changes.newListName {
            reminder.calendar = try ReminderToolsShared.resolveCalendarRequiringName(named: newListName, eventStore: eventStore)
        }
        if let completed = changes.completed { reminder.isCompleted = completed }
    }

    static func parse(_ arguments: ModelToolArguments, calendar: Calendar = .current) throws -> Request {
        let reminderId = try arguments.requireNonEmpty("reminder_id", error: String(localized: "reminder_id is required."))
        return try Request(reminderId: reminderId, changes: parseChanges(from: arguments, calendar: calendar))
    }

    static func parseChanges(from json: [String: Any], calendar: Calendar = .current) throws -> ParsedChanges {
        try parseChanges(from: ModelToolArguments(object: json), calendar: calendar)
    }

    static func parseChanges(from arguments: ModelToolArguments, calendar: Calendar = .current) throws -> ParsedChanges {
        try arguments.requireObject()
        var changes = ParsedChanges()
        changes.newTitle = try arguments.presentNonEmpty("title", error: String(localized: "title cannot be empty."))
        changes.notes = try arguments.fieldUpdate("notes", error: String(localized: "notes must be a string.")) { $0 }
        changes.dueDate = try arguments.fieldUpdate("due_date", error: String(localized: "due_date must be a string.")) {
            try ModelToolDateParser.require($0, field: "due_date", calendar: calendar)
        }
        changes.alertDate = try arguments.fieldUpdate("alert_date", error: String(localized: "alert_date must be a string.")) {
            try ModelToolDateParser.require($0, field: "alert_date", calendar: calendar)
        }
        if arguments.hasKey("priority"), let raw = arguments["priority"] {
            let level = try ReminderToolsShared.parsePriority(raw)
            changes.priority = level == 0 ? .clear : .set(level)
        }
        changes.newListName = try arguments.presentNonEmpty("list_name", error: String(localized: "list_name cannot be empty."))
        changes.completed = try arguments.presentBool("completed", error: String(localized: "completed must be a boolean."))
        return changes
    }

    static func approvalSummaryText(for changes: ParsedChanges, current: ReminderSnapshot, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let title = current.title?.nilIfEmpty != nil ? current.title! : String(localized: "Untitled")
        if changes.isCompletionOnly, let completed = changes.completed {
            return [completed ? String(localized: "Mark as Done") : String(localized: "Mark as Not Done"), title].joined(separator: "\n")
        }
        let lines = summarizeChanges(changes, current: current, calendar: calendar, locale: locale)
        return lines.isEmpty ? title : title + "\n\n" + lines.joined(separator: "\n")
    }

    static func summarizeChanges(_ changes: ParsedChanges, current: ReminderSnapshot, calendar: Calendar = .current, locale: Locale = .current) -> [String] {
        var lines: [String] = []
        let cleared = String(localized: "(cleared)")
        let fmt: (Date, Bool) -> String = { ModelToolDateParser.formatDisplayDate($0, isDateOnly: $1, locale: locale, timeZone: calendar.timeZone) }

        if let newTitle = changes.newTitle { lines.append(String(localized: "Title: \(current.title ?? "-") → \(newTitle)")) }
        changes.notes.appendDescription(to: &lines, cleared: { String(localized: "Notes → \(cleared)") }) { String(localized: "Notes → \($0)") }
        changes.dueDate.appendDescription(to: &lines, cleared: { String(localized: "Due → \(cleared)") }) { parsed in
            let newText = fmt(parsed.date, parsed.isDateOnly)
            return current.dueDate.map { String(localized: "Due: \(fmt($0, current.dueIsDateOnly)) → \(newText)") } ?? String(localized: "Due → \(newText)")
        }
        changes.alertDate.appendDescription(to: &lines, cleared: { String(localized: "Alert → \(cleared)") }) { parsed in
            let newText = fmt(parsed.date, false)
            return current.alertDate.map { String(localized: "Alert: \(fmt($0, false)) → \(newText)") } ?? String(localized: "Alert → \(newText)")
        }
        changes.priority.appendDescription(to: &lines, cleared: { String(localized: "Priority → \(cleared)") }) { newPriority in
            let newLabel = ReminderToolsShared.priorityLabel(newPriority)
            return current.priority != 0
                ? String(localized: "Priority: \(ReminderToolsShared.priorityLabel(current.priority)) → \(newLabel)")
                : String(localized: "Priority → \(newLabel)")
        }
        if let newListName = changes.newListName {
            lines.append(current.listName?.nilIfEmpty.map { String(localized: "List: \($0) → \(newListName)") } ?? String(localized: "List → \(newListName)"))
        }
        if let completed = changes.completed {
            let statusText = completed ? String(localized: "Mark as Done") : String(localized: "Mark as Not Done")
            lines.append(String(localized: "Status → \(statusText)"))
        }
        return lines
    }
}

extension MTUpdateReminderTool.ReminderSnapshot {
    init(reminder: EKReminder) {
        self.init(
            title: reminder.title, notes: reminder.notes, dueDate: ReminderToolsShared.dueDate(of: reminder),
            dueIsDateOnly: reminder.dueDateComponents?.hour == nil, alertDate: (reminder.alarms ?? []).compactMap(\.absoluteDate).first,
            priority: reminder.priority, listName: reminder.calendar?.title, isCompleted: reminder.isCompleted,
        )
    }
}
