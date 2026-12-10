import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTAddReminderTool: ReminderModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let title: String
        let notes: String?
        let dueDateComponents: DateComponents?
        let alertDate: Date?
        let priority: Int
        let listName: String?

        func summaryLines(calendar: Calendar = .current, locale: Locale = .current) -> [String] {
            var lines = [String(localized: "Title: \(title)")]
            if let notes, !notes.isEmpty { lines.append(String(localized: "Notes: \(notes)")) }
            if let dueDateComponents, let dueDate = calendar.date(from: dueDateComponents) {
                let formatted = ModelToolDateParser.formatDisplayDate(dueDate, isDateOnly: dueDateComponents.hour == nil, locale: locale, timeZone: calendar.timeZone)
                lines.append(String(localized: "Due: \(formatted)"))
            }
            if let alertDate {
                lines.append(String(localized: "Alert: \(ModelToolDateParser.formatDisplayDate(alertDate, isDateOnly: false, locale: locale, timeZone: calendar.timeZone))"))
            }
            if priority != 0 { lines.append(String(localized: "Priority: \(ReminderToolsShared.priorityLabel(priority))")) }
            if let listName, !listName.isEmpty { lines.append(String(localized: "List: \(listName)")) }
            return lines
        }
    }

    var toolName: String { "add_reminder" }
    var toolDescription: String {
        "Create a reminder. Dates accept local YYYY-MM-DD (all-day due date), local YYYY-MM-DD HH:mm, or ISO 8601.\nOmit optional fields you do not need."
    }
    var parameters: [ModelToolParameter] {
        [
            .str("title", "Reminder title, non-empty.", required: true),
            .str("notes", "Optional notes."),
            .str("due_date", "Due date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("alert_date", "Alarm date and time. Accepts YYYY-MM-DD HH:mm (local time), YYYY-MM-DD, or ISO 8601."),
            .choices("priority", ["none", "low", "medium", "high"], "Priority level: \"none\", \"low\", \"medium\", or \"high\"."),
            .str("list_name", "Reminders list to add to (case-insensitive). Defaults to the user's default list."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("checklist", "Add to Reminders", "Allows LLM to create reminders in your system Reminders.", "wiki.qaq.ModelTools.AddReminderTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        (try? Self.parse(arguments))?.summaryLines().joined(separator: "\n")
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await ReminderToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let reminder = EKReminder(eventStore: eventStore)
        reminder.title = request.title
        if let notes = request.notes, !notes.isEmpty { reminder.notes = notes }
        if let due = request.dueDateComponents { reminder.dueDateComponents = due }
        if let alertDate = request.alertDate { reminder.addAlarm(EKAlarm(absoluteDate: alertDate)) }
        if request.priority != 0 { reminder.priority = request.priority }
        reminder.calendar = try ReminderToolsShared.resolveCalendarRequiringName(named: request.listName ?? "", eventStore: eventStore)
        try EventKitToolsShared.perform({ try eventStore.save(reminder, commit: true) }) {
            String(localized: "Failed to add reminder: \($0.localizedDescription)")
        }
        return ModelToolOutput(text: String(localized: "Reminder added: \(request.title) [id: \(reminder.calendarItemIdentifier)]"))
    }

    static func parse(_ arguments: ModelToolArguments, calendar: Calendar = .current) throws -> Request {
        let title = try arguments.requireNonEmpty("title", error: String(localized: "A non-empty title is required."))
        let due = try arguments.nonEmptyString("due_date").map {
            try ModelToolDateParser.dueDateComponents(from: ModelToolDateParser.require($0, field: "due_date", calendar: calendar), calendar: calendar)
        }
        let alert = try arguments.nonEmptyString("alert_date").map { try ModelToolDateParser.require($0, field: "alert_date", calendar: calendar).date }
        let priority = try (arguments.hasKey("priority") ? arguments["priority"].map(ReminderToolsShared.parsePriority) : nil) ?? 0
        return Request(
            title: title, notes: arguments.nonEmptyString("notes"), dueDateComponents: due,
            alertDate: alert, priority: priority, listName: arguments.nonEmptyString("list_name"),
        )
    }
}
