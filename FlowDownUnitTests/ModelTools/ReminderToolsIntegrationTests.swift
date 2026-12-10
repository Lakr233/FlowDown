@testable import FlowDown
import EventKit
import Foundation
import Testing

@Suite(.serialized, .enabled(if: ReminderIntegrationGate.isEnabled))
struct ReminderToolsIntegrationTests {
    let environment: ReminderTestEnvironment
    init() async throws { environment = try await ReminderTestEnvironment.make() }

    @Test
    func `resolveCalendarRequiringName matches exact case-insensitive rejects typo and falls back`() throws {
        let store = environment.eventStore
        let expectedID = environment.calendar.calendarIdentifier
        #expect(try ReminderToolsShared.resolveCalendarRequiringName(named: environment.calendar.title, eventStore: store).calendarIdentifier == expectedID)
        #expect(try ReminderToolsShared.resolveCalendarRequiringName(named: environment.calendar.title.uppercased(), eventStore: store).calendarIdentifier == expectedID)
        #expect(throws: NSError.self) { try ReminderToolsShared.resolveCalendarRequiringName(named: "FlowDown-NonExistent-\(UUID().uuidString)", eventStore: store) }
        if store.defaultCalendarForNewReminders() != nil {
            #expect(try ReminderToolsShared.resolveCalendarRequiringName(named: "", eventStore: store).allowedEntityTypes.contains(.reminder))
        }
    }

    @Test
    func `add reminder round-trips query partial update completion delete and rejects typo move`() async throws {
        let store = environment.eventStore
        let calendar = environment.calendar
        let reminder = EKReminder(eventStore: store)
        reminder.title = "Integration target"
        reminder.notes = "starting notes"
        reminder.calendar = calendar
        reminder.priority = 5
        reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: Date().addingTimeInterval(3600))
        try store.save(reminder, commit: true)
        environment.track(reminder)
        let id = reminder.calendarItemIdentifier

        let predicate = store.predicateForReminders(in: [calendar])
        let fetched = try await fetchReminders(store: store, predicate: predicate)
        #expect(fetched.contains { $0.calendarItemIdentifier == id })
        let formatted = ReminderToolsShared.formatReminders(fetched)
        #expect(formatted.contains("Integration target") && formatted.contains("[id: \(id)]"))

        #expect(throws: NSError.self) { try applyChanges(.init(newListName: "FlowDown-NonExistent-\(UUID().uuidString)"), to: reminder, eventStore: store) }

        try applyChanges(.init(newTitle: "Integration renamed", notes: .clear, dueDate: .clear, priority: .clear), to: reminder, eventStore: store)
        let reloaded = try #require(ReminderToolsShared.fetchReminder(id: id, eventStore: store))
        #expect(reloaded.title == "Integration renamed" && (reloaded.notes == nil || reloaded.notes?.isEmpty == true) && reloaded.dueDateComponents == nil && reloaded.priority == 0)

        try applyChanges(.init(completed: true), to: reloaded, eventStore: store)
        let completed = try await fetchReminders(store: store, predicate: store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: [calendar]))
        #expect(completed.contains { $0.calendarItemIdentifier == id })

        try store.remove(reloaded, commit: true)
        environment.untrack(id)
        #expect(try await !fetchReminders(store: store, predicate: predicate).contains { $0.calendarItemIdentifier == id })
    }

    private func applyChanges(_ changes: MTUpdateReminderTool.ParsedChanges, to reminder: EKReminder, eventStore: EKEventStore) throws {
        try MTUpdateReminderTool.apply(changes, to: reminder, eventStore: eventStore)
        try eventStore.save(reminder, commit: true)
    }

    private func fetchReminders(store: EKEventStore, predicate: NSPredicate) async throws -> [EKReminder] {
        try await withCheckedThrowingContinuation { cont in
            store.fetchReminders(matching: predicate) { cont.resume(returning: $0 ?? []) }
        }
    }
}

enum ReminderIntegrationGate {
    static let enableFlag = "FLOWDOWN_ENABLE_REMINDER_INTEGRATION"
    static var isEnabled: Bool { ProcessInfo.processInfo.environment[enableFlag] == "1" }
}

final class ReminderTestEnvironment: @unchecked Sendable {
    let eventStore: EKEventStore
    let calendar: EKCalendar
    private var trackedIds: Set<String> = []

    private init(eventStore: EKEventStore, calendar: EKCalendar) {
        self.eventStore = eventStore
        self.calendar = calendar
    }

    static func make() async throws -> ReminderTestEnvironment {
        let store = EKEventStore()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.requestFullAccessToReminders { granted, error in
                if let error {
                    cont.resume(throwing: error)
                } else if !granted {
                    cont.resume(throwing: NSError(domain: "ReminderTestEnvironment", code: 2, userInfo: [NSLocalizedDescriptionKey: "Reminders access not granted to test host."]))
                } else {
                    cont.resume(returning: ())
                }
            }
        }
        guard let source = store.defaultCalendarForNewReminders()?.source ?? store.sources.first(where: { $0.sourceType == .local || $0.sourceType == .calDAV }) else {
            throw NSError(domain: "ReminderTestEnvironment", code: 1, userInfo: [NSLocalizedDescriptionKey: "No EventKit source supports reminders. Grant access or run on a host with a Reminders source."])
        }
        let calendar = EKCalendar(for: .reminder, eventStore: store)
        calendar.title = "FlowDown-Test-\(UUID().uuidString.prefix(8))"
        calendar.source = source
        try store.saveCalendar(calendar, commit: true)
        return ReminderTestEnvironment(eventStore: store, calendar: calendar)
    }

    func track(_ reminder: EKReminder) { trackedIds.insert(reminder.calendarItemIdentifier) }
    func untrack(_ id: String) { trackedIds.remove(id) }

    deinit {
        for id in trackedIds {
            if let reminder = eventStore.calendarItem(withIdentifier: id) as? EKReminder { try? eventStore.remove(reminder, commit: false) }
        }
        try? eventStore.removeCalendar(calendar, commit: true)
    }
}
