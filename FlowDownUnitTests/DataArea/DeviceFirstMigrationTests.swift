import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// A migration has two parts: this device, whose conversations can be used from then on, and after it what the previous
/// iCloud history adds. What happens in between is kept, and closed in between it goes on with the second part.
@Suite(.serialized, .globalAppState)
struct DeviceFirstMigrationTests {
    typealias F = DataAreaFixtures

    private static var coordinator: DataAreaMigrationCoordinator { .shared }
    private static let here = OldAppData.chatIds
    private static let elsewhere = (1 ... 3).map { "e0e0e0e0-0000-4000-8000-00000000000\($0)" }
    private static let sentText = "sent in 6.0", pulledText = "sent in 5.x elsewhere"

    enum Start: CaseIterable, Sendable {
        /// The first launch after the update.
        case launch
        /// "Migrate Data", after everything was moved before.
        case person
    }

    // MARK: The Order

    @Test(arguments: Start.allCases) @MainActor
    func `the conversations of this device can be used while the previous iCloud history is read`(start: Start) async throws {
        try await Self.with("order", start) { device, history, begin in
            let seen = Self.progress()
            begin()
            try await history.waitUntilAsked()
            try await ConvTest.waitUntil(timeout: .seconds(5)) { Self.coordinator.uiSnapshot.value.progress.phase == .pullingLegacyCloud }
            let area = try #require(FDConvDataArea.activeArea)
            #expect(Set(Self.here).isSubset(of: device.conversationIds(in: area)))
            #expect(Self.here.allSatisfy { ConversationManager.shared.conversation(identifier: $0) != nil })
            let page = Self.page
            #expect(page.steps.map(\.kind) == [.smallFiles, .conversations, .legacyCloud])
            #expect(page.steps.map(\.status) == [.completed, .completed, .running(detail: nil)])

            history.answer()
            await device.settle()
            #expect(device.conversationIds(in: area) == (Self.here + Self.elsewhere).sorted())
            let shown = seen.all
            #expect(shown.filter { $0.phase == .completed }.count == 1 && shown.last?.phase == .completed, "\(shown)")
            let reading = try #require(shown.firstIndex { $0.phase == .pullingLegacyCloud })
            #expect(Set(shown[..<reading].filter { $0.phase == .conversations }.map(\.total)) == [Self.here.count], "\(shown)")
            // The history names one of this device, too.
            #expect(Set(shown[reading...].filter { $0.phase == .conversations && $0.total > 0 }.map(\.total)) == [Self.elsewhere.count + 1], "\(shown)")
        }
    }

    @Test @MainActor
    func `the row of the previous iCloud waits, reads, then has the bar`() async throws {
        try await Self.with("rows", .person) { device, history, begin in
            var states: [MigrationProgressViewState] = []
            let subscription = Self.coordinator.uiSnapshot.dropFirst().sink { states.append(.make(from: $0)) }
            defer { subscription.cancel() }
            history.answer()
            begin()
            await device.settle()
            #expect(states.allSatisfy { $0.steps.count == 3 })
            let rows = states.map { state -> Int in
                switch (state.steps[1].status, state.steps[2].status) {
                case (.pending, .pending), (.running, .pending): 0
                case (.completed, .running) where state.steps[2].fraction == nil: 1
                case (.completed, .running): 2
                case (.completed, .completed): 3
                default: -1
                }
            }
            #expect(rows == rows.sorted() && Set(rows) == [0, 1, 2, 3], "\(rows)")
        }
    }

    // MARK: In Between

    @Test(arguments: Start.allCases) @MainActor
    func `what is said and deleted in between stays`(start: Start) async throws {
        try await Self.with("between", start) { device, history, begin in
            history.touchesBoth = true
            begin()
            try await history.waitUntilAsked()
            let area = try #require(FDConvDataArea.activeArea)
            try await ConvTest.waitUntil(timeout: .seconds(5)) { Set(Self.here).isSubset(of: device.conversationIds(in: area)) }
            try Self.sendMore(in: Self.here[0], root: area.conversationsURL)
            ConversationManager.shared.deleteConversation(identifier: Self.here[1])
            await DataAreaQueue.drainAllQueues()
            try #require(!device.conversationIds(in: area).contains(Self.here[1]))

            history.answer()
            await device.settle()
            #expect(device.conversationIds(in: area) == ([Self.here[0]] + Self.elsewhere).sorted())
            #expect(ConversationManager.shared.conversation(identifier: Self.here[1]) == nil)
            let text = try Self.text(of: Self.here[0], in: area)
            #expect(text.contains(Self.sentText) && text.contains(Self.pulledText))
        }
    }

