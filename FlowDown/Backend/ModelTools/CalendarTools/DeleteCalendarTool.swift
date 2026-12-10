//
//  DeleteCalendarTool.swift
//  FlowDown
//

import ChatClientKit
import ConfigurableKit
import EventKit
import Foundation

final class MTDeleteCalendarTool: ConfigurableModelTool, @unchecked Sendable {
    struct Request: Equatable {
        let eventId: String
        let span: EKSpan
    }

    var interfaceName: String {
        String(localized: "Delete Calendar Event")
    }

    var argumentOrder: [String] {
        ["event_id", "span"]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "delete_calendar_event",
            description:
            "Permanently delete a calendar event, after the user confirms. Get event_id from query_calendar_events first.",
            parameters: [
                "type": "object",
                "properties": [
                    "event_id": [
                        "type": "string",
                        "description": "eventIdentifier from query_calendar_events.",
                    ],
                    "span": [
                        "type": "string",
                        "enum": ["this", "future"],
                        "description": "For recurring events: \"this\" (default) deletes only this occurrence; \"future\" deletes this and future occurrences.",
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
            title: "Delete Calendar Event",
            explain: "Allows LLM to delete events from your calendar.",
            key: "wiki.qaq.ModelTools.DeleteCalendarTool.enabled",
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
            Self.formatApprovalSummary(
                title: CalendarToolsShared.displayTitle(of: event),
                startDate: event.startDate,
                endDate: event.endDate,
                isAllDay: event.isAllDay,
                calendarName: CalendarToolsShared.displayCalendarName(of: event),
                span: request.span,
            )
        }
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        try await CalendarToolsShared.requireAccess()

        let eventStore = EKEventStore()
        let event = try CalendarToolsShared.requireEvent(id: request.eventId, eventStore: eventStore)

        if let currentCalendar = event.calendar, !currentCalendar.allowsContentModifications {
            let writable = eventStore.calendars(for: .event)
                .filter(\.allowsContentModifications)
                .map(\.title)
            throw CalendarToolsShared.readOnlyCalendarError(currentCalendar.title, writableNames: writable)
        }

        let title = CalendarToolsShared.displayTitle(of: event)
        do {
            try eventStore.remove(event, span: request.span, commit: true)
        } catch {
            throw ModelToolError.failure(
                String(localized: "Failed to delete event: \(error.localizedDescription)"),
            )
        }
        return ModelToolOutput(text: String(localized: "Event deleted: \(title)"))
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        guard let eventId = arguments.nonEmptyString("event_id") else {
            throw ModelToolError.invalidArguments(String(localized: "event_id is required."))
        }
        let span: EKSpan
        if arguments.hasKey("span") {
            guard let raw = arguments.optionalString("span") else {
                throw ModelToolError.invalidArguments(String(localized: "Invalid span. Use \"this\" or \"future\"."))
            }
            span = try CalendarToolsShared.parseSpan(raw)
        } else {
            span = .thisEvent
        }
        return Request(eventId: eventId, span: span)
    }

    static func formatApprovalSummary(
        title: String,
        startDate: Date?,
        endDate: Date?,
        isAllDay: Bool,
        calendarName: String,
        span: EKSpan,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> String {
        var lines = [title]
        if let startDate, let endDate {
            let formatted = CalendarToolsShared.formatEventTime(
                start: startDate,
                end: endDate,
                isAllDay: isAllDay,
                calendar: calendar,
                locale: locale,
            )
            lines.append(formatted)
        }
        lines.append(String(localized: "Calendar: \(calendarName)"))
        if span == .futureEvents {
            lines.append(String(localized: "Applies to this and future events."))
        }
        lines.append("")
        lines.append(String(localized: "This cannot be undone."))
        return lines.joined(separator: "\n")
    }
}
