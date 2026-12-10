import EventKit
import Foundation

enum EventKitToolsShared {
    enum CalendarMatch: Equatable { case useDefault, matched(Int), notFound }

    static func hasAccess(for entityType: EKEntityType) -> Bool { EKEventStore.authorizationStatus(for: entityType) == .fullAccess }

    /// Reads only when access is already granted so approval summaries never prompt;
    /// keeps the store alive until `body` finishes reading the fetched item.
    static func withExistingItem<Item, Value>(for entityType: EKEntityType, fetch: (EKEventStore) -> Item?, _ body: (Item) -> Value) -> Value? {
        guard hasAccess(for: entityType) else { return nil }
        let store = EKEventStore()
        return withExtendedLifetime(store) { fetch(store).map(body) }
    }

    static func matchCalendarTitle(_ name: String, in titles: [String]) -> CalendarMatch {
        guard let trimmed = name.nilIfEmpty else { return .useDefault }
        return titles.firstIndex { $0.caseInsensitiveCompare(trimmed) == .orderedSame }.map(CalendarMatch.matched) ?? .notFound
    }

    static func sortedCalendars(in store: EKEventStore, for entityType: EKEntityType, defaultID: String?) -> [EKCalendar] {
        store.calendars(for: entityType).sorted { lhs, rhs in
            let l = lhs.calendarIdentifier == defaultID
            let r = rhs.calendarIdentifier == defaultID
            return l != r ? l : lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    static func formattedNames(_ names: [String]) -> String? {
        var seen = Set<String>()
        let unique = names.filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return unique.isEmpty ? nil : unique.joined(separator: ", ")
    }

    static func matchesQuery(_ query: String?, fields: [String?]) -> Bool {
        guard let trimmed = query?.nilIfEmpty else { return true }
        return fields.contains { $0?.localizedCaseInsensitiveContains(trimmed) == true }
    }

    static func perform(_ work: () throws -> Void, failure: (Error) -> String) throws {
        do { try work() } catch { throw ModelToolError.failure(failure(error)) }
    }
    static func makeError(domain: String, code: Int, message: String) -> NSError {
        NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

extension ModelToolFieldUpdate {
    func applyAlarm(on item: EKCalendarItem, make: (Value) -> EKAlarm) {
        if case .unchanged = self { return }
        for alarm in item.alarms ?? [] { item.removeAlarm(alarm) }
        if case let .set(value) = self { item.addAlarm(make(value)) }
    }
}

enum CalendarToolsShared {
    static let errorDomain = "MTCalendarTool"
    typealias CalendarMatch = EventKitToolsShared.CalendarMatch

    struct CalendarSummary: Equatable, Sendable {
        let title: String
        let isDefault: Bool
        let isWritable: Bool
    }

    static func requireAccess() async throws {
        do {
            guard try await EKEventStore().requestFullAccessToEvents() else { throw authorizationDeniedError() }
        } catch let error as NSError where error.domain == errorDomain {
            throw error
        } catch {
            throw authorizationDeniedError(detail: error.localizedDescription)
        }
    }

    static func withExistingEvent<Value>(id: String, _ body: (EKEvent) -> Value) -> Value? {
        EventKitToolsShared.withExistingItem(for: .event, fetch: { fetchEvent(id: id, eventStore: $0) }, body)
    }
    static func fetchEvent(id: String, eventStore: EKEventStore) -> EKEvent? {
        eventStore.event(withIdentifier: id) ?? (eventStore.calendarItem(withIdentifier: id) as? EKEvent)
    }
    static func requireEvent(id: String, eventStore: EKEventStore) throws -> EKEvent {
        guard let event = fetchEvent(id: id, eventStore: eventStore) else {
            throw ModelToolError.failure(String(localized: "Calendar event with id \(id) not found."))
        }
        return event
    }
    static func requireWritableCalendar(for event: EKEvent, eventStore: EKEventStore) throws {
        guard let calendar = event.calendar, !calendar.allowsContentModifications else { return }
        let writable = eventStore.calendars(for: .event).filter(\.allowsContentModifications).map(\.title)
        throw readOnlyCalendarError(calendar.title, writableNames: writable)
    }
    static func calendarSummaries(in eventStore: EKEventStore) -> [CalendarSummary] {
        let defaultID = eventStore.defaultCalendarForNewEvents?.calendarIdentifier
        return EventKitToolsShared.sortedCalendars(in: eventStore, for: .event, defaultID: defaultID).map {
            CalendarSummary(title: $0.title, isDefault: $0.calendarIdentifier == defaultID, isWritable: $0.allowsContentModifications)
        }
    }

    static func formatCalendarCatalog(_ summaries: [CalendarSummary]) -> String {
        guard !summaries.isEmpty else { return String(localized: "Calendars: none") }
        let items = summaries.map { s -> String in
            let tags = [s.isDefault ? String(localized: "default") : nil, s.isWritable ? nil : String(localized: "read-only")].compactMap(\.self)
            return tags.isEmpty ? s.title : "\(s.title) (\(tags.joined(separator: ", ")))"
        }
        return String(localized: "Calendars: \(items.joined(separator: ", "))")
    }

    static func resolveCalendarForQuery(named name: String?, eventStore: EKEventStore) throws -> EKCalendar? {
        guard let trimmed = name?.nilIfEmpty else { return nil }
        let candidates = eventStore.calendars(for: .event)
        switch EventKitToolsShared.matchCalendarTitle(trimmed, in: candidates.map(\.title)) {
        case .useDefault: return nil
        case let .matched(index): return candidates[index]
        case .notFound: throw calendarNotFoundError(trimmed, availableNames: candidates.map(\.title))
        }
    }

    static func resolveWritableCalendar(named name: String?, eventStore: EKEventStore) throws -> EKCalendar {
        let candidates = eventStore.calendars(for: .event)
        let writable = candidates.filter(\.allowsContentModifications)
        let writableNames = writable.map(\.title)
        guard let trimmed = name?.nilIfEmpty else {
            if let defaultCal = eventStore.defaultCalendarForNewEvents, defaultCal.allowsContentModifications { return defaultCal }
            if let fallback = writable.first { return fallback }
            throw EventKitToolsShared.makeError(domain: errorDomain, code: 500, message: String(localized: "No writable calendar is available."))
        }
        // Prefer a writable calendar when multiple calendars share the same name.
        if let match = writable.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) { return match }
        if let readOnly = candidates.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            throw readOnlyCalendarError(readOnly.title, writableNames: writableNames)
        }
        throw calendarNotFoundError(trimmed, availableNames: writableNames, writableOnly: true)
    }

    static func authorizationDeniedError(detail: String? = nil) -> NSError {
        let message = if let detail, !detail.isEmpty {
            String(localized: "Calendar access denied: \(detail). Please enable calendar access in Settings.")
        } else {
            String(localized: "Calendar access denied. Please enable calendar access in Settings.")
        }
        return EventKitToolsShared.makeError(domain: errorDomain, code: 403, message: message)
    }
    static func calendarNotFoundError(_ name: String, availableNames: [String], writableOnly: Bool = false) -> NSError {
        let message = if let list = EventKitToolsShared.formattedNames(availableNames) {
            writableOnly
                ? String(localized: "No writable calendar named \"\(name)\" found. Available writable calendars: \(list).")
                : String(localized: "No calendar named \"\(name)\" found. Available calendars: \(list).")
        } else {
            String(localized: "No calendar named \"\(name)\" found.")
        }
        return EventKitToolsShared.makeError(domain: errorDomain, code: 404, message: message)
    }
    static func readOnlyCalendarError(_ name: String, writableNames: [String]) -> NSError {
        let message = EventKitToolsShared.formattedNames(writableNames).map { list in
            String(localized: "Calendar \"\(name)\" is read-only. Available writable calendars: \(list).")
        } ?? String(localized: "Calendar \"\(name)\" is read-only and cannot be modified.")
        return EventKitToolsShared.makeError(domain: errorDomain, code: 403, message: message)
    }
    static func parseURL(_ raw: String) throws -> URL {
        guard let trimmed = raw.nilIfEmpty, let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty else {
            throw ModelToolError.invalidArguments(String(localized: "Invalid URL format. Include a scheme such as https://."))
        }
        return url
    }
    static func parseSpan(from arguments: ModelToolArguments) throws -> EKSpan {
        guard arguments.hasKey("span") else { return .thisEvent }
        switch arguments.string("span")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "this": return .thisEvent
        case "future": return .futureEvents
        default: throw ModelToolError.invalidArguments(String(localized: "Invalid span. Use \"this\" or \"future\"."))
        }
    }
    static func displayTitle(of event: EKEvent) -> String { event.title?.nilIfEmpty ?? String(localized: "Untitled Event") }
    static func displayCalendarName(of event: EKEvent) -> String { event.calendar?.title ?? String(localized: "Calendar") }
    static func formatAlertMinutes(_ minutes: Int) -> String {
        minutes == 0 ? String(localized: "At time of event") : String(localized: "\(minutes) min before")
    }

    static func formatEventTime(start: Date, end: Date, isAllDay: Bool, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let sameDay = calendar.isDate(start, inSameDayAs: end)
        if isAllDay {
            let fmt = ModelToolDateParser.formatter(dateStyle: .medium, timeStyle: .none, locale: locale, timeZone: calendar.timeZone)
            let range = sameDay ? fmt.string(from: start) : "\(fmt.string(from: start)) - \(fmt.string(from: end))"
            return "\(range) (\(String(localized: "All day")))"
        }
        let dtFmt = ModelToolDateParser.formatter(dateStyle: .medium, timeStyle: .short, locale: locale, timeZone: calendar.timeZone)
        let endFmt = sameDay ? ModelToolDateParser.formatter(dateStyle: .none, timeStyle: .short, locale: locale, timeZone: calendar.timeZone) : dtFmt
        return "\(dtFmt.string(from: start)) - \(endFmt.string(from: end))"
    }
}
