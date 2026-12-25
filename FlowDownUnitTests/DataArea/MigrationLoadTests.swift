import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// What the migration puts off to go easy on the device: a look at the whole old database, and the next conversation while the
/// device is hot. Neither may leave anything out of the list, or keep anybody waiting.
@Suite(.serialized, .globalAppState)
struct MigrationLoadTests {
    typealias F = DataAreaFixtures

    private static var coordinator: DataAreaMigrationCoordinator { .shared }
    private static var manager: ConversationManager { .shared }
    private static let elsewhere = "e0e0e0e0-0000-4000-8000-000000000001"

    // MARK: Whether the Old Database Lies Under the List

    @Test @MainActor
    func `whether the old database lies under the list is right in every state of a migration`() async throws {
        try await SyncedDevice.with("load-flag", oldDatabase: { try ManyOldConversations.seed(5, messages: 1, into: $0) }) { device in
            let failing = ManyOldConversations.id(2)
            let seen = OSAllocatedUnfairLock(initialState: [ConversationManager.LegacyOverlay]())
            let look: @Sendable (String) -> Void = { state in
                let overlay = MainActor.assumeIsolated { Self.expectRight(state) }
                seen.withLock { if $0.last != overlay { $0.append(overlay) } }
            }
            let lookAtEach: @Sendable (MigrationItemKey, Int) -> Void = { key, _ in DispatchQueue.main.sync { look("before \(key.id)") } }
            Self.manager.scanAll()
            look("before the data area is open")

            Self.coordinator.beforeItemHook = lookAtEach
            Self.coordinator.itemFailureHook = { if $0.id == failing { throw CocoaError(.fileReadCorruptFile) } }
            _ = try await device.launch()
            look("one failed")
            #expect(seen.withLock { $0 } == [.all, .failed([failing])])

            Self.coordinator.itemFailureHook = nil
            _ = try await Self.coordinator.retryFailedItems()
            look("all moved")
            #expect(Self.manager.legacyOverlay(in: FDConvDataArea.activeArea) == .none)

            Self.coordinator.openSession()
            await device.settle()
            look("moved again")

            _ = try await device.setSync(false)
            look("another data area")
            #expect(Self.manager.conversations.value.count == 5)
            _ = try await device.setSync(true)
            look("back again")

            // An older backup of the old app was put in its place, and has something more.
            let folder = device.sandbox.folder.appendingPathComponent("Objects.db", isDirectory: true)
            await device.startAgain {
                try? FileManager.default.removeItem(at: folder)
                do {
                    let seeder = try SQLiteTestSeeder(databaseDir: folder)
                    try ManyOldConversations.seed(7, messages: 1, into: seeder)
                    try seeder.checkpointAndClose()
                } catch { Issue.record(error) }
                Self.coordinator.beforeItemHook = lookAtEach
                look("another old database, not open yet")
            }
            look("another old database")
            #expect(Self.manager.conversations.value.count == 7)

            try await DataMaintenance.eraseAllData()
            look("erased")
            await device.settle()
            look("erased, a moment later")
            #expect(Self.manager.legacyOverlay(in: FDConvDataArea.activeArea) == .none)
        }
    }

    /// Against the table itself, and the state of the migration.
    @MainActor
    private static func expectRight(_ state: String, sourceLocation: SourceLocation = #_sourceLocation) -> ConversationManager.LegacyOverlay {
        let area = manager.activeDataAreaForConversations()
        let table = Set(legacyDB.conversationList().map { $0.id.lowercased() })
        let isUnderAll = area == nil || coordinator.shouldOverlayLegacyConversations(for: area)
        let expected = isUnderAll ? table : table.intersection(coordinator.failedConversationIds(for: area))
        let overlay = manager.legacyOverlay(in: area)
        #expect((overlay == .none) == expected.isEmpty, "\(state): \(overlay)", sourceLocation: sourceLocation)
        #expect(Set(manager.legacyConversationRowsForOverlay().map(\.id)) == expected, "\(state)", sourceLocation: sourceLocation)
        return overlay
    }

    // MARK: What Waits for the Next Look

