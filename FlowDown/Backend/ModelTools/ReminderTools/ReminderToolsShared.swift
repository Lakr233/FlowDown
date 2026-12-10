import EventKit
import Foundation

enum ReminderToolsShared {
    static let errorDomain = "MTReminderTool"
    typealias CalendarMatch = EventKitToolsShared.CalendarMatch

    struct ReminderListSummary: Equatable, Sendable {
        let title: String
        let isDefault: Bool
    }

    static func requireAccess() async throws {
        guard (try? await EKEventStore().requestFullAccessToReminders()) ?? false else { throw authorizationDeniedError() }
    }
    static func withExistingReminder<Value>(id: String, _ body: (EKReminder) -> Value) -> Value? {
        EventKitToolsShared.withExistingItem(for: .reminder, fetch: { fetchReminder(id: id, eventStore: $0) }, body)
    }
    static func parseISODate(_ string: String, calendar: Calendar = .current) -> Date? { ModelToolDateParser.parse(string, calendar: calendar)?.date }
    static func dueDateComponents(from string: String, calendar: Calendar = .current) -> DateComponents? { ModelToolDateParser.dueDateComponents(from: string, calendar: calendar) }
    static func parseLocalDay(_ string: String, calendar: Calendar = .current) -> Date? {
        guard let parsed = ModelToolDateParser.parse(string, calendar: calendar), parsed.isDateOnly else { return nil }
        return calendar.startOfDay(for: parsed.date)
    }

