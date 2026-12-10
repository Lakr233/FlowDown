import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTQueryCalendarTool: CalendarModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let startDate: Date
        let endDate: Date
        let startIsDateOnly: Bool
        let endIsDateOnly: Bool
        let calendarName: String?
        let query: String?
        let includeAllDay: Bool
    }

    var toolName: String { "query_calendar_events" }
    var toolDescription: String {
        "Query the user's calendars for events in a date range (up to 365 days; defaults to today through 7 days later).\nResults are in the user's local time and always include the list of available calendars and event IDs for updating or deleting events."
    }
    var parameters: [ModelToolParameter] {
        [
            .str("start_date", "Start date or time (default: today). Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("end_date", "End date or time (default: start_date + 7 days, max 365 days). Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601."),
            .str("calendar_name", "Filter to one calendar by name (case-insensitive). Omit to search all calendars."),
            .str("query", "Case-insensitive text filter matching title, location, notes, or URL."),
            .bool("include_all_day", "Whether to include all-day events (default: true)."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("calendar", "Query Calendar", "Allows LLM to read your calendar events.", "wiki.qaq.ModelTools.QueryCalendarTool.enabled")
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        (try? Self.parse(arguments)).map { Self.formatApprovalSummary($0) }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await CalendarToolsShared.requireAccess()
        let eventStore = EKEventStore()
        let selectedCalendar = try CalendarToolsShared.resolveCalendarForQuery(named: request.calendarName, eventStore: eventStore)
        let catalogLine = CalendarToolsShared.formatCalendarCatalog(CalendarToolsShared.calendarSummaries(in: eventStore))
        let predicate = eventStore.predicateForEvents(withStart: request.startDate, end: request.endDate, calendars: selectedCalendar.map { [$0] })
        let filtered = eventStore.events(matching: predicate).filter {
            (request.includeAllDay || !$0.isAllDay) && Self.matchesQuery(request.query, title: $0.title, location: $0.location, notes: $0.notes, url: $0.url)
        }
        if filtered.isEmpty {
            let fmt = ModelToolDateParser.formatter(dateStyle: .medium, timeStyle: .none)
            let startText = fmt.string(from: request.startDate)
            let endText = fmt.string(from: request.endDate)
            let empty = if request.query != nil || selectedCalendar != nil || !request.includeAllDay {
                String(localized: "No events found for the specified criteria.")
            } else if startText == endText {
                String(localized: "No events found for \(startText).")
            } else {
                String(localized: "No events found between \(startText) and \(endText).")
            }
            return ModelToolOutput(text: [catalogLine, "", empty].joined(separator: "\n"))
        }

        let dayFmt = ModelToolDateParser.formatter(dateStyle: .full, timeStyle: .none)
        let timeFmt = ModelToolDateParser.formatter(dateStyle: .none, timeStyle: .short)
        let alertFmt = ModelToolDateParser.formatter(dateStyle: .medium, timeStyle: .short)
        let byDay = Dictionary(grouping: filtered.filter { $0.startDate != nil }) { Calendar.current.startOfDay(for: $0.startDate!) }

        var lines: [String] = [catalogLine, ""]
        for day in byDay.keys.sorted() {
            lines.append("# \(dayFmt.string(from: day))")
            lines.append("")
            let sorted = (byDay[day] ?? []).sorted { $0.isAllDay != $1.isAllDay ? $0.isAllDay : ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }
            for event in sorted {
                var header = "- **\(CalendarToolsShared.displayTitle(of: event))**"
                if event.isAllDay {
                    header += " (\(String(localized: "All day")))"
                } else if let start = event.startDate, let end = event.endDate {
                    header += " (\(timeFmt.string(from: start)) - \(timeFmt.string(from: end)))"
                }
                header += " [\(CalendarToolsShared.displayCalendarName(of: event))]"
                if let id = event.eventIdentifier, !id.isEmpty { header += " [id: \(id)]" }
                if event.hasRecurrenceRules { header += " (\(String(localized: "Recurring")))" }
                lines.append(header)
                if let location = event.location?.nilIfEmpty { lines.append("  \(String(localized: "Location")): \(location)") }
                if let notes = event.notes?.nilIfEmpty {
                    let firstLine = notes.split(whereSeparator: \.isNewline).first.map(String.init) ?? notes
                    lines.append("  \(String(localized: "Notes")): \(firstLine)")
                }
                if let url = event.url { lines.append("  \(String(localized: "URL")): \(url.absoluteString)") }
                let alarmTexts = (event.alarms ?? []).compactMap { alarm -> String? in
                    if let date = alarm.absoluteDate { return alertFmt.string(from: date) }
                    let mins = Int(round(-alarm.relativeOffset / 60.0))
                    return mins >= 0 ? CalendarToolsShared.formatAlertMinutes(mins) : nil
                }
                if !alarmTexts.isEmpty { lines.append("  \(String(localized: "Alert")): \(alarmTexts.joined(separator: ", "))") }
            }
            lines.append("")
        }
        return ModelToolOutput(text: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func parse(_ arguments: ModelToolArguments, now: Date = .now, calendar: Calendar = .current) throws -> Request {
        try arguments.requireObject()
        let window = try queryWindowDetails(start: arguments.nonEmptyString("start_date"), end: arguments.nonEmptyString("end_date"), now: now, calendar: calendar)
        let allDayKey = arguments.hasKey("include_all_day") ? "include_all_day" : "include_all_day_events"
        let includeAllDay = try arguments.presentBool(allDayKey, error: String(localized: "include_all_day must be a boolean.")) ?? true
        return Request(
            startDate: window.start, endDate: window.end, startIsDateOnly: window.startIsDateOnly, endIsDateOnly: window.endIsDateOnly,
            calendarName: arguments.nonEmptyString("calendar_name"), query: arguments.nonEmptyString("query"), includeAllDay: includeAllDay,
        )
    }

    static func queryWindow(start startDateString: String?, end endDateString: String?, now: Date = .now, calendar: Calendar = .current) throws -> (start: Date, end: Date) {
        let details = try queryWindowDetails(start: startDateString, end: endDateString, now: now, calendar: calendar)
        return (details.start, details.end)
    }

    private static func queryWindowDetails(
        start startDateString: String?,
        end endDateString: String?,
        now: Date,
        calendar: Calendar,
    ) throws -> (start: Date, end: Date, startIsDateOnly: Bool, endIsDateOnly: Bool) {
        let parsedStart = try startDateString?.nilIfEmpty.map { try ModelToolDateParser.require($0, field: "start_date", calendar: calendar) }
        let startIsDateOnly = parsedStart?.isDateOnly ?? true
        let startDate = parsedStart.map { $0.isDateOnly ? calendar.startOfDay(for: $0.date) : $0.date } ?? calendar.startOfDay(for: now)
        let endDate: Date
        let endIsDateOnly: Bool
        if let trimmedEnd = endDateString?.nilIfEmpty {
            let parsedEnd = try ModelToolDateParser.require(trimmedEnd, field: "end_date", calendar: calendar)
            guard let resolvedEnd = ModelToolDateParser.localDayInclusiveEnd(from: trimmedEnd, calendar: calendar) else {
                throw ModelToolDateParser.invalidDateError(field: "end_date")
            }
            endDate = resolvedEnd
            endIsDateOnly = parsedEnd.isDateOnly
        } else {
            let plusSeven = calendar.date(byAdding: .day, value: 7, to: startDate) ?? startDate
            endDate = startIsDateOnly ? Date(timeIntervalSinceReferenceDate: plusSeven.timeIntervalSinceReferenceDate.nextDown) : plusSeven
            endIsDateOnly = startIsDateOnly
        }
        if endDate < startDate { throw ModelToolError.invalidArguments(String(localized: "end_date must be on or after start_date.")) }
        if (calendar.dateComponents([.day], from: startDate, to: endDate).day ?? 0) > 365 {
            throw ModelToolError.invalidArguments(String(localized: "Date range cannot exceed 365 days."))
        }
        return (startDate, endDate, startIsDateOnly, endIsDateOnly)
    }

    static func matchesQuery(_ query: String?, title: String?, location: String?, notes: String?, url: URL?) -> Bool {
        EventKitToolsShared.matchesQuery(query, fields: [title, location, notes, url?.absoluteString])
    }

    static func formatApprovalSummary(_ request: Request, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let startText = ModelToolDateParser.formatDisplayDate(request.startDate, isDateOnly: request.startIsDateOnly, locale: locale, timeZone: calendar.timeZone)
        let endText = ModelToolDateParser.formatDisplayDate(request.endDate, isDateOnly: request.endIsDateOnly, locale: locale, timeZone: calendar.timeZone)
        var lines = [startText == endText ? String(localized: "Date: \(startText)") : String(localized: "Range: \(startText) - \(endText)")]
        if let calendarName = request.calendarName { lines.append(String(localized: "Calendar: \(calendarName)")) }
        if let query = request.query { lines.append(String(localized: "Search: \(query)")) }
        if !request.includeAllDay { lines.append(String(localized: "All-day events excluded")) }
        return lines.joined(separator: "\n")
    }
}
