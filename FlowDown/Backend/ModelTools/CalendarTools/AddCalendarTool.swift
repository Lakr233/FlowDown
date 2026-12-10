import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTAddCalendarTool: CalendarModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let title: String
        let startDate: Date
        let endDate: Date
        let allDay: Bool
        let calendarName: String?
        let location: String?
        let notes: String?
        let url: URL?
        let alertMinutes: Int?

        func summaryLines(calendar: Calendar = .current, locale: Locale = .current) -> [String] {
            var lines = [String(localized: "Title: \(title)")]
            if allDay {
                let dateText = CalendarToolsShared.formatEventTime(start: startDate, end: endDate, isAllDay: true, calendar: calendar, locale: locale)
                lines.append(String(localized: "Date: \(dateText)"))
            } else {
                lines.append(String(localized: "Start: \(ModelToolDateParser.formatDisplayDate(startDate, isDateOnly: false, locale: locale, timeZone: calendar.timeZone))"))
                lines.append(String(localized: "End: \(ModelToolDateParser.formatDisplayDate(endDate, isDateOnly: false, locale: locale, timeZone: calendar.timeZone))"))
            }
            if let calendarName { lines.append(String(localized: "Calendar: \(calendarName)")) }
            if let location { lines.append(String(localized: "Location: \(location)")) }
            if let alertMinutes { lines.append(String(localized: "Alert: \(CalendarToolsShared.formatAlertMinutes(alertMinutes))")) }
            if let url { lines.append(String(localized: "URL: \(url.absoluteString)")) }
            if let notes { lines.append(String(localized: "Notes: \(notes)")) }
            return lines
        }
    }

    var toolName: String { "add_calendar_event" }
    var toolDescription: String {
        "Add an event to the user's calendar using structured fields.\nDates accept local YYYY-MM-DD (inferred as all-day when end_date is omitted or also bare), local YYYY-MM-DD HH:mm, or ISO 8601.\nOmit optional fields you do not need."
    }
    var parameters: [ModelToolParameter] {
        [
            .str("title", "Event title, non-empty.", required: true),
            .str("start_date", "Event start date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.", required: true),
            .str("end_date", "Event end date or time. Defaults to the same day for all-day events, or 1 hour after start_date for timed events."),
            .bool("all_day", "Whether this is an all-day event. Inferred automatically from bare YYYY-MM-DD dates when omitted."),
            .str("calendar_name", "Target writable calendar name (case-insensitive). Defaults to the user's default calendar."),
            .str("location", "Event location."),
            .str("notes", "Event notes or description."),
            .str("url", "Associated URL with a scheme such as https://."),
            .int("alert_minutes", "Alert trigger in minutes before event start (0 or greater)."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("calendar", "Add to Calendar", "Allows LLM to save events to your calendar.", "wiki.qaq.ModelTools.AddCalendarTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        (try? Self.parse(arguments))?.summaryLines().joined(separator: "\n")
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await CalendarToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let event = EKEvent(eventStore: eventStore)
        event.title = request.title
        event.isAllDay = request.allDay
        event.startDate = request.startDate
        event.endDate = request.endDate
        event.calendar = try CalendarToolsShared.resolveWritableCalendar(named: request.calendarName, eventStore: eventStore)
        event.location = request.location
        event.notes = request.notes
        event.url = request.url
        if let alertMinutes = request.alertMinutes { event.addAlarm(EKAlarm(relativeOffset: TimeInterval(-alertMinutes * 60))) }
        try EventKitToolsShared.perform({ try eventStore.save(event, span: .thisEvent, commit: true) }) {
            String(localized: "Failed to add event: \($0.localizedDescription)")
        }
        return ModelToolOutput(text: String(localized: "Event added to calendar: \(request.title) [id: \(event.eventIdentifier ?? "")]"))
    }

    static func parse(_ arguments: ModelToolArguments, calendar: Calendar = .current) throws -> Request {
        let title = try arguments.requireNonEmpty("title", error: String(localized: "A non-empty title is required."))
        let startRaw = try arguments.requireNonEmpty("start_date", error: String(localized: "start_date is required."))
        let parsedStart = try ModelToolDateParser.require(startRaw, field: "start_date", calendar: calendar)
        let parsedEnd = try arguments.nonEmptyString("end_date").map { try ModelToolDateParser.require($0, field: "end_date", calendar: calendar) }
        let allDay = try arguments.presentBool("all_day", error: String(localized: "all_day must be a boolean."))
            ?? (parsedStart.isDateOnly && (parsedEnd == nil || parsedEnd?.isDateOnly == true))

        let startDate = allDay ? calendar.startOfDay(for: parsedStart.date) : parsedStart.date
        let endDate = allDay
            ? (parsedEnd.map { calendar.startOfDay(for: $0.date) } ?? startDate)
            : (parsedEnd?.date ?? startDate.addingTimeInterval(3600))
        guard !(endDate < startDate) else { throw ModelToolError.invalidArguments(String(localized: "end_date must be on or after start_date.")) }
        return try Request(
            title: title, startDate: startDate, endDate: endDate, allDay: allDay,
            calendarName: arguments.nonEmptyString("calendar_name"), location: arguments.nonEmptyString("location"),
            notes: arguments.nonEmptyString("notes"), url: arguments.nonEmptyString("url").map(CalendarToolsShared.parseURL),
            alertMinutes: arguments.presentInt("alert_minutes", min: 0, error: String(localized: "alert_minutes must be an integer 0 or greater.")),
        )
    }
}
