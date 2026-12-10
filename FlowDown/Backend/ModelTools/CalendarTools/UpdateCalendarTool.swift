import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTUpdateCalendarTool: CalendarModelTool, @unchecked Sendable {
    typealias FieldUpdate<Value: Equatable> = ModelToolFieldUpdate<Value>

    struct ParsedChanges: Equatable {
        var title: String?
        var startDate: ModelToolDateParser.ParsedDate?
        var endDate: ModelToolDateParser.ParsedDate?
        var allDay: Bool?
        var calendarName: String?
        var location: FieldUpdate<String> = .unchanged
        var notes: FieldUpdate<String> = .unchanged
        var url: FieldUpdate<URL> = .unchanged
        var alertMinutes: FieldUpdate<Int> = .unchanged
        var span: EKSpan = .thisEvent

        var hasFieldChanges: Bool {
            title != nil || startDate != nil || endDate != nil || allDay != nil || calendarName != nil
                || location != .unchanged || notes != .unchanged || url != .unchanged || alertMinutes != .unchanged
        }
    }

    struct Request: Equatable {
        let eventId: String
        let changes: ParsedChanges
    }

    struct EventSnapshot: Equatable {
        var title: String?
        var startDate: Date?
        var endDate: Date?
        var isAllDay = false
        var calendarName: String?
        var location: String?
        var notes: String?
        var url: URL?
        var alertMinutes: Int?
    }

    var toolName: String { "update_calendar_event" }
    var toolDescription: String {
        "Update an existing calendar event; get event_id from query_calendar_events first.\nOmit any field to leave it unchanged. Pass an empty string \"\" for location, notes, or url to clear it, or alert_minutes=-1 to remove all alerts."
    }
    var parameters: [ModelToolParameter] {
        [
            .str("event_id", "eventIdentifier from query_calendar_events.", required: true),
            .str("title", "New event title (must be non-empty if provided)."),
            .str("start_date", "New start date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("end_date", "New end date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .bool("all_day", "Set whether the event is all-day."),
            .str("calendar_name", "Move event to this existing writable calendar (case-insensitive)."),
            .str("location", "New location, or empty string \"\" to clear."),
            .str("notes", "New notes, or empty string \"\" to clear."),
            .str("url", "New URL with scheme, or empty string \"\" to clear."),
            .int("alert_minutes", "Alert trigger in minutes before start (>= 0), or -1 to clear all alerts."),
            .choices("span", ["this", "future"], "For recurring events: \"this\" (default) updates only this occurrence; \"future\" updates this and future occurrences."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("calendar", "Update Calendar Event", "Allows LLM to update events in your calendar.", "wiki.qaq.ModelTools.UpdateCalendarTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments) else { return nil }
        return CalendarToolsShared.withExistingEvent(id: request.eventId) {
            Self.approvalSummaryText(for: request.changes, current: EventSnapshot(event: $0))
        }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await CalendarToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let event = try CalendarToolsShared.requireEvent(id: request.eventId, eventStore: eventStore)
        let changes = request.changes
        guard changes.hasFieldChanges else { return ModelToolOutput(text: String(localized: "No changes specified; event left untouched.")) }
        try CalendarToolsShared.requireWritableCalendar(for: event, eventStore: eventStore)

        if let title = changes.title { event.title = title }
        let targetAllDay = changes.allDay ?? event.isAllDay
        let existingStart = event.startDate ?? Date()
        let existingEnd = event.endDate ?? existingStart.addingTimeInterval(3600)
        var newStart = changes.startDate?.date ?? existingStart
        var newEnd = changes.endDate?.date ?? (changes.startDate != nil ? newStart.addingTimeInterval(max(0, existingEnd.timeIntervalSince(existingStart))) : existingEnd)
        if targetAllDay {
            newStart = Calendar.current.startOfDay(for: newStart)
            newEnd = Calendar.current.startOfDay(for: newEnd)
        }
        guard !(newEnd < newStart) else { throw ModelToolError.invalidArguments(String(localized: "end_date must be on or after start_date.")) }
        if changes.allDay != nil || changes.startDate != nil || changes.endDate != nil {
            event.isAllDay = targetAllDay
            event.startDate = newStart
            event.endDate = newEnd
        }
        if let calendarName = changes.calendarName {
            event.calendar = try CalendarToolsShared.resolveWritableCalendar(named: calendarName, eventStore: eventStore)
        }
        changes.location.apply(to: &event.location)
        changes.notes.apply(to: &event.notes)
        changes.url.apply(to: &event.url)
        changes.alertMinutes.applyAlarm(on: event) { EKAlarm(relativeOffset: TimeInterval(-$0 * 60)) }

        try EventKitToolsShared.perform({ try eventStore.save(event, span: changes.span, commit: true) }) {
            String(localized: "Failed to update event: \($0.localizedDescription)")
        }
        return ModelToolOutput(text: String(localized: "Event updated: \(CalendarToolsShared.displayTitle(of: event))"))
    }

    static func parse(_ arguments: ModelToolArguments, calendar: Calendar = .current) throws -> Request {
        let eventId = try arguments.requireNonEmpty("event_id", error: String(localized: "event_id is required."))
        return try Request(eventId: eventId, changes: parseChanges(from: arguments, calendar: calendar))
    }

    static func parseChanges(from arguments: ModelToolArguments, calendar: Calendar = .current) throws -> ParsedChanges {
        try arguments.requireObject()
        var changes = ParsedChanges()
        changes.title = try arguments.presentNonEmpty("title", error: String(localized: "title cannot be empty."))
        changes.startDate = try arguments.presentDate("start_date", calendar: calendar)
        changes.endDate = try arguments.presentDate("end_date", calendar: calendar)
        changes.allDay = try arguments.presentBool("all_day", error: String(localized: "all_day must be a boolean."))
        changes.calendarName = try arguments.presentNonEmpty("calendar_name", error: String(localized: "calendar_name cannot be empty."))
        changes.location = try arguments.fieldUpdate("location", error: String(localized: "location must be a string.")) { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        changes.notes = try arguments.fieldUpdate("notes", error: String(localized: "notes must be a string.")) { $0 }
        changes.url = try arguments.fieldUpdate("url", error: String(localized: "url must be a string."), parse: CalendarToolsShared.parseURL)
        if let minutes = try arguments.presentInt("alert_minutes", min: -1, error: String(localized: "alert_minutes must be -1 (clear) or an integer 0 or greater.")) {
            changes.alertMinutes = minutes == -1 ? .clear : .set(minutes)
        }
        changes.span = try CalendarToolsShared.parseSpan(from: arguments)
        if let start = changes.startDate, let end = changes.endDate {
            let effectiveAllDay = changes.allDay ?? (start.isDateOnly && end.isDateOnly)
            let resolvedStart = effectiveAllDay ? calendar.startOfDay(for: start.date) : start.date
            let resolvedEnd = effectiveAllDay ? calendar.startOfDay(for: end.date) : end.date
            if resolvedEnd < resolvedStart { throw ModelToolError.invalidArguments(String(localized: "end_date must be on or after start_date.")) }
        }
        return changes
    }

    static func approvalSummaryText(for changes: ParsedChanges, current: EventSnapshot, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let title = current.title?.nilIfEmpty != nil ? current.title! : String(localized: "Untitled Event")
        var lines: [String] = []
        let cleared = String(localized: "(cleared)")
        let fmt: (Date, Bool) -> String = { ModelToolDateParser.formatDisplayDate($0, isDateOnly: $1, locale: locale, timeZone: calendar.timeZone) }

        if let newTitle = changes.title { lines.append(String(localized: "Title: \(current.title ?? "-") → \(newTitle)")) }
        if let parsed = changes.startDate {
            let newText = fmt(parsed.date, (changes.allDay ?? current.isAllDay) || parsed.isDateOnly)
            lines.append(current.startDate.map { String(localized: "Start: \(fmt($0, current.isAllDay)) → \(newText)") } ?? String(localized: "Start → \(newText)"))
        }
        if let parsed = changes.endDate {
            let newText = fmt(parsed.date, (changes.allDay ?? current.isAllDay) || parsed.isDateOnly)
            lines.append(current.endDate.map { String(localized: "End: \(fmt($0, current.isAllDay)) → \(newText)") } ?? String(localized: "End → \(newText)"))
        }
        if let newAllDay = changes.allDay {
            let oldText = current.isAllDay ? String(localized: "Yes") : String(localized: "No")
            let newText = newAllDay ? String(localized: "Yes") : String(localized: "No")
            lines.append(String(localized: "All Day: \(oldText) → \(newText)"))
        }
        if let newCalendar = changes.calendarName {
            lines.append(current.calendarName?.nilIfEmpty.map { String(localized: "Calendar: \($0) → \(newCalendar)") } ?? String(localized: "Calendar → \(newCalendar)"))
        }
        changes.location.appendDescription(to: &lines, cleared: { String(localized: "Location → \(cleared)") }) { newLocation in
            current.location?.nilIfEmpty.map { String(localized: "Location: \($0) → \(newLocation)") } ?? String(localized: "Location → \(newLocation)")
        }
        changes.notes.appendDescription(to: &lines, cleared: { String(localized: "Notes → \(cleared)") }) { String(localized: "Notes → \($0)") }
        changes.url.appendDescription(to: &lines, cleared: { String(localized: "URL → \(cleared)") }) { newURL in
            current.url.map { String(localized: "URL: \($0.absoluteString) → \(newURL.absoluteString)") } ?? String(localized: "URL → \(newURL.absoluteString)")
        }
        changes.alertMinutes.appendDescription(to: &lines, cleared: { String(localized: "Alert → \(cleared)") }) { minutes in
            let newText = CalendarToolsShared.formatAlertMinutes(minutes)
            return current.alertMinutes.map { String(localized: "Alert: \(CalendarToolsShared.formatAlertMinutes($0)) → \(newText)") } ?? String(localized: "Alert → \(newText)")
        }
        if changes.span == .futureEvents { lines.append(String(localized: "Applies to this and future events.")) }
        return lines.isEmpty ? title : title + "\n\n" + lines.joined(separator: "\n")
    }
}

extension MTUpdateCalendarTool.EventSnapshot {
    init(event: EKEvent) {
        let minutes = event.alarms?.first.flatMap { $0.absoluteDate == nil ? Int(round(-$0.relativeOffset / 60.0)) : nil }
        self.init(
            title: event.title, startDate: event.startDate, endDate: event.endDate, isAllDay: event.isAllDay,
            calendarName: event.calendar?.title, location: event.location, notes: event.notes, url: event.url,
            alertMinutes: minutes.flatMap { $0 >= 0 ? $0 : nil },
        )
    }
}