    /// Parses semantic priority (`"none"`, `"low"`, `"medium"`, `"high"`) or legacy EventKit integers (`0`, `1`, `5`, `9`).
    static func parsePriority(_ rawValue: Any) throws -> Int {
        if let stringValue = rawValue as? String {
            switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "", "none": return 0
            case "high": return 1
            case "medium": return 5
            case "low": return 9
            default: break
            }
        } else if let intValue = ModelToolArguments.extractInt(rawValue), [0, 1, 5, 9].contains(intValue) {
            return intValue
        }
        throw ModelToolError.invalidArguments(String(localized: "Invalid priority. Use \"none\", \"low\", \"medium\", or \"high\"."))
    }

    static func priorityLabel(_ value: Int) -> String {
        switch value {
        case 0: String(localized: "None")
        case 1 ... 4: String(localized: "High")
        case 5: String(localized: "Medium")
        case 6 ... 9: String(localized: "Low")
        default: "\(value)"
        }
    }

    static func listSummaries(in eventStore: EKEventStore) -> [ReminderListSummary] {
        let defaultID = eventStore.defaultCalendarForNewReminders()?.calendarIdentifier
        return EventKitToolsShared.sortedCalendars(in: eventStore, for: .reminder, defaultID: defaultID).map {
            ReminderListSummary(title: $0.title, isDefault: $0.calendarIdentifier == defaultID)
        }
    }

    static func formatListCatalog(_ lists: [ReminderListSummary]) -> String {
        guard !lists.isEmpty else { return String(localized: "Reminders lists: none") }
        let items = lists.map { $0.isDefault ? "\($0.title) (\(String(localized: "default")))" : $0.title }
        return String(localized: "Reminders lists: \(items.joined(separator: ", "))")
    }

    static func matchCalendarTitle(_ name: String, in titles: [String]) -> CalendarMatch {
        EventKitToolsShared.matchCalendarTitle(name, in: titles)
    }

    static func resolveCalendarRequiringName(named name: String, eventStore: EKEventStore) throws -> EKCalendar {
        let candidates = eventStore.calendars(for: .reminder)
        let titles = candidates.map(\.title)
        switch matchCalendarTitle(name, in: titles) {
        case .useDefault:
            guard let calendar = eventStore.defaultCalendarForNewReminders() else {
                throw EventKitToolsShared.makeError(domain: errorDomain, code: 500, message: String(localized: "No default Reminders list is available."))
            }
            return calendar
        case let .matched(index): return candidates[index]
        case .notFound: throw listNotFoundError(name, availableNames: titles)
        }
    }

    static func authorizationDeniedError() -> NSError {
        EventKitToolsShared.makeError(domain: errorDomain, code: 403, message: String(localized: "Reminders access denied. Please enable Reminders access in Settings."))
    }
    static func listNotFoundError(_ name: String, availableNames: [String] = []) -> NSError {
        let message = EventKitToolsShared.formattedNames(availableNames).map { list in
            String(localized: "No Reminders list named \"\(name)\" found. Available lists: \(list).")
        } ?? String(localized: "No Reminders list named \"\(name)\" found.")
        return EventKitToolsShared.makeError(domain: errorDomain, code: 404, message: message)
    }
    static func displayTitle(of reminder: EKReminder) -> String { reminder.title ?? String(localized: "Untitled") }
    static func displayListName(of reminder: EKReminder) -> String { reminder.calendar?.title ?? String(localized: "Reminders") }
    static func dueDate(of reminder: EKReminder) -> Date? { reminder.dueDateComponents.flatMap { Calendar.current.date(from: $0) } }
    static func fetchReminder(id: String, eventStore: EKEventStore) -> EKReminder? { eventStore.calendarItem(withIdentifier: id) as? EKReminder }
    static func requireReminder(id: String, eventStore: EKEventStore) throws -> EKReminder {
        guard let reminder = fetchReminder(id: id, eventStore: eventStore) else {
            throw ModelToolError.failure(String(localized: "Reminder with id \(id) not found."))
        }
        return reminder
    }

    static func formatReminders(_ reminders: [EKReminder], catalog: [ReminderListSummary]? = nil) -> String {
        let catalogLine = catalog.map(formatListCatalog)
        if reminders.isEmpty {
            let empty = String(localized: "No reminders found.")
            return catalogLine.map { [$0, "", empty].joined(separator: "\n") } ?? empty
        }
        let dateFmt = ModelToolDateParser.formatter(dateStyle: .medium, timeStyle: .short)
        let dateOnlyFmt = ModelToolDateParser.formatter(dateStyle: .medium, timeStyle: .none)
        let grouped = Dictionary(grouping: reminders, by: displayListName(of:))

        var lines: [String] = catalogLine.map { [$0, ""] } ?? []
        for (listName, items) in grouped.sorted(by: { $0.key < $1.key }) {
            lines.append("# \(listName)")
            lines.append("")
            for reminder in items.sorted(by: { (dueDate(of: $0) ?? .distantFuture) < (dueDate(of: $1) ?? .distantFuture) }) {
                var meta: [String] = []
                if let date = dueDate(of: reminder) {
                    let formattedDue = (reminder.dueDateComponents?.hour == nil ? dateOnlyFmt : dateFmt).string(from: date)
                    meta.append(String(localized: "due: \(formattedDue)"))
                }
                let alertDates = (reminder.alarms ?? []).compactMap(\.absoluteDate)
                if !alertDates.isEmpty { meta.append(String(localized: "alert: \(alertDates.map(dateFmt.string(from:)).joined(separator: ", "))")) }
                if reminder.priority != 0 { meta.append(String(localized: "priority: \(priorityLabel(reminder.priority))")) }
                let metaPart = meta.isEmpty ? "" : " (\(meta.joined(separator: ", ")))"
                lines.append("- \(reminder.isCompleted ? "[x]" : "[ ]") \(displayTitle(of: reminder))\(metaPart) [id: \(reminder.calendarItemIdentifier)]")
                if let notes = reminder.notes, !notes.isEmpty {
                    let firstLine = notes.split(whereSeparator: \.isNewline).first.map(String.init) ?? notes
                    lines.append("  \(String(localized: "Notes")): \(firstLine)")
                }
                if let url = reminder.url { lines.append("  \(String(localized: "URL")): \(url.absoluteString)") }
            }
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