    enum Reason: CaseIterable, Sendable {
        case somebodyScans, newConversation, renamedHere, deletedHere
        case ownWrite, removed, arrived, markerAdded, markerRemoved
        case background, switchOfDataArea
    }

    /// The next look is an hour away.
    @Test(arguments: Reason.allCases) @MainActor
    func `what the migration moved waits, and shows at once with anything a person can see`(reason: Reason) async throws {
        try await Self.whileMoving("load-now-\(reason)", interval: 3600) { device, database in
            Self.manager.scanAll()
            let reads = database.tableReads
            for number in 1 ... 20 { Self.change(ManyOldConversations.id(0), title: "Moved \(number)") }
            Self.change(Self.elsewhere, title: "Elsewhere")
            #expect(database.tableReads == reads)
            #expect(Self.titles[Self.elsewhere] == nil && Self.titles[ManyOldConversations.id(0)] == ManyOldConversations.title(0))
            #expect(Self.titles.count == 4)

            let other = ManyOldConversations.id(1)
            switch reason {
            case .somebodyScans:
                Self.manager.scanAll()
            case .newConversation:
                let new = Self.manager.createNewConversation()
                #expect(Self.titles[new.id] != nil)
            case .renamedHere:
                Self.manager.editConversation(identifier: other) { $0.update(\.title, to: "Renamed here") }
                #expect(Self.titles[other] == "Renamed here")
            case .deletedHere:
                Self.manager.deleteConversation(identifier: other)
                #expect(Self.titles[other] == nil)
            case .ownWrite:
                Self.change(other, title: "Said here") { $0.isOwnWrite = true }
                #expect(Self.titles[other] == "Said here")
            case .removed:
                Self.manager.applyIndexUpdate(Self.changes { $0.removedIds = [Self.elsewhere] })
                #expect(Self.titles[Self.elsewhere] == nil)
            case .arrived:
                Self.change(other, title: "Arrived") { $0.replacedPlaceholders = ["\(ConversationIndex.placeholderIdPrefix)somewhere": other] }
                #expect(Self.titles[other] == "Arrived")
            case .markerAdded:
                Self.manager.applyIndexUpdate(Self.changes { $0.deletedMarkersAdded = [other] })
                #expect(Self.titles[other] == nil)
            case .markerRemoved:
                Self.change(other, title: "Back again") { $0.deletedMarkersRemoved = [other] }
                #expect(Self.titles[other] == "Back again")
            case .background:
                Self.manager.perform(NSSelectorFromString("applicationDidEnterBackground"))
            case .switchOfDataArea:
                _ = await DataAreaSwitchCoordinator.shared.stopActiveSessionsAndWatchers()
                #expect(Self.manager.files.isHoldingList)
            }
            #expect(Self.titles[ManyOldConversations.id(0)] == "Moved 20")
            #expect((Self.titles[Self.elsewhere] == nil) == (reason == .removed))
            #expect(Self.manager.waitingChanges.withLockUnchecked { $0.ids.isEmpty && $0.timer == nil })
            _ = device
        }
    }

    @Test @MainActor
    func `the first change shows at once, and the last of many by itself`() async throws {
        try await Self.whileMoving("load-last", interval: 0.4) { _, _ in
            Self.manager.scanAll()
            try await ConvTest.waitUntil { Self.manager.waitingChanges.withLockUnchecked { ($0.listedAt ?? .now()) + 0.4 < .now() } }
            Self.change(ManyOldConversations.id(0), title: "First")
            #expect(Self.titles[ManyOldConversations.id(0)] == "First")

            var lists = 0
            let subscription = Self.manager.conversations.dropFirst().sink { _ in lists += 1 }
            defer { subscription.cancel() }
            let start = ContinuousClock.now
            for number in 1 ... 200 { Self.change(ManyOldConversations.id(0), title: "Number \(number)") }
            try await ConvTest.waitUntil { Self.titles[ManyOldConversations.id(0)] == "Number 200" }
            // One for what waited, and one more each time these went on for longer than the time between two looks.
            #expect(Double(lists) <= 2 + start.duration(to: .now) / .seconds(0.4))
        }
    }

    enum End: CaseIterable, Sendable { case finished, failed }

