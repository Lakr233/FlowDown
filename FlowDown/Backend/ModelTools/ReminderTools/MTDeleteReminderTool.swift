import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTDeleteReminderTool: ReminderModelTool, @unchecked Sendable {
    var toolName: String { "delete_reminder" }
    var toolDescription: String { "Permanently delete a reminder, after the user confirms. Get reminder_id from query_reminders first." }
    var parameters: [ModelToolParameter] { [.str("reminder_id", "calendarItemIdentifier from query_reminders.", required: true)] }
    static var controlObject: ConfigurableObject {
        toggleObject("checklist", "Delete Reminder", "Allows LLM to delete reminders. The user is asked to confirm each deletion.", "wiki.qaq.ModelTools.DeleteReminderTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let reminderId = arguments.nonEmptyString("reminder_id") else { return nil }
        return ReminderToolsShared.withExistingReminder(id: reminderId) { reminder in
            let listName = ReminderToolsShared.displayListName(of: reminder)
            return [ReminderToolsShared.displayTitle(of: reminder), String(localized: "List: \(listName)"), "", String(localized: "This cannot be undone.")].joined(separator: "\n")
        }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let reminderId = try arguments.requireNonEmpty("reminder_id", error: String(localized: "reminder_id is required."))
        try await ReminderToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let reminder = try ReminderToolsShared.requireReminder(id: reminderId, eventStore: eventStore)
        let title = ReminderToolsShared.displayTitle(of: reminder)
        try EventKitToolsShared.perform({ try eventStore.remove(reminder, commit: true) }) {
            String(localized: "Failed to delete reminder: \($0.localizedDescription)")
        }
        return ModelToolOutput(text: String(localized: "Reminder deleted: \(title)"))
    }
}
