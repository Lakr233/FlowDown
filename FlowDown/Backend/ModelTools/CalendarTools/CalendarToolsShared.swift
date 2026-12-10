//
//  CalendarToolsShared.swift
//  FlowDown
//
//  Created by 秋星桥 on 8/12/26.
//

import EventKit
import Foundation

enum CalendarToolsShared {
    static let errorDomain = "MTCalendarTool"

    enum CalendarMatch: Equatable {
        case useDefault
        case matched(Int)
        case notFound
    }

    struct CalendarSummary: Equatable, Sendable {
        let title: String
        let isDefault: Bool
        let isWritable: Bool
    }

    /// Asks for calendar access using whichever API the running OS provides.
    /// Returns whether it was granted, and the error EventKit gave when the
    /// request itself failed.
    static func requestAccess() async -> (granted: Bool, error: (any Swift.Error)?) {
        let eventStore = EKEventStore()
        do {
            let granted: Bool
            if #available(iOS 17, macCatalyst 17, *) {
                granted = try await eventStore.requestFullAccessToEvents()
            } else {
                granted = try await eventStore.requestAccess(to: .event)
            }
            return (granted, nil)
        } catch {
            return (false, error)
        }
    }

    /// Requests Calendar access and throws `authorizationDeniedError` when denied.
    static func requireAccess() async throws {
        let access = await requestAccess()
        guard access.granted else {
            throw authorizationDeniedError(detail: access.error?.localizedDescription)
        }
    }

    /// Whether Calendar access is already granted without prompting the user.
    static var hasAccess: Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(iOS 17, macCatalyst 17, *) {
            return status == .fullAccess
        } else {
            return status == .authorized
        }
    }

    /// Runs `body` on the event `id` names for approval summaries.
    /// Reads only when access is already granted so describing a call never prompts.
    static func withExistingEvent<Value>(id: String, _ body: (EKEvent) -> Value) -> Value? {
        guard hasAccess else { return nil }
        let eventStore = EKEventStore()
        return withExtendedLifetime(eventStore) {
            fetchEvent(id: id, eventStore: eventStore).map(body)
        }
    }

    static func fetchEvent(id: String, eventStore: EKEventStore) -> EKEvent? {
        eventStore.event(withIdentifier: id)
            ?? (eventStore.calendarItem(withIdentifier: id) as? EKEvent)
    }

    static func requireEvent(id: String, eventStore: EKEventStore) throws -> EKEvent {
        guard let event = fetchEvent(id: id, eventStore: eventStore) else {
            throw ModelToolError.failure(String(localized: "Calendar event with id \(id) not found."))
        }
        return event
    }

    static func calendarSummaries(in eventStore: EKEventStore) -> [CalendarSummary] {
        let defaultID = eventStore.defaultCalendarForNewEvents?.calendarIdentifier
        return eventStore.calendars(for: .event)
            .sorted { lhs, rhs in
                let lhsDefault = lhs.calendarIdentifier == defaultID
                let rhsDefault = rhs.calendarIdentifier == defaultID
                if lhsDefault != rhsDefault { return lhsDefault }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            .map { calendar in
                CalendarSummary(
                    title: calendar.title,
                    isDefault: calendar.calendarIdentifier == defaultID,
                    isWritable: calendar.allowsContentModifications,
                )
            }
    }

    /// Concise single-line catalog of available calendars for query output.
    static func formatCalendarCatalog(_ summaries: [CalendarSummary]) -> String {
        guard !summaries.isEmpty else {
            return String(localized: "Calendars: none")
        }
        let items = summaries.map { summary -> String in
            var tags: [String] = []
            if summary.isDefault {
                tags.append(String(localized: "default"))
            }
            if !summary.isWritable {
                tags.append(String(localized: "read-only"))
            }
            if tags.isEmpty {
                return summary.title
            }
            return "\(summary.title) (\(tags.joined(separator: ", ")))"
        }
        return String(localized: "Calendars: \(items.joined(separator: ", "))")
    }

    static func matchCalendarTitle(_ name: String, in titles: [String]) -> CalendarMatch {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .useDefault }
        if let index = titles.firstIndex(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return .matched(index)
        }
        return .notFound
    }

    /// Resolves an optional calendar filter for queries. Empty/nil returns nil (all calendars).
    static func resolveCalendarForQuery(
        named name: String?,
        eventStore: EKEventStore,
    ) throws -> EKCalendar? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        let candidates = eventStore.calendars(for: .event)
        switch matchCalendarTitle(trimmed, in: candidates.map(\.title)) {
        case .useDefault:
            return nil
        case let .matched(index):
            return candidates[index]
        case .notFound:
            throw calendarNotFoundError(trimmed, availableNames: candidates.map(\.title))
        }
    }

    /// Resolves a writable calendar for creating or moving an event.
    static func resolveWritableCalendar(
        named name: String?,
        eventStore: EKEventStore,
    ) throws -> EKCalendar {
        let candidates = eventStore.calendars(for: .event)
        let writable = candidates.filter(\.allowsContentModifications)
        let writableNames = writable.map(\.title)
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if trimmed.isEmpty {
            if let defaultCalendar = eventStore.defaultCalendarForNewEvents,
               defaultCalendar.allowsContentModifications
            {
                return defaultCalendar
            }
            if let fallback = writable.first {
                return fallback
            }
            throw NSError(
                domain: errorDomain,
                code: 500,
                userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "No writable calendar is available."),
                ],
            )
        }

        // Prefer a writable calendar when multiple calendars share the same name.
        if let writableMatch = writable.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return writableMatch
        }
        if let readOnlyMatch = candidates.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            throw readOnlyCalendarError(readOnlyMatch.title, writableNames: writableNames)
        }
        throw calendarNotFoundError(trimmed, availableNames: writableNames, writableOnly: true)
    }

    static func authorizationDeniedError(detail: String? = nil) -> NSError {
        let message: String = if let detail, !detail.isEmpty {
            String(localized: "Calendar access denied: \(detail). Please enable calendar access in Settings.")
        } else {
            String(localized: "Calendar access denied. Please enable calendar access in Settings.")
        }
        return NSError(
            domain: errorDomain,
            code: 403,
            userInfo: [NSLocalizedDescriptionKey: message],
        )
    }

    static func calendarNotFoundError(
        _ name: String,
        availableNames: [String],
        writableOnly: Bool = false,
    ) -> NSError {
        let uniqueNames = uniqueSorted(availableNames)
        let message: String
        if uniqueNames.isEmpty {
            message = String(localized: "No calendar named \"\(name)\" found.")
        } else if writableOnly {
            let list = uniqueNames.joined(separator: ", ")
            message = String(localized: "No writable calendar named \"\(name)\" found. Available writable calendars: \(list).")
        } else {
            let list = uniqueNames.joined(separator: ", ")
            message = String(localized: "No calendar named \"\(name)\" found. Available calendars: \(list).")
        }
        return NSError(
            domain: errorDomain,
            code: 404,
            userInfo: [NSLocalizedDescriptionKey: message],
        )
    }

    static func readOnlyCalendarError(
        _ name: String,
        writableNames: [String],
    ) -> NSError {
        let uniqueNames = uniqueSorted(writableNames)
        let message: String
        if uniqueNames.isEmpty {
            message = String(localized: "Calendar \"\(name)\" is read-only and cannot be modified.")
        } else {
            let list = uniqueNames.joined(separator: ", ")
            message = String(localized: "Calendar \"\(name)\" is read-only. Available writable calendars: \(list).")
        }
        return NSError(
            domain: errorDomain,
            code: 403,
            userInfo: [NSLocalizedDescriptionKey: message],
        )
    }

    static func parseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme,
              !scheme.isEmpty
        else {
            throw ModelToolError.invalidArguments(
                String(localized: "Invalid URL format. Include a scheme such as https://."),
            )
        }
        return url
    }

    static func parseSpan(_ raw: String?) throws -> EKSpan {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch trimmed {
        case "", "this":
            return .thisEvent
        case "future":
            return .futureEvents
        default:
            throw ModelToolError.invalidArguments(
                String(localized: "Invalid span. Use \"this\" or \"future\"."),
            )
        }
    }

    static func displayTitle(of event: EKEvent) -> String {
        if let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return String(localized: "Untitled Event")
    }

    static func displayCalendarName(of event: EKEvent) -> String {
        event.calendar?.title ?? String(localized: "Calendar")
    }

    static func formatAlertMinutes(_ minutes: Int) -> String {
        if minutes == 0 {
            return String(localized: "At time of event")
        }
        return String(localized: "\(minutes) min before")
    }

    static func formatEventTime(
        start: Date,
        end: Date,
        isAllDay: Bool,
        calendar: Calendar = .current,
        locale: Locale = .current,
    ) -> String {
        if isAllDay {
            let dateFormatter = DateFormatter()
            dateFormatter.locale = locale
            dateFormatter.timeZone = calendar.timeZone
            dateFormatter.dateStyle = .medium
            dateFormatter.timeStyle = .none
            if calendar.isDate(start, inSameDayAs: end) {
                return "\(dateFormatter.string(from: start)) (\(String(localized: "All day")))"
            }
            return "\(dateFormatter.string(from: start)) - \(dateFormatter.string(from: end)) (\(String(localized: "All day")))"
        }

        let dateTimeFormatter = DateFormatter()
        dateTimeFormatter.locale = locale
        dateTimeFormatter.timeZone = calendar.timeZone
        dateTimeFormatter.dateStyle = .medium
        dateTimeFormatter.timeStyle = .short

        if calendar.isDate(start, inSameDayAs: end) {
            let timeFormatter = DateFormatter()
            timeFormatter.locale = locale
            timeFormatter.timeZone = calendar.timeZone
            timeFormatter.dateStyle = .none
            timeFormatter.timeStyle = .short
            return "\(dateTimeFormatter.string(from: start)) - \(timeFormatter.string(from: end))"
        }
        return "\(dateTimeFormatter.string(from: start)) - \(dateTimeFormatter.string(from: end))"
    }

    private static func uniqueSorted(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for name in names where !name.isEmpty {
            if seen.insert(name).inserted {
                result.append(name)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}
