//
//  AddCalendarTool.swift
//  FlowDown
//
//  Created by 秋星桥 on 2/27/25.
//

import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTAddCalendarTool: ConfigurableModelTool, @unchecked Sendable {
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
                let dateText = CalendarToolsShared.formatEventTime(
                    start: startDate,
                    end: endDate,
                    isAllDay: true,
                    calendar: calendar,
                    locale: locale,
                )
                lines.append(String(localized: "Date: \(dateText)"))
            } else {
                let startText = ModelToolDateParser.formatDisplayDate(
                    startDate,
                    isDateOnly: false,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                let endText = ModelToolDateParser.formatDisplayDate(
                    endDate,
                    isDateOnly: false,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                lines.append(String(localized: "Start: \(startText)"))
                lines.append(String(localized: "End: \(endText)"))
            }

            if let calendarName {
                lines.append(String(localized: "Calendar: \(calendarName)"))
            }
            if let location {
                lines.append(String(localized: "Location: \(location)"))
            }
            if let alertMinutes {
                lines.append(String(localized: "Alert: \(CalendarToolsShared.formatAlertMinutes(alertMinutes))"))
            }
            if let url {
                lines.append(String(localized: "URL: \(url.absoluteString)"))
            }
            if let notes {
                lines.append(String(localized: "Notes: \(notes)"))
            }
            return lines
        }
    }

    var interfaceName: String {
        String(localized: "Add to Calendar")
    }

    var argumentOrder: [String] {
        ["title", "start_date", "end_date", "all_day", "calendar_name", "location", "notes", "url", "alert_minutes"]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "add_calendar_event",
            description: """
            Add an event to the user's calendar using structured fields.
            Dates accept local YYYY-MM-DD (inferred as all-day when end_date is omitted or also bare), local YYYY-MM-DD HH:mm, or ISO 8601.
            Omit optional fields you do not need.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "title": [
                        "type": "string",
                        "description": "Event title, non-empty.",
                    ],
                    "start_date": [
                        "type": "string",
                        "description": "Event start date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "end_date": [
                        "type": "string",
                        "description": "Event end date or time. Defaults to the same day for all-day events, or 1 hour after start_date for timed events.",
                    ],
                    "all_day": [
                        "type": "boolean",
                        "description": "Whether this is an all-day event. Inferred automatically from bare YYYY-MM-DD dates when omitted.",
                    ],
                    "calendar_name": [
                        "type": "string",
                        "description": "Target writable calendar name (case-insensitive). Defaults to the user's default calendar.",
                    ],
                    "location": [
                        "type": "string",
                        "description": "Event location.",
                    ],
                    "notes": [
                        "type": "string",
                        "description": "Event notes or description.",
                    ],
                    "url": [
                        "type": "string",
                        "description": "Associated URL with a scheme such as https://.",
                    ],
                    "alert_minutes": [
                        "type": "integer",
                        "description": "Alert trigger in minutes before event start (0 or greater).",
                    ],
                ],
                "required": ["title", "start_date"],
                "additionalProperties": false,
            ],
            strict: false,
        )
    }

    static var controlObject: ConfigurableObject {
        .init(
            icon: "calendar",
            title: "Add to Calendar",
            explain: "Allows LLM to save events to your calendar.",
            key: "wiki.qaq.ModelTools.AddCalendarTool.enabled",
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
        return request.summaryLines().joined(separator: "\n")
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await CalendarToolsShared.requireAccess()

        let eventStore = EKEventStore()
        let calendar = try CalendarToolsShared.resolveWritableCalendar(
            named: request.calendarName,
            eventStore: eventStore,
        )

        let event = EKEvent(eventStore: eventStore)
        Self.apply(request, to: event, calendar: calendar)

        do {
            try eventStore.save(event, span: .thisEvent, commit: true)
        } catch {
            throw ModelToolError.failure(
                String(localized: "Failed to add event: \(error.localizedDescription)"),
            )
        }

        let id = event.eventIdentifier ?? ""
        return ModelToolOutput(text: String(localized: "Event added to calendar: \(request.title) [id: \(id)]"))
    }

    static func apply(_ request: Request, to event: EKEvent, calendar: EKCalendar) {
        event.title = request.title
        event.isAllDay = request.allDay
        event.startDate = request.startDate
        event.endDate = request.endDate
        event.calendar = calendar
        event.location = request.location
        event.notes = request.notes
        event.url = request.url
        if let alertMinutes = request.alertMinutes {
            event.addAlarm(EKAlarm(relativeOffset: TimeInterval(-alertMinutes * 60)))
        }
    }

    static func parse(
        _ arguments: ModelToolArguments,
        calendar: Calendar = .current,
    ) throws -> Request {
        guard let title = arguments.nonEmptyString("title") else {
            throw ModelToolError.invalidArguments(String(localized: "A non-empty title is required."))
        }
        guard let startRaw = arguments.nonEmptyString("start_date") else {
            throw ModelToolError.invalidArguments(String(localized: "start_date is required."))
        }
        guard let parsedStart = ModelToolDateParser.parse(startRaw, calendar: calendar) else {
            throw ModelToolDateParser.invalidDateError(field: "start_date")
        }

        let parsedEnd: ModelToolDateParser.ParsedDate?
        if let endRaw = arguments.nonEmptyString("end_date") {
            guard let end = ModelToolDateParser.parse(endRaw, calendar: calendar) else {
                throw ModelToolDateParser.invalidDateError(field: "end_date")
            }
            parsedEnd = end
        } else {
            parsedEnd = nil
        }

        let allDay: Bool
        if arguments.hasKey("all_day") {
            guard let explicit = arguments.optionalBool("all_day") else {
                throw ModelToolError.invalidArguments(String(localized: "all_day must be a boolean."))
            }
            allDay = explicit
        } else {
            allDay = parsedStart.isDateOnly && (parsedEnd == nil || parsedEnd?.isDateOnly == true)
        }

        let startDate: Date
        let endDate: Date
        if allDay {
            startDate = calendar.startOfDay(for: parsedStart.date)
            endDate = parsedEnd.map { calendar.startOfDay(for: $0.date) } ?? startDate
        } else {
            startDate = parsedStart.date
            endDate = parsedEnd?.date ?? startDate.addingTimeInterval(3600)
        }

        if endDate < startDate {
            throw ModelToolError.invalidArguments(
                String(localized: "end_date must be on or after start_date."),
            )
        }

        let calendarName = arguments.nonEmptyString("calendar_name")
        let location = arguments.nonEmptyString("location")
        let notes = arguments.nonEmptyString("notes")

        let url: URL?
        if let urlRaw = arguments.nonEmptyString("url") {
            url = try CalendarToolsShared.parseURL(urlRaw)
        } else {
            url = nil
        }

        let alertMinutes: Int?
        if arguments.hasKey("alert_minutes") {
            guard let minutes = arguments.optionalInt("alert_minutes"), minutes >= 0 else {
                throw ModelToolError.invalidArguments(
                    String(localized: "alert_minutes must be an integer 0 or greater."),
                )
            }
            alertMinutes = minutes
        } else {
            alertMinutes = nil
        }

        return Request(
            title: title,
            startDate: startDate,
            endDate: endDate,
            allDay: allDay,
            calendarName: calendarName,
            location: location,
            notes: notes,
            url: url,
            alertMinutes: alertMinutes,
        )
    }
}
