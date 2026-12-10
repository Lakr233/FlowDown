import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTDeleteCalendarTool: CalendarModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let eventId: String
        let span: EKSpan
    }

    var toolName: String { "delete_calendar_event" }
    var toolDescription: String {
        "Permanently delete a calendar event, after the user confirms. Get event_id from query_calendar_events first."
    }
    var parameters: [ModelToolParameter] {
        [
            .str("event_id", "eventIdentifier from query_calendar_events.", required: true),
            .choices("span", ["this", "future"], "For recurring events: \"this\" (default) deletes only this occurrence; \"future\" deletes this and future occurrences."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("calendar", "Delete Calendar Event", "Allows LLM to delete events from your calendar.", "wiki.qaq.ModelTools.DeleteCalendarTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments) else { return nil }
        return CalendarToolsShared.withExistingEvent(id: request.eventId) {
            Self.formatApprovalSummary(
                title: CalendarToolsShared.displayTitle(of: $0), startDate: $0.startDate, endDate: $0.endDate,
                isAllDay: $0.isAllDay, calendarName: CalendarToolsShared.displayCalendarName(of: $0), span: request.span,
            )
        }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await CalendarToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let event = try CalendarToolsShared.requireEvent(id: request.eventId, eventStore: eventStore)
        try CalendarToolsShared.requireWritableCalendar(for: event, eventStore: eventStore)
        let title = CalendarToolsShared.displayTitle(of: event)
        try EventKitToolsShared.perform({ try eventStore.remove(event, span: request.span, commit: true) }) {
            String(localized: "Failed to delete event: \($0.localizedDescription)")
        }
        return ModelToolOutput(text: String(localized: "Event deleted: \(title)"))
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        try Request(eventId: arguments.requireNonEmpty("event_id", error: String(localized: "event_id is required.")), span: CalendarToolsShared.parseSpan(from: arguments))
    }

    static func formatApprovalSummary(
        title: String, startDate: Date?, endDate: Date?, isAllDay: Bool, calendarName: String,
        span: EKSpan, calendar: Calendar = .current, locale: Locale = .current,
    ) -> String {
        var lines = [title]
        if let startDate, let endDate {
            lines.append(CalendarToolsShared.formatEventTime(start: startDate, end: endDate, isAllDay: isAllDay, calendar: calendar, locale: locale))
        }
        lines.append(String(localized: "Calendar: \(calendarName)"))
        if span == .futureEvents { lines.append(String(localized: "Applies to this and future events.")) }
        lines.append("")
        lines.append(String(localized: "This cannot be undone."))
        return lines.joined(separator: "\n")
    }
}
