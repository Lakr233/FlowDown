//
//  UpdateCalendarTool.swift
//  FlowDown
//

import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTUpdateCalendarTool: ConfigurableModelTool, @unchecked Sendable {
    enum FieldUpdate<Value: Equatable>: Equatable {
        case unchanged
        case clear
        case set(Value)
    }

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
            title != nil
                || startDate != nil
                || endDate != nil
                || allDay != nil
                || calendarName != nil
                || location != .unchanged
                || notes != .unchanged
                || url != .unchanged
                || alertMinutes != .unchanged
        }
    }

    struct Request: Equatable {
        let eventId: String
        let changes: ParsedChanges
    }

    struct EventSnapshot: Equatable {
        let title: String?
        let startDate: Date?
        let endDate: Date?
        let isAllDay: Bool
        let calendarName: String?
        let location: String?
        let notes: String?
        let url: URL?
        let alertMinutes: Int?

        init(
            title: String? = nil,
            startDate: Date? = nil,
            endDate: Date? = nil,
            isAllDay: Bool = false,
            calendarName: String? = nil,
            location: String? = nil,
            notes: String? = nil,
            url: URL? = nil,
            alertMinutes: Int? = nil,
        ) {
            self.title = title
            self.startDate = startDate
            self.endDate = endDate
            self.isAllDay = isAllDay
            self.calendarName = calendarName
            self.location = location
            self.notes = notes
            self.url = url
            self.alertMinutes = alertMinutes
        }

        init(event: EKEvent) {
            title = event.title
            startDate = event.startDate
            endDate = event.endDate
            isAllDay = event.isAllDay
            calendarName = event.calendar?.title
            location = event.location
            notes = event.notes
            url = event.url
            if let alarm = event.alarms?.first, alarm.absoluteDate == nil {
                let minutes = Int(round(-alarm.relativeOffset / 60.0))
                alertMinutes = minutes >= 0 ? minutes : nil
            } else {
                alertMinutes = nil
            }
        }
    }

    var interfaceName: String {
        String(localized: "Update Calendar Event")
    }

    var argumentOrder: [String] {
        [
            "event_id",
            "title",
            "start_date",
            "end_date",
            "all_day",
            "calendar_name",
            "location",
            "notes",
            "url",
            "alert_minutes",
            "span",
        ]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "update_calendar_event",
            description: """
            Update an existing calendar event; get event_id from query_calendar_events first.
            Omit any field to leave it unchanged. Pass an empty string "" for location, notes, or url to clear it, or alert_minutes=-1 to remove all alerts.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "event_id": [
                        "type": "string",
                        "description": "eventIdentifier from query_calendar_events.",
                    ],
                    "title": [
                        "type": "string",
                        "description": "New event title (must be non-empty if provided).",
                    ],
                    "start_date": [
                        "type": "string",
                        "description": "New start date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "end_date": [
                        "type": "string",
                        "description": "New end date or time. Accepts YYYY-MM-DD, YYYY-MM-DD HH:mm (local time), or ISO 8601.",
                    ],
                    "all_day": [
                        "type": "boolean",
                        "description": "Set whether the event is all-day.",
                    ],
                    "calendar_name": [
                        "type": "string",
                        "description": "Move event to this existing writable calendar (case-insensitive).",
                    ],
                    "location": [
                        "type": "string",
                        "description": "New location, or empty string \"\" to clear.",
                    ],
                    "notes": [
                        "type": "string",
                        "description": "New notes, or empty string \"\" to clear.",
                    ],
                    "url": [
                        "type": "string",
                        "description": "New URL with scheme, or empty string \"\" to clear.",
                    ],
                    "alert_minutes": [
                        "type": "integer",
                        "description": "Alert trigger in minutes before start (>= 0), or -1 to clear all alerts.",
                    ],
                    "span": [
                        "type": "string",
                        "enum": ["this", "future"],
                        "description": "For recurring events: \"this\" (default) updates only this occurrence; \"future\" updates this and future occurrences.",
                    ],
                ],
                "required": ["event_id"],
                "additionalProperties": false,
            ],
            strict: false,
        )
    }

    static var controlObject: ConfigurableObject {
        .init(
            icon: "calendar",
            title: "Update Calendar Event",
            explain: "Allows LLM to update events in your calendar.",
            key: "wiki.qaq.ModelTools.UpdateCalendarTool.enabled",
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
        return CalendarToolsShared.withExistingEvent(id: request.eventId) { event in
            let snapshot = EventSnapshot(event: event)
            return Self.approvalSummaryText(for: request.changes, current: snapshot)
        }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await CalendarToolsShared.requireAccess()

        let eventStore = EKEventStore()
        let event = try CalendarToolsShared.requireEvent(id: request.eventId, eventStore: eventStore)

        guard request.changes.hasFieldChanges else {
            return ModelToolOutput(text: String(localized: "No changes specified; event left untouched."))
        }

        if let currentCalendar = event.calendar, !currentCalendar.allowsContentModifications {
            let writable = eventStore.calendars(for: .event)
                .filter(\.allowsContentModifications)
                .map(\.title)
            throw CalendarToolsShared.readOnlyCalendarError(currentCalendar.title, writableNames: writable)
        }

        try Self.apply(request.changes, to: event, eventStore: eventStore)

        do {
            try eventStore.save(event, span: request.changes.span, commit: true)
        } catch {
            throw ModelToolError.failure(
                String(localized: "Failed to update event: \(error.localizedDescription)"),
            )
        }

        let title = CalendarToolsShared.displayTitle(of: event)
        return ModelToolOutput(text: String(localized: "Event updated: \(title)"))
    }

    static func parse(
        _ arguments: ModelToolArguments,
        calendar: Calendar = .current,
    ) throws -> Request {
        guard let eventId = arguments.nonEmptyString("event_id") else {
            throw ModelToolError.invalidArguments(String(localized: "event_id is required."))
        }
        let changes = try parseChanges(from: arguments, calendar: calendar)
        return Request(eventId: eventId, changes: changes)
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
            changes.title = title
        }

        if arguments.hasKey("start_date") {
            guard let raw = arguments.nonEmptyString("start_date"),
                  let parsed = ModelToolDateParser.parse(raw, calendar: calendar)
            else {
                throw ModelToolDateParser.invalidDateError(field: "start_date")
            }
            changes.startDate = parsed
        }

        if arguments.hasKey("end_date") {
            guard let raw = arguments.nonEmptyString("end_date"),
                  let parsed = ModelToolDateParser.parse(raw, calendar: calendar)
            else {
                throw ModelToolDateParser.invalidDateError(field: "end_date")
            }
            changes.endDate = parsed
        }

        if arguments.hasKey("all_day") {
            guard let allDay = arguments.optionalBool("all_day") else {
                throw ModelToolError.invalidArguments(String(localized: "all_day must be a boolean."))
            }
            changes.allDay = allDay
        }

        if arguments.hasKey("calendar_name") {
            guard let calendarName = arguments.nonEmptyString("calendar_name") else {
                throw ModelToolError.invalidArguments(String(localized: "calendar_name cannot be empty."))
            }
            changes.calendarName = calendarName
        }

        if arguments.hasKey("location") {
            guard let raw = arguments.optionalString("location") else {
                throw ModelToolError.invalidArguments(String(localized: "location must be a string."))
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            changes.location = trimmed.isEmpty ? .clear : .set(trimmed)
        }

        if arguments.hasKey("notes") {
            guard let raw = arguments.optionalString("notes") else {
                throw ModelToolError.invalidArguments(String(localized: "notes must be a string."))
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            changes.notes = trimmed.isEmpty ? .clear : .set(raw)
        }

        if arguments.hasKey("url") {
            guard let raw = arguments.optionalString("url") else {
                throw ModelToolError.invalidArguments(String(localized: "url must be a string."))
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                changes.url = .clear
            } else {
                changes.url = try .set(CalendarToolsShared.parseURL(trimmed))
            }
        }

        if arguments.hasKey("alert_minutes") {
            guard let minutes = arguments.optionalInt("alert_minutes"), minutes >= -1 else {
                throw ModelToolError.invalidArguments(
                    String(localized: "alert_minutes must be -1 (clear) or an integer 0 or greater."),
                )
            }
            changes.alertMinutes = minutes == -1 ? .clear : .set(minutes)
        }

        if arguments.hasKey("span") {
            guard let rawSpan = arguments.optionalString("span") else {
                throw ModelToolError.invalidArguments(String(localized: "Invalid span. Use \"this\" or \"future\"."))
            }
            changes.span = try CalendarToolsShared.parseSpan(rawSpan)
        }

        // Validate direct start/end consistency when both are provided.
        if let start = changes.startDate, let end = changes.endDate {
            let effectiveAllDay = changes.allDay ?? (start.isDateOnly && end.isDateOnly)
            let resolvedStart = effectiveAllDay ? calendar.startOfDay(for: start.date) : start.date
            let resolvedEnd = effectiveAllDay ? calendar.startOfDay(for: end.date) : end.date
            if resolvedEnd < resolvedStart {
                throw ModelToolError.invalidArguments(
                    String(localized: "end_date must be on or after start_date."),
                )
            }
        }

        return changes
    }

    static func apply(
        _ changes: ParsedChanges,
        to event: EKEvent,
        eventStore: EKEventStore,
        calendar: Calendar = .current,
    ) throws {
        if let title = changes.title {
            event.title = title
        }

        let targetAllDay = changes.allDay ?? event.isAllDay
        let existingStart = event.startDate ?? Date()
        let existingEnd = event.endDate ?? existingStart.addingTimeInterval(3600)
        let originalDuration = max(0, existingEnd.timeIntervalSince(existingStart))

        var newStart = existingStart
        var newEnd = existingEnd

        if let parsedStart = changes.startDate, let parsedEnd = changes.endDate {
            newStart = parsedStart.date
            newEnd = parsedEnd.date
        } else if let parsedStart = changes.startDate {
            newStart = parsedStart.date
            newEnd = newStart.addingTimeInterval(originalDuration)
        } else if let parsedEnd = changes.endDate {
            newEnd = parsedEnd.date
        }

        if targetAllDay {
            newStart = calendar.startOfDay(for: newStart)
            newEnd = calendar.startOfDay(for: newEnd)
        }

        if newEnd < newStart {
            throw ModelToolError.invalidArguments(
                String(localized: "end_date must be on or after start_date."),
            )
        }

        if changes.allDay != nil || changes.startDate != nil || changes.endDate != nil {
            event.isAllDay = targetAllDay
            event.startDate = newStart
            event.endDate = newEnd
        }

        if let calendarName = changes.calendarName {
            event.calendar = try CalendarToolsShared.resolveWritableCalendar(
                named: calendarName,
                eventStore: eventStore,
            )
        }

        switch changes.location {
        case .unchanged:
            break
        case .clear:
            event.location = nil
        case let .set(value):
            event.location = value
        }

        switch changes.notes {
        case .unchanged:
            break
        case .clear:
            event.notes = nil
        case let .set(value):
            event.notes = value
        }

        switch changes.url {
        case .unchanged:
            break
        case .clear:
            event.url = nil
        case let .set(value):
            event.url = value
        }

        switch changes.alertMinutes {
        case .unchanged:
            break
        case .clear:
            for alarm in event.alarms ?? [] {
                event.removeAlarm(alarm)
            }
        case let .set(minutes):
            for alarm in event.alarms ?? [] {
                event.removeAlarm(alarm)
            }
            event.addAlarm(EKAlarm(relativeOffset: TimeInterval(-minutes * 60)))
        }
    }

    static func approvalSummaryText(
        for changes: ParsedChanges,
        current: EventSnapshot,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> String {
        let title = current.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? current.title!
            : String(localized: "Untitled Event")
        let lines = summarizeChanges(changes, current: current, calendar: calendar, locale: locale)
        guard !lines.isEmpty else { return title }
        return title + "\n\n" + lines.joined(separator: "\n")
    }

    static func summarizeChanges(
        _ changes: ParsedChanges,
        current: EventSnapshot,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> [String] {
        var lines: [String] = []
        let cleared = String(localized: "(cleared)")

        if let newTitle = changes.title {
            lines.append(String(localized: "Title: \(current.title ?? "-") → \(newTitle)"))
        }

        if let parsedStart = changes.startDate {
            let effectiveAllDay = changes.allDay ?? current.isAllDay
            let newText = ModelToolDateParser.formatDisplayDate(
                parsedStart.date,
                isDateOnly: effectiveAllDay || parsedStart.isDateOnly,
                locale: locale,
                timeZone: calendar.timeZone,
            )
            if let oldStart = current.startDate {
                let oldText = ModelToolDateParser.formatDisplayDate(
                    oldStart,
                    isDateOnly: current.isAllDay,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                lines.append(String(localized: "Start: \(oldText) → \(newText)"))
            } else {
                lines.append(String(localized: "Start → \(newText)"))
            }
        }

        if let parsedEnd = changes.endDate {
            let effectiveAllDay = changes.allDay ?? current.isAllDay
            let newText = ModelToolDateParser.formatDisplayDate(
                parsedEnd.date,
                isDateOnly: effectiveAllDay || parsedEnd.isDateOnly,
                locale: locale,
                timeZone: calendar.timeZone,
            )
            if let oldEnd = current.endDate {
                let oldText = ModelToolDateParser.formatDisplayDate(
                    oldEnd,
                    isDateOnly: current.isAllDay,
                    locale: locale,
                    timeZone: calendar.timeZone,
                )
                lines.append(String(localized: "End: \(oldText) → \(newText)"))
            } else {
                lines.append(String(localized: "End → \(newText)"))
            }
        }

        if let newAllDay = changes.allDay {
            let oldText = current.isAllDay ? String(localized: "Yes") : String(localized: "No")
            let newText = newAllDay ? String(localized: "Yes") : String(localized: "No")
            lines.append(String(localized: "All Day: \(oldText) → \(newText)"))
        }

        if let newCalendar = changes.calendarName {
            if let oldCalendar = current.calendarName, !oldCalendar.isEmpty {
                lines.append(String(localized: "Calendar: \(oldCalendar) → \(newCalendar)"))
            } else {
                lines.append(String(localized: "Calendar → \(newCalendar)"))
            }
        }

        switch changes.location {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "Location → \(cleared)"))
        case let .set(newLocation):
            if let oldLocation = current.location, !oldLocation.isEmpty {
                lines.append(String(localized: "Location: \(oldLocation) → \(newLocation)"))
            } else {
                lines.append(String(localized: "Location → \(newLocation)"))
            }
        }

        switch changes.notes {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "Notes → \(cleared)"))
        case let .set(newNotes):
            lines.append(String(localized: "Notes → \(newNotes)"))
        }

        switch changes.url {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "URL → \(cleared)"))
        case let .set(newURL):
            if let oldURL = current.url {
                lines.append(String(localized: "URL: \(oldURL.absoluteString) → \(newURL.absoluteString)"))
            } else {
                lines.append(String(localized: "URL → \(newURL.absoluteString)"))
            }
        }

        switch changes.alertMinutes {
        case .unchanged:
            break
        case .clear:
            lines.append(String(localized: "Alert → \(cleared)"))
        case let .set(minutes):
            let newText = CalendarToolsShared.formatAlertMinutes(minutes)
            if let oldMinutes = current.alertMinutes {
                let oldText = CalendarToolsShared.formatAlertMinutes(oldMinutes)
                lines.append(String(localized: "Alert: \(oldText) → \(newText)"))
            } else {
                lines.append(String(localized: "Alert → \(newText)"))
            }
        }

        if changes.span == .futureEvents {
            lines.append(String(localized: "Applies to this and future events."))
        }

        return lines
    }
}