    @Test(arguments: End.allCases) @MainActor
    func `what came in last is in the list however the migration ends`(end: End) async throws {
        try await Self.whileMoving("load-end-\(end)", interval: end == .finished ? 3600 : 2) { device, _ in
            let area = try #require(FDConvDataArea.activeArea)
            Self.manager.scanAll()
            let package = try F.package(id: Self.elsewhere, entries: ["e0"], root: area.conversationsURL)
            Self.manager.files.activeReconciler?.reconcilePackage(at: package)
            if end == .failed { Self.coordinator.beforeItemHook = { key, _ in if key.id == ManyOldConversations.id(1) { throw CocoaError(.fileWriteUnknown) } } }
            Self.coordinator.resumePausedPhase2ForTesting()
            await device.settle()
            #expect(Self.coordinator.progress.value.phase == (end == .finished ? .completed : .stopped))
            if end == .failed { try await ConvTest.waitUntil(timeout: .seconds(10)) { Self.titles[Self.elsewhere] != nil } }
            #expect(Set(Self.titles.keys) == Set((0 ..< 4).map(ManyOldConversations.id) + [Self.elsewhere]))
        }
    }

    /// The migration says that all is moved before the index has told of the last ones.
    @Test @MainActor
    func `what waited takes no row with it when the old database is left out of the list meanwhile`() async throws {
        try await Self.whileMoving("load-retired", interval: 3600) { device, _ in
            let area = try #require(FDConvDataArea.activeArea)
            Self.manager.scanAll()
            Self.change(ManyOldConversations.id(0), title: "Moved")
            _ = try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { $0.conversationsCompleted = true }
            _ = try await Self.coordinator.ensureConversationMigrated(id: ManyOldConversations.id(0))
            try #require(Self.manager.legacyOverlay(in: area) == .none)

            Self.manager.showWaitingChanges()
            #expect(Self.titles.count == 4)
            #expect(Self.titles[ManyOldConversations.id(3)] == ManyOldConversations.title(3))
            _ = device
        }
    }

    /// The old iCloud is read once this device is done. It says that one conversation is gone, and has another one.
    @Test(arguments: [true, false]) @MainActor
    func `one that was deleted on another device leaves the list before the next one is moved`(oneFailed: Bool) async throws {
        let failing = ManyOldConversations.id(2)
        try await SyncedDevice.with(
            "load-deleted-\(oneFailed)", puller: DeletedElsewhere(), oldDatabase: { try ManyOldConversations.seed(3, messages: 1, into: $0) },
        ) { device in
            let seen = OSAllocatedUnfairLock(initialState: [(overlay: ConversationManager.LegacyOverlay, titles: [String: String])]())
            Self.coordinator.itemFailureHook = { if oneFailed, $0.id == failing { throw CocoaError(.fileReadCorruptFile) } }
            Self.coordinator.beforeItemHook = { key, _ in
                guard key.id == Self.elsewhere else { return }
                let now = DispatchQueue.main.sync {
                    MainActor.assumeIsolated { (Self.manager.legacyOverlay(in: FDConvDataArea.activeArea), Self.titles) }
                }
                seen.withLock { $0.append(now) }
            }
            let area = try await device.launch()
            #expect(device.conversationIds(in: area).contains(Self.elsewhere))
            let atNext = try #require(seen.withLock { $0.last })
            #expect(atNext.overlay == (oneFailed ? .failed([failing]) : .none))
            #expect(Set(atNext.titles.keys) == [ManyOldConversations.id(1), failing])
            #expect(Set(Self.titles.keys) == [ManyOldConversations.id(1), failing, Self.elsewhere])
        }
    }

