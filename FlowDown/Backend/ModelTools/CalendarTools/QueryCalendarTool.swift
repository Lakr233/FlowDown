//
//  QueryCalendarTool.swift
//  FlowDown
//
//  Created on 2/28/25.
//

import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTQueryCalendarTool: ConfigurableModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let startDate: Date
        let endDate: Date
        let startIsDateOnly: Bool
        let endIsDateOnly: Bool
        let calendarName: String?
        let query: String?
        let includeAllDay: Bool
    }

    var interfaceName: String {
        String(localized: "Query Calendar")
    }

    var argumentOrder: [String] {
        ["start_date", "end_date", "calendar_name", "query", "include_all_day"]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "query_calendar_events",
            description: """
            Query the user's calendars for events in a date range (up to 365 days; defaults to today through 7 days later).
            Results are in the user's local time and always include the list of available calendars and event IDs for updating or deleting events.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "start_date": [
                        "type": "string",
                        "description": "Start date or time (default: today). Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "end_date": [
                        "type": "string",
                        "description": "End date or time (default: start_date + 7 days, max 365 days). Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "calendar_name": [
                        "type": "string",
                        "description": "Filter to one calendar by name (case-insensitive). Omit to search all calendars.",
                    ],
                    "query": [
                        "type": "string",
                        "description": "Case-insensitive text filter matching title, location, notes, or URL.",
                    ],
                    "include_all_day": [
                        "type": "boolean",
                        "description": "Whether to include all-day events (default: true).",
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
            icon: "calendar",
            title: "Query Calendar",
            explain: "Allows LLM to read your calendar events.",
            key: "wiki.qaq.ModelTools.QueryCalendarTool.enabled",
            defaultValue: true,
            annotation: .toggle,
        )
    }

    var access: ModelToolAccess {
        .privateData
    }

    var group: ModelToolGroup? {
        .calendar
    }

    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments) else { return nil }
        return Self.formatApprovalSummary(request)
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)

        try await CalendarToolsShared.requireAccess()

        let eventStore = EKEventStore()
        let selectedCalendar = try CalendarToolsShared.resolveCalendarForQuery(
            named: request.calendarName,
            eventStore: eventStore,
        )
        let catalog = CalendarToolsShared.calendarSummaries(in: eventStore)

        let result = fetchCalendarEvents(
            eventStore: eventStore,
            startDate: request.startDate,
            endDate: request.endDate,
            calendar: selectedCalendar,
            query: request.query,
            includeAllDay: request.includeAllDay,
            catalog: catalog,
        )
        return ModelToolOutput(text: result)
    }

    static func parse(
        _ arguments: ModelToolArguments,
        now: Date = .now,
        calendar: Calendar = .current,
    ) throws -> Request {
        guard arguments.object != nil else {
            throw ModelToolError.invalidArguments(String(localized: "Invalid input parameters"))
        }

        let startRaw = arguments.nonEmptyString("start_date")
        let endRaw = arguments.nonEmptyString("end_date")
        let window = try queryWindowDetails(start: startRaw, end: endRaw, now: now, calendar: calendar)

        let calendarName = arguments.nonEmptyString("calendar_name")
        let query = arguments.nonEmptyString("query")

        let includeAllDay: Bool
        if arguments.hasKey("include_all_day") {
            guard let value = arguments.optionalBool("include_all_day") else {
                throw ModelToolError.invalidArguments(String(localized: "include_all_day must be a boolean."))
            }
            includeAllDay = value
        } else if arguments.hasKey("include_all_day_events") {
            guard let value = arguments.optionalBool("include_all_day_events") else {
                throw ModelToolError.invalidArguments(String(localized: "include_all_day must be a boolean."))
            }
            includeAllDay = value
        } else {
            includeAllDay = true
        }

        return Request(
            startDate: window.start,
            endDate: window.end,
            startIsDateOnly: window.startIsDateOnly,
            endIsDateOnly: window.endIsDateOnly,
            calendarName: calendarName,
            query: query,
            includeAllDay: includeAllDay,
        )
    }

    /// Resolves optional start/end bounds into a concrete search window (max 365 days).
    /// - Missing `start` defaults to local start of today.
    /// - Missing `end` defaults to `start + 7 days`.
    static func queryWindow(
        start startDateString: String?,
        end endDateString: String?,
        now: Date = .now,
        calendar: Calendar = .current,
    ) throws -> (start: Date, end: Date) {
        let details = try queryWindowDetails(start: startDateString, end: endDateString, now: now, calendar: calendar)
        return (details.start, details.end)
    }

    private static func queryWindowDetails(
        start startDateString: String?,
        end endDateString: String?,
        now: Date,
        calendar: Calendar,
    ) throws -> (start: Date, end: Date, startIsDateOnly: Bool, endIsDateOnly: Bool) {
        let trimmedStart = startDateString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let startDate: Date
        let startIsDateOnly: Bool
        if trimmedStart.isEmpty {
            startDate = calendar.startOfDay(for: now)
            startIsDateOnly = true
        } else {
            guard let parsed = ModelToolDateParser.parse(trimmedStart, calendar: calendar) else {
                throw ModelToolDateParser.invalidDateError(field: "start_date")
            }
            startDate = parsed.isDateOnly ? calendar.startOfDay(for: parsed.date) : parsed.date
            startIsDateOnly = parsed.isDateOnly
        }

        let trimmedEnd = endDateString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let endDate: Date
        let endIsDateOnly: Bool
        if trimmedEnd.isEmpty {
            let plusSeven = calendar.date(byAdding: .day, value: 7, to: startDate) ?? startDate
            if startIsDateOnly {
                endDate = Date(timeIntervalSinceReferenceDate: plusSeven.timeIntervalSinceReferenceDate.nextDown)
                endIsDateOnly = true
            } else {
                endDate = plusSeven
                endIsDateOnly = false
            }
        } else {
            guard let parsedEnd = ModelToolDateParser.parse(trimmedEnd, calendar: calendar),
                  let resolvedEnd = ModelToolDateParser.localDayInclusiveEnd(from: trimmedEnd, calendar: calendar)
            else {
                throw ModelToolDateParser.invalidDateError(field: "end_date")
            }
            endDate = resolvedEnd
            endIsDateOnly = parsedEnd.isDateOnly
        }

        if endDate < startDate {
            throw ModelToolError.invalidArguments(
                String(localized: "end_date must be on or after start_date."),
            )
        }

        let days = calendar.dateComponents([.day], from: startDate, to: endDate).day ?? 0
        if days > 365 {
            throw ModelToolError.invalidArguments(
                String(localized: "Date range cannot exceed 365 days."),
            )
        }

        return (startDate, endDate, startIsDateOnly, endIsDateOnly)
    }

    static func matchesQuery(
        _ query: String?,
        title: String?,
        location: String?,
        notes: String?,
        url: URL?,
    ) -> Bool {
        guard let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        let candidates = [title, location, notes, url?.absoluteString]
        return candidates.contains { field in
            guard let field, !field.isEmpty else { return false }
            return field.localizedCaseInsensitiveContains(trimmed)
        }
    }

    static func formatApprovalSummary(
        _ request: Request,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> String {
        let startText = ModelToolDateParser.formatDisplayDate(
            request.startDate,
            isDateOnly: request.startIsDateOnly,
            locale: locale,
            timeZone: calendar.timeZone,
        )
        let endText = ModelToolDateParser.formatDisplayDate(
            request.endDate,
            isDateOnly: request.endIsDateOnly,
            locale: locale,
            timeZone: calendar.timeZone,
        )

        var lines: [String] = []
        if startText == endText {
            lines.append(String(localized: "Date: \(startText)"))
        } else {
            lines.append(String(localized: "Range: \(startText) - \(endText)"))
        }

        if let calendarName = request.calendarName {
            lines.append(String(localized: "Calendar: \(calendarName)"))
        }
        if let query = request.query {
            lines.append(String(localized: "Search: \(query)"))
        }
        if !request.includeAllDay {
            lines.append(String(localized: "All-day events excluded"))
        }
        return lines.joined(separator: "\n")
    }

    private func fetchCalendarEvents(
        eventStore: EKEventStore,
        startDate: Date,
        endDate: Date,
        calendar selectedCalendar: EKCalendar?,
        query: String?,
        includeAllDay: Bool,
        catalog: [CalendarToolsShared.CalendarSummary],
    ) -> String {
        let catalogLine = CalendarToolsShared.formatCalendarCatalog(catalog)
        let calendars = selectedCalendar.map { [$0] }
        let predicate = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
        let events = eventStore.events(matching: predicate)

        let filteredEvents = events.filter { event in
            if !includeAllDay, event.isAllDay { return false }
            return Self.matchesQuery(
                query,
                title: event.title,
                location: event.location,
                notes: event.notes,
                url: event.url,
            )
        }

        if filteredEvents.isEmpty {
            let dateFormatter = DateFormatter()
            dateFormatter.dateStyle = .medium
            let startText = dateFormatter.string(from: startDate)
            let endText = dateFormatter.string(from: endDate)

            let emptyMessage: String
            if query != nil || selectedCalendar != nil || !includeAllDay {
                emptyMessage = String(localized: "No events found for the specified criteria.")
            } else if startText == endText {
                emptyMessage = String(localized: "No events found for \(startText).")
            } else {
                emptyMessage = String(localized: "No events found between \(startText) and \(endText).")
            }
            return [catalogLine, "", emptyMessage].joined(separator: "\n")
        }

        let dayKeyFormatter = DateFormatter()
        dayKeyFormatter.dateStyle = .full
        dayKeyFormatter.timeStyle = .none

        let timeFormatter = DateFormatter()
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short

        let alertDateFormatter = DateFormatter()
        alertDateFormatter.dateStyle = .medium
        alertDateFormatter.timeStyle = .short

        var eventsByDay: [Date: [EKEvent]] = [:]
        let currentCalendar = Calendar.current
        for event in filteredEvents {
            guard let eventStart = event.startDate else { continue }
            let dayStart = currentCalendar.startOfDay(for: eventStart)
            eventsByDay[dayStart, default: []].append(event)
        }

        var lines: [String] = [catalogLine, ""]
        for day in eventsByDay.keys.sorted() {
            lines.append("# \(dayKeyFormatter.string(from: day))")
            lines.append("")

            let sortedEvents = (eventsByDay[day] ?? []).sorted { lhs, rhs in
                if lhs.isAllDay != rhs.isAllDay { return lhs.isAllDay }
                return (lhs.startDate ?? .distantFuture) < (rhs.startDate ?? .distantFuture)
            }

            for event in sortedEvents {
                let title = CalendarToolsShared.displayTitle(of: event)
                let calendarTitle = CalendarToolsShared.displayCalendarName(of: event)
                let id = event.eventIdentifier ?? ""

                var header = "- **\(title)**"
                if event.isAllDay {
                    header += " (\(String(localized: "All day")))"
                } else if let eventStart = event.startDate, let eventEnd = event.endDate {
                    header += " (\(timeFormatter.string(from: eventStart)) - \(timeFormatter.string(from: eventEnd)))"
                }
                header += " [\(calendarTitle)]"
                if !id.isEmpty {
                    header += " [id: \(id)]"
                }
                if event.hasRecurrenceRules {
                    header += " (\(String(localized: "Recurring")))"
                }
                lines.append(header)

                if let location = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !location.isEmpty {
                    lines.append("  \(String(localized: "Location")): \(location)")
                }
                if let notes = event.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                    let firstLine = notes.split(whereSeparator: \.isNewline).first.map(String.init) ?? notes
                    lines.append("  \(String(localized: "Notes")): \(firstLine)")
                }
                if let url = event.url {
                    lines.append("  \(String(localized: "URL")): \(url.absoluteString)")
                }
                if let alarms = event.alarms, !alarms.isEmpty {
                    let alarmTexts = alarms.compactMap { alarm -> String? in
                        if let absoluteDate = alarm.absoluteDate {
                            return alertDateFormatter.string(from: absoluteDate)
                        }
                        let minutes = Int(round(-alarm.relativeOffset / 60.0))
                        if minutes >= 0 {
                            return CalendarToolsShared.formatAlertMinutes(minutes)
                        }
                        return nil
                    }
                    if !alarmTexts.isEmpty {
                        lines.append("  \(String(localized: "Alert")): \(alarmTexts.joined(separator: ", "))")
                    }
                }
            }
            lines.append("")
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