    @Test(arguments: Start.allCases) @MainActor
    func `closed in between, the next launch goes on with the previous iCloud, and leaves this device alone`(start: Start) async throws {
        try await Self.with("closed", start) { device, history, begin in
            begin()
            try await history.waitUntilAsked()
            let gone = OSAllocatedUnfairLock(initialState: [String]())
            await device.startAgain {
                Self.coordinator.beforeItemHook = { key, _ in if key.kind == .conversation { gone.withLock { $0.append(key.id) } } }
                history.answer()
            }
            #expect(gone.withLock { $0 }.sorted() == ([Self.here[0]] + Self.elsewhere).sorted())
            let area = try #require(FDConvDataArea.activeArea)
            #expect(device.conversationIds(in: area) == (Self.here + Self.elsewhere).sorted())
            #expect(MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).legacyPullCompletedOnce)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: start == .person))
        }
    }

    @Test(arguments: Start.allCases) @MainActor
    func `one that cannot be moved uses one attempt per launch`(start: Start) async throws {
        struct Broken: Error {}
        try await Self.with("attempts", start) { device, history, begin in
            Self.coordinator.itemFailureHook = { if $0.id == Self.here[0] { throw Broken() } }
            history.answer()
            begin()
            await device.settle()
            #expect(Self.coordinator.failedItems.value.map(\.attempts) == [1])
            _ = try await device.launch()
            #expect(Self.coordinator.failedItems.value.map(\.attempts) == [2])

            Self.coordinator.itemFailureHook = nil
            _ = try await device.launch()
            #expect(Self.coordinator.failedItems.value.isEmpty)
            let area = try #require(FDConvDataArea.activeArea)
            #expect(device.conversationIds(in: area) == (Self.here + Self.elsewhere).sorted())
        }
    }

    // MARK: Conversations Deleted Outside The App