    private struct DeletedElsewhere: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            var delta = LegacyPullDelta()
            delta.deletedRecordKeys = [LegacyDeletedRecordKey(tableName: Conversation.tableName, objectId: ManyOldConversations.id(0))]
            // Older than all others: it is moved last.
            let date = OldAppData.date.addingTimeInterval(-3600)
            delta.conversations = [LegacyConversationRow(
                objectId: MigrationLoadTests.elsewhere, title: "Elsewhere", creation: date, shouldAutoRename: false, modified: date,
            )]
            delta.messages = [LegacyPulledMessage(conversationId: MigrationLoadTests.elsewhere, row: LegacyMessageRow(
                objectId: "e0e0e0e0-0000-4000-8000-0000000000a1", creation: date, modified: date,
                role: Message.Role.user.rawValue, document: "Hello",
            ))]
            delta.nextChangeToken = Data("elsewhere".utf8)
            return .completed(delta)
        }
    }

    /// Four old conversations, none of them moved yet, with everything else of the launch done.
    @MainActor
    private static func whileMoving(
        _ label: String, interval: TimeInterval, _ body: (SyncedDevice, CountingOldDatabase) async throws -> Void,
    ) async throws {
        let before = ConversationManager.scanInterval
        defer { ConversationManager.scanInterval = before }
        try await SyncedDevice.with(label, oldDatabase: { try ManyOldConversations.seed(4, messages: 1, into: $0) }) { device in
            let database = CountingOldDatabase(AppEnvironment.current.legacyDatabase)
            AppEnvironment.swapForTesting(.init(legacyDatabase: database))
            coordinator.pausesBeforePhase2ForTesting = true
            coordinator.startAtLaunch()
            await coordinator.waitForLaunchReady()
            try await ConvTest.waitUntil(timeout: .seconds(20)) { manager.files.activeReconciler?.hasListed == true && !manager.isListingConversationFiles }
            await manager.files.activeReconciler?.drain()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            if let area = FDConvDataArea.activeArea { device.sandbox.track(area) }
            try #require(manager.legacyOverlay(in: FDConvDataArea.activeArea) == .all)
            ConversationManager.scanInterval = interval
            try await body(device, database)
        }
    }

    @MainActor
    private static var titles: [String: String] {
        Dictionary(uniqueKeysWithValues: manager.conversations.value.map { ($0.key, $0.value.title) })
    }

    private static func changes(_ configure: (inout ConversationIndexChangeSet) -> Void) -> ConversationIndexChangeSet {
        var changes = ConversationIndexChangeSet()
        configure(&changes)
        return changes
    }

    /// The index tells of the file of one conversation.
    @MainActor
    private static func change(_ id: String, title: String, _ configure: (inout ConversationIndexChangeSet) -> Void = { _ in }) {
        let ms = ConversationTimestamp.milliseconds(of: OldAppData.date)
        let entry = ConversationIndexEntry(
            id: id, packagePath: ConversationPackage.relativePath(conversationId: id, creationMilliseconds: ms), createdMs: ms, title: title, isDownloaded: true,
        )
        manager.applyIndexUpdate(changes {
            $0.upserted = [entry]
            configure(&$0)
        })
    }

    // MARK: A Hot Device

    private struct Moves: Sendable {
        var begun: [ContinuousClock.Instant] = []
        var looksAtHeat = 0
    }

    /// Each of the three conversations takes `took`.
    @MainActor
    private static func onDevice(
        _ label: String, heat: ProcessInfo.ThermalState, savesPower: Bool = false, took: TimeInterval,
        _ body: (SyncedDevice, OSAllocatedUnfairLock<Moves>) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with(label, oldDatabase: { try ManyOldConversations.seed(3, messages: 1, into: $0) }) { device in
            let moves = OSAllocatedUnfairLock(initialState: Moves())
            coordinator.heatProvider = {
                moves.withLock { $0.looksAtHeat += 1 }
                return (heat, savesPower)
            }
            coordinator.beforeItemHook = { key, _ in if key.kind == .conversation { moves.withLock { $0.begun.append(.now) } } }
            coordinator.itemFailureHook = { key in if key.kind == .conversation { Thread.sleep(forTimeInterval: took) } }
            try await body(device, moves)
        }
    }

    enum Heat: CaseIterable, Sendable {
        case cool, savesPower, serious, critical

        var state: ProcessInfo.ThermalState {
            switch self {
            case .cool, .savesPower: .nominal
            case .serious: .serious
            case .critical: .critical
            }
        }

        var times: Double {
            switch self {
            case .cool: 0
            case .savesPower, .serious: 1
            case .critical: 3
            }
        }
    }

    @Test(arguments: Heat.allCases) @MainActor
    func `a hot device rests between two conversations, for as long as one takes`(heat: Heat) async throws {
        let took = 0.4
        try await Self.onDevice("load-heat-\(heat)", heat: heat.state, savesPower: heat == .savesPower, took: took) { device, moves in
            var numbers: [Int] = []
            let subscription = Self.coordinator.progress.sink { if $0.phase == .conversations, numbers.last != $0.completed { numbers.append($0.completed) } }
            defer { subscription.cancel() }
            let area = try await device.launch()
            #expect(device.conversationIds(in: area).count == 3)
            #expect(numbers == [0, 1, 2, 3])
            let (begun, looks) = moves.withLock { ($0.begun, $0.looksAtHeat) }
            try #require(begun.count == 3)
            for (one, next) in zip(begun, begun.dropFirst()) {
                #expect(one.duration(to: next) >= .seconds(took * (1 + heat.times)))
            }
            // Nothing is looked at after the last one, nor more than once when there is nothing to rest for.
            if heat == .cool { #expect(looks == 2) }
        }
    }

    enum Asked: CaseIterable, Sendable { case tryAgain, deleteOldData }

    /// The sidebar stands still until these are over.
    @Test(arguments: Asked.allCases) @MainActor
    func `what a person asked for and waits for does not rest`(asked: Asked) async throws {
        try await Self.onDevice("load-asked-\(asked)", heat: .critical, took: 0.05) { device, moves in
            let slow = Self.coordinator.itemFailureHook
            Self.coordinator.itemFailureHook = { if $0.kind == .conversation { throw CocoaError(.fileReadCorruptFile) } }
            let area = try await device.launch()
            try #require(Self.coordinator.failedItems.value.count == 3)
            Self.coordinator.itemFailureHook = slow
            moves.withLock { $0 = Moves() }

            switch asked {
            case .tryAgain: _ = try await Self.coordinator.retryFailedItems()
            case .deleteOldData:
                // Everything is moved, but there is no old iCloud history here that could be read.
                await #expect(throws: LegacyDataCleanupError.notChecked) {
                    try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                        try await Self.coordinator.moveOldDataBeforeDeletion()
                    }
                }
            }
            #expect(device.conversationIds(in: area).count == 3)
            let (begun, looks) = moves.withLock { ($0.begun, $0.looksAtHeat) }
            #expect(begun.count == 3 && looks == 0)
        }
    }

    enum Interruption: CaseIterable, Sendable { case background, stopped, somebodyWaits }

    /// Without it the rest is five seconds long.
    @Test(arguments: Interruption.allCases) @MainActor
    func `the rest is over as soon as somebody waits or time is short`(interruption: Interruption) async throws {
        try await Self.onDevice("load-rest-\(interruption)", heat: .critical, took: 2) { device, moves in
            Self.coordinator.startAtLaunch()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { moves.withLock { $0.looksAtHeat > 0 } }
            #expect(moves.withLock { $0.begun.count } == 1)
            let start = ContinuousClock.now
            switch interruption {
            case .background:
                Self.coordinator.appDidEnterBackground()
                try await ConvTest.waitUntil(timeout: .seconds(20)) { moves.withLock { $0.begun.count } == 2 }
            case .stopped:
                await Self.coordinator.stopAndWait()
                #expect(moves.withLock { $0.begun.count } == 1)
            case .somebodyWaits:
                let (untilMoved, end) = AsyncStream<Void>.makeStream()
                let holding = Task { await DataAreaSwitchCoordinator.shared.runSerializedOperation { for await _ in untilMoved {} } }
                try await ConvTest.waitUntil { DataAreaSwitchCoordinator.shared.isTransitioning }
                let waiting = Task { await DataAreaSwitchCoordinator.shared.runSerializedOperation {} }
                defer { end.finish() }
                try await ConvTest.waitUntil(timeout: .seconds(20)) { moves.withLock { $0.begun.count } == 2 }
                end.finish()
                await holding.value
                await waiting.value
            }
            #expect(start.duration(to: .now) < .seconds(3))
            await device.settle()
            if let area = FDConvDataArea.activeArea { device.sandbox.track(area) }
        }
    }
}