    @Test(arguments: [false, true]) @MainActor
    func `Migrate Data looks for each once, first here, then in the previous iCloud`(isClosed: Bool) async throws {
        try await Self.with("gone-\(isClosed)", .person) { device, history, begin in
            try FileManager.default.removeItem(at: device.sandbox.container.appendingPathComponent("FlowDown", isDirectory: true))
            await device.startAgain()
            let area = try #require(FDConvDataArea.activeArea)
            try #require(Self.old(in: area, device).isEmpty)
            begin()
            try await history.waitUntilAsked()
            try #require(Self.old(in: area, device) == Self.here.sorted())

            // Deleted again, in Files. The history names it, with nothing new.
            try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: Self.here[0], root: area.conversationsURL)))
            if isClosed {
                await device.startAgain { history.answer() }
            } else {
                history.answer()
                await device.settle()
            }
            #expect(Self.old(in: area, device) == ([Self.here[1]] + Self.elsewhere).sorted())
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    // MARK: What Came Of It

    @Test @MainActor
    func `the finished page says what came from where, also after the app was closed`() async throws {
        try await Self.with("counts", .person) { device, history, begin in
            ConversationManager.shared.deleteConversation(identifier: Self.here[1])
            await DataAreaQueue.drainAllQueues()
            history.answer()
            begin()
            await device.settle()
            for isStartedAgain in [false, true] {
                if isStartedAgain { await device.startAgain() }
                let snapshot = Self.coordinator.uiSnapshot.value
                #expect(snapshot.progress.phase == .completed && !snapshot.isUnfinished)
                #expect(snapshot.deviceConversationCount == 1 && snapshot.deletedConversationCount == 1)
                #expect(snapshot.addedConversationCount == Self.elsewhere.count)
                #expect(Self.page.title == String(localized: "All Moved"))
                #expect(Self.page.groups.map { $0.items.last?.result } == ["1", String(localized: "3 conversations added")])
            }
        }
    }

    @Test
    func `the state of an earlier build has no such numbers, and is read all the same`() throws {
        var state = MigrationState(targetAreaIdentity: "area")
        state.conversationsCompleted = true
        (state.deviceConversationCount, state.addedConversationCount, state.deletedConversationCount) = (312, 46, 3)
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(MigrationState.self, from: data) == state)

        var older = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["deviceConversationCount", "addedConversationCount", "deletedConversationCount"] {
            #expect(older.removeValue(forKey: key) != nil)
        }
        let read = try JSONDecoder().decode(MigrationState.self, from: JSONSerialization.data(withJSONObject: older))
        (state.deviceConversationCount, state.addedConversationCount, state.deletedConversationCount) = (nil, nil, nil)
        #expect(read == state)
    }

    // MARK: Without The Previous iCloud

    @Test @MainActor
    func `offline at the first launch it is paused, not finished, until the rest is there`() async throws {
        try await Self.with("offline", .launch) { device, history, begin in
            history.isOffline = true
            history.answer()
            begin()
            await device.settle()
            #expect(Self.page.title == String(localized: "Update Paused"))
            #expect(Self.page.steps.map(\.status) == [.completed, .completed, .skippedOffline])
            #expect(Self.page.actionBar.primaryAction == .tryAgain && Self.page.actionBar.secondaryAction == .dismissLater)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: false))

            history.isOffline = false
            await Self.coordinator.appWillEnterForeground().value
            await device.settle()
            #expect(Self.page.title == String(localized: "All Moved"))
            #expect(Self.page.actionBar.primaryAction == .getStarted)
            MigrationFlow(entry: .progress).finish()
            #expect(Self.coordinator.currentSession == nil)
        }
    }

    // MARK: Helpers

    @MainActor
    private static var page: MigrationProgressViewState { .make(from: coordinator.uiSnapshot.value) }

    /// A device with two old chats, and a history that waits for `answer`. `begin` starts the migration.
    @MainActor
    private static func with(
        _ label: String, _ start: Start, _ body: (SyncedDevice, History, @MainActor () -> Void) async throws -> Void,
    ) async throws {
        let history = History()
        try await SyncedDevice.with("first-\(label)-\(start)", puller: history, oldDatabase: OldAppData.seed) { device in
            switch start {
            case .launch:
                try await body(device, history) { coordinator.startAtLaunch() }
            case .person:
                history.answer()
                let area = try await device.launch()
                try #require(device.conversationIds(in: area) == (here + elsewhere).sorted())
                coordinator.endSession()
                history.waitAgain()
                try await body(device, history) { coordinator.openSession() }
            }
        }
    }

    /// Without the empty chat the app makes when there is none.
    @MainActor
    private static func old(in area: any DataArea, _ device: SyncedDevice) -> [String] {
        device.conversationIds(in: area).filter((here + elsewhere).contains)
    }

    private static func sendMore(in id: String, root: URL) throws {
        let store = try FDConvStore.open(conversationId: id, creation: OldAppData.date, root: root, createIfMissing: false)
        defer { store.close() }
        try store.append(FDConvStore.Record(
            parentId: store.tree.activeLeafId,
            body: .message(.user(PIUserMessage(content: .text(sentText), timestamp: ConversationTimestamp.milliseconds(of: Date())))),
        ))
    }

    private static func text(of id: String, in area: any DataArea) throws -> String {
        let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
        return try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: package)), as: UTF8.self)
    }

    @MainActor
    private static func progress() -> Seen {
        let seen = Seen()
        seen.watching = coordinator.progress.dropFirst().sink { update in seen.list.withLock { $0.append(update) } }
        return seen
    }

    private final class Seen: @unchecked Sendable {
        let list = OSAllocatedUnfairLock(initialState: [MigrationProgress]())
        var watching: AnyCancellable?
        var all: [MigrationProgress] { list.withLock { $0 } }
    }

    /// Three conversations of another device, and one of this one that is no newer there; with `touchesBoth` something was
    /// said in both of this device.
    private final class History: LegacyCloudKitPulling, @unchecked Sendable {
        private struct State {
            var waits = true, isOffline = false, touchesBoth = false
            var isAsked = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var isOffline: Bool {
            get { state.withLock { $0.isOffline } }
            set { state.withLock { $0.isOffline = newValue } }
        }

        var touchesBoth: Bool {
            get { state.withLock { $0.touchesBoth } }
            set { state.withLock { $0.touchesBoth = newValue } }
        }

        func answer() { state.withLock { $0.waits = false } }
        func waitAgain() { state.withLock { s in (s.waits, s.isAsked) = (true, false) } }

        @MainActor
        func waitUntilAsked() async throws {
            try await ConvTest.waitUntil(timeout: .seconds(20)) { state.withLock { $0.isAsked } }
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            state.withLock { $0.isAsked = true }
            while state.withLock({ $0.waits }) {
                guard !Task.isCancelled else { return .deferred("The app was closed.") }
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard !Task.isCancelled else { return .deferred("The app was closed.") }
            let (isOffline, touchesBoth) = state.withLock { ($0.isOffline, $0.touchesBoth) }
            guard !isOffline else { return .deferred("offline") }
            var delta = LegacyPullDelta()
            for (number, id) in DeviceFirstMigrationTests.elsewhere.enumerated() {
                let date = OldAppData.date.addingTimeInterval(1000 + Double(number))
                delta.conversations.append(LegacyConversationRow(
                    objectId: id, title: "Elsewhere \(number + 1)", creation: date, shouldAutoRename: false, modified: date,
                ))
                delta.messages.append(Self.message(in: id, number: number, at: date))
            }
            let named = DeviceFirstMigrationTests.here
            delta.conversations.append(LegacyConversationRow(
                objectId: named[0], title: OldAppData.chatTitles[0], creation: OldAppData.date, shouldAutoRename: false,
                modified: OldAppData.date,
            ))
            if touchesBoth {
                for (number, id) in named.enumerated() {
                    delta.messages.append(Self.message(in: id, number: 10 + number, at: Date().addingTimeInterval(-60)))
                }
            }
            delta.nextChangeToken = Data("elsewhere".utf8)
            return .completed(delta)
        }

        private static func message(in id: String, number: Int, at date: Date) -> LegacyPulledMessage {
            LegacyPulledMessage(conversationId: id, row: LegacyMessageRow(
                objectId: "e0e0e0e0-0000-4000-8000-0000000001\(String(format: "%02d", number))", creation: date, modified: date,
                role: Message.Role.user.rawValue, document: DeviceFirstMigrationTests.pulledText,
            ))
        }
    }
}
