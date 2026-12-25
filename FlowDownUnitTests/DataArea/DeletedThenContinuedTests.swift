import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// A conversation deleted in 6.0 on one device, while the person went on with it in 5.x on another: it comes back when that one is
/// updated. One nobody went on with stays deleted, and so does one deleted on the updated device itself.
@Suite(.serialized, .globalAppState)
struct DeletedThenContinuedTests {
    typealias F = DataAreaFixtures

    private static let begun = Date(timeIntervalSince1970: 1_766_000_000)
    private static let deletedAt = begun.addingTimeInterval(1000)
    private static let laterAt = begun.addingTimeInterval(2000)
    private static let deletedAgainAt = begun.addingTimeInterval(3000)
    private static let chat = "c1c1c1c1-0000-4000-8000-0000000000c1", other = "d1d1d1d1-0000-4000-8000-0000000000d1"
    private static let title = "Deleted on the other device", otherTitle = "Never deleted"
    private static let firstText = "said before the delete", laterText = "said after the delete"

    // MARK: Old Data

    private static func ms(_ date: Date) -> Int64 { ConversationTimestamp.milliseconds(of: date) }

    private static func addMessage(_ text: String, in chat: String, at date: Date, modified: Date? = nil, removed: Bool = false, to seeder: SQLiteTestSeeder) throws {
        _ = try seeder.makeMessage(with: chat) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: text)
            $0.update(\.creation, to: date)
            if removed { $0.update(\.removed, to: true) }
            $0.markModified(modified ?? date)
        }
    }

    /// Both conversations with one message from before the delete.
    private static func seedBegun(_ seeder: SQLiteTestSeeder, removed: Bool = false, firstModified: Date? = nil) throws {
        for (id, title) in [(chat, title), (other, otherTitle)] {
            _ = try seeder.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: title)
                $0.update(\.shouldAutoRename, to: false)
                $0.update(\.creation, to: begun)
                if id == chat, removed { $0.update(\.removed, to: true) }
                $0.markModified(id == chat ? firstModified ?? begun : begun)
            }
            try addMessage(firstText, in: id, at: begun.addingTimeInterval(1), modified: id == chat ? firstModified : nil, to: seeder)
        }
    }

    private static func seedContinued(_ seeder: SQLiteTestSeeder) throws {
        try seedBegun(seeder)
        try addMessage(laterText, in: chat, at: laterAt, to: seeder)
    }

    /// The person went on with it, and then deleted it in 5.x, too: that marks the messages as well.
    private static func seedDeletedAgain(_ seeder: SQLiteTestSeeder, at date: Date = deletedAgainAt) throws {
        try seedContinued(seeder)
        for (table, id) in [("Conversation", "objectId"), ("Message", "conversationId")] {
            try seeder.exec("UPDATE \(table) SET removed = 1, modified = \(date.timeIntervalSince1970) WHERE \(id) = '\(chat)'")
        }
    }

    // MARK: Device

    private struct NothingInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .completed(LegacyPullDelta()) }
    }

    /// The old iCloud history has the conversation as another device with 5.x went on with it.
    private struct WentOnInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            var delta = LegacyPullDelta()
            delta.conversations = [LegacyConversationRow(objectId: chat, title: title, creation: begun, shouldAutoRename: false, modified: begun)]
            delta.messages = [(1.0, firstText), (2000.0, laterText)].map { offset, text in
                let date = begun.addingTimeInterval(offset)
                return LegacyPulledMessage(conversationId: chat, row: LegacyMessageRow(
                    objectId: "e1e1e1e1-0000-4000-8000-\(String(format: "%012d", Int(offset)))", creation: date, modified: date,
                    role: Message.Role.user.rawValue, document: text,
                ))
            }
            return .completed(delta)
        }
    }

    /// The old iCloud history only says that the conversation was deleted.
    private struct DeletedInOldCloud: LegacyCloudKitPulling {
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            .completed(LegacyPullDelta(deletedRecordKeys: [LegacyDeletedRecordKey(tableName: Conversation.tableName, objectId: chat)]))
        }
    }

    private static func markerURL(in area: any DataArea) -> URL { ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: chat) }

    private static func writeMarker(_ deletedAt: Int64 = ms(deletedAt), in area: any DataArea) throws {
        try ConversationDeletion.writeMarker(at: markerURL(in: area), deletedAt: deletedAt)
    }

    /// The iCloud data has the marker of the other device before this one is updated.
    @MainActor
    private static func withDevice(
        _ label: String, deletedAt marker: Int64 = ms(deletedAt), puller: any LegacyCloudKitPulling = NothingInOldCloud(),
        oldDatabase: @escaping (SQLiteTestSeeder) throws -> Void = Self.seedContinued, _ body: (SyncedDevice, any DataArea) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with(label, puller: puller, oldDatabase: oldDatabase) { device in
            try await writeMarker(marker, in: device.open())
            let area = try await device.launch()
            try await body(device, area)
        }
    }

    private static func markedMs(in area: any DataArea) -> Int64? {
        guard case let .deletedAt(ms)? = ConversationDeletion.marker(at: markerURL(in: area)) else { return nil }
        return ms
    }

    /// As 6.0.1 left a device: the conversation counts as moved, nothing of it is there, and nobody compared it.
    @MainActor
    private static func withDeviceOf601(
        _ label: String, deletedAt marker: Int64 = ms(deletedAt), oldDatabase: @escaping (SQLiteTestSeeder) throws -> Void = Self.seedContinued,
        _ body: (SyncedDevice, any DataArea) async throws -> Void,
    ) async throws {
        try await withDevice(label, deletedAt: .max, oldDatabase: oldDatabase) { device, area in
            try #require(device.titlesInApp == [otherTitle])
            try forgetCompared(in: area)
            // A marker is only ever replaced by a later one.
            try FileManager.default.removeItem(at: markerURL(in: area))
            try writeMarker(marker, in: area)
            try await body(device, area)
        }
    }

    private static func forgetCompared(in area: any DataArea) throws {
        try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { $0.deletionsToCompare = nil }
        try #require(state(in: area).completedConversations[chat] != nil && state(in: area).conversationsCompleted)
    }

    private static func state(in area: any DataArea) -> MigrationState { MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)) }

    private static func texts(in area: any DataArea) throws -> [String] {
        guard let package = FDConvStore.existingPackage(conversationId: chat, root: area.conversationsURL) else { return [] }
        let text = try String(contentsOf: ConversationPackage.jsonlURL(package: package), encoding: .utf8)
        return [firstText, laterText].filter(text.contains)
    }

    @MainActor
    private static func expectBack(_ device: SyncedDevice, _ area: any DataArea, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(device.titlesInApp == [title, otherTitle].sorted(), sourceLocation: sourceLocation)
        #expect(try texts(in: area) == [firstText, laterText], sourceLocation: sourceLocation)
        #expect(!F.exists(markerURL(in: area)), "the marker goes, so that it is back everywhere", sourceLocation: sourceLocation)
    }

    @MainActor
    private static func expectDeleted(_ device: SyncedDevice, _ area: any DataArea, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(device.titlesInApp == [otherTitle], sourceLocation: sourceLocation)
        #expect(try texts(in: area).isEmpty, sourceLocation: sourceLocation)
        #expect(F.exists(markerURL(in: area)), sourceLocation: sourceLocation)
    }

    // MARK: Comes Back

    @Test @MainActor
    func `one that went on in 5 x after its delete is moved whole and stays`() async throws {
        try await Self.withDevice("continued") { device, area in
            try Self.expectBack(device, area)
            let shown = DataAreaMigrationCoordinator.shared.uiSnapshot.value
            #expect(shown.deviceConversationCount == 2)
            #expect(shown.deletedConversationCount == 0)

            await device.startAgain()
            try Self.expectBack(device, area)
            #expect(device.oldDatabaseOpenCount == 0)
        }
    }

    @Test @MainActor
    func `it is back on the device where it was deleted, too`() async throws {
        var moved: Data?
        try await Self.withDevice("continued-b") { _, area in
            let package = try #require(FDConvStore.existingPackage(conversationId: Self.chat, root: area.conversationsURL))
            moved = try Data(contentsOf: ConversationPackage.jsonlURL(package: package))
        }
        let data = try #require(moved)
        try await Self.withDevice("continued-a", oldDatabase: { try Self.seedBegun($0) }) { device, area in
            try #require(device.titlesInApp == [Self.otherTitle])
            await device.startAgain {
                let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: Self.chat, creationMilliseconds: Self.ms(Self.begun))
                try? ConversationPackage.write(jsonl: data, attachments: [:], to: package)
            }
            // The list is shown from the index first.
            _ = await FlowDownTestContext.waitUntil(timeout: .seconds(20)) { device.titlesInApp.count == 2 }
            try Self.expectBack(device, area)
        }
    }

    @Test @MainActor
    func `one that went on in the old iCloud history only is moved, too`() async throws {
        try await Self.withDevice("continued-history", puller: WentOnInOldCloud(), oldDatabase: { try Self.seedBegun($0) }) { device, area in
            try Self.expectBack(device, area)
        }
    }

    @Test @MainActor
    func `opened before its turn, it is moved then`() async throws {
        try await SyncedDevice.with("continued-open", oldDatabase: Self.seedContinued) { device in
            let area = try await device.open()
            try Self.writeMarker(in: area)
            let outcome = try DataAreaMigrationOrchestrator.migrateSingleConversationOnQueue(
                id: Self.chat, area: area, legacyReader: AppEnvironment.current.legacyDatabase,
                migrationStateURL: MigrationStateStore.fileURL(for: area), localModels: [:],
            )
            guard case .migrated = outcome else {
                Issue.record("\(outcome)")
                return
            }
            #expect(try Self.texts(in: area) == [Self.firstText, Self.laterText])
        }
    }

    // MARK: Updated to 6.0.1 Before

    @Test @MainActor
    func `after 6 0 1 left it out it comes back once, and later launches do not look again`() async throws {
        try await Self.withDeviceOf601("was-601") { device, area in
            await device.startAgain()
            try Self.expectBack(device, area)
            #expect(Self.state(in: area).hasDeletionsToCompare(inArea: area.identity) == false)
            #expect(DataAreaMigrationCoordinator.shared.uiSnapshot.value.deletedConversationCount == 0)

            await device.startAgain()
            try Self.expectBack(device, area)
            #expect(device.oldDatabaseOpenCount == 0)
        }
    }

    @Test @MainActor
    func `after 6 0 1 one nobody went on with stays deleted, and is looked at once`() async throws {
        try await Self.withDeviceOf601("was-601-untouched", oldDatabase: { try Self.seedBegun($0) }) { device, area in
            await device.startAgain()
            try Self.expectDeleted(device, area)
            await device.startAgain()
            try Self.expectDeleted(device, area)
            #expect(device.oldDatabaseOpenCount == 0)
        }
    }

    @Test @MainActor
    func `after 6 0 1 a marker that is not downloaded is waited for`() async throws {
        try await Self.withDeviceOf601("was-601-marker") { device, area in
            let marker = Self.markerURL(in: area)
            await device.startAgain {
                try? FileManager.default.removeItem(at: marker)
                _ = try? F.placeholder(for: marker)
            }
            #expect(try Self.texts(in: area).isEmpty)
            #expect(Self.state(in: area).hasDeletionsToCompare(inArea: area.identity))

            await device.startAgain {
                try? FileManager.default.removeItem(at: marker.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: Self.chat)))
                try? Self.writeMarker(in: area)
            }
            try Self.expectBack(device, area)
        }
    }

    enum NotReadNow: CaseIterable, Sendable { case marker, markers, oldDatabase }

    @Test(arguments: NotReadNow.allCases) @MainActor
    func `after 6 0 1 what cannot be read now is looked at the next time`(what: NotReadNow) async throws {
        try await Self.withDeviceOf601("was-601-not-now-\(what)") { device, area in
            let marker = Self.markerURL(in: area)
            let file = switch what {
            case .marker: marker
            case .markers: marker.deletingLastPathComponent()
            case .oldDatabase: AppEnvironment.current.legacyDatabase.databaseLocation
            }
            let readable = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
            func setReadable(_ isReadable: Bool) {
                try? FileManager.default.setAttributes([.posixPermissions: isReadable ? readable : 0], ofItemAtPath: file.path)
            }
            defer { setReadable(true) }
            await device.startAgain { setReadable(false) }
            #expect(try Self.texts(in: area).isEmpty)
            #expect(Self.state(in: area).hasDeletionsToCompare(inArea: area.identity))
            // A marker alone does not open the old database at every start.
            if what != .oldDatabase { #expect(device.oldDatabaseOpenCount == 0) }
            if what == .marker {
                // Nor does "Migrate Data" count it as compared.
                _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
                await device.settle()
                #expect(try Self.texts(in: area).isEmpty)
                #expect(Self.state(in: area).hasDeletionsToCompare(inArea: area.identity))
            }

            await device.startAgain { setReadable(true) }
            try Self.expectBack(device, area)
            #expect(!Self.state(in: area).hasDeletionsToCompare(inArea: area.identity))
        }
    }

    @Test @MainActor
    func `a marker that cannot be read when the device is updated is looked at the next time`() async throws {
        try await SyncedDevice.with("continued-not-now", puller: NothingInOldCloud(), oldDatabase: Self.seedContinued) { device in
            let marker = try await Self.markerURL(in: device.open())
            try ConversationDeletion.writeMarker(at: marker, deletedAt: Self.ms(Self.deletedAt))
            func setPermissions(_ permissions: Int) {
                try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: marker.path)
            }
            defer { setPermissions(0o644) }
            setPermissions(0)
            let area = try await device.launch()
            #expect(device.titlesInApp == [Self.otherTitle])
            #expect(Self.state(in: area).hasDeletionsToCompare(inArea: area.identity))

            await device.startAgain { setPermissions(0o644) }
            try Self.expectBack(device, area)
            #expect(!Self.state(in: area).hasDeletionsToCompare(inArea: area.identity))
        }
    }

    @Test @MainActor
    func `after 6 0 1 a database that is damaged for good is not opened at every start`() async throws {
        try await Self.withDeviceOf601("was-601-damaged") { device, area in
            let database = AppEnvironment.current.legacyDatabase.databaseLocation
            await device.startAgain { try? Data(repeating: 0x5A, count: 8192).write(to: database) }
            #expect(!Self.state(in: area).hasDeletionsToCompare(inArea: area.identity))
            await device.startAgain()
            #expect(device.oldDatabaseOpenCount == 0)
            let texts = try Self.texts(in: area)
            #expect(texts.isEmpty)
        }
    }

    @Test @MainActor
    func `after 6 0 1 Delete Old Data counts it and moves it first`() async throws {
        try await Self.withDeviceOf601("was-601-delete") { device, area in
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 1)
            try await Self.deleteOldData(on: device)
            await device.settle()
            try Self.expectBack(device, area)
        }
    }

    @Test @MainActor
    func `after 6 0 1 a deleted conversation that cannot be read does not hide how many others are missing`() async throws {
        try await Self.withDeviceOf601("was-601-unreadable", oldDatabase: { seeder in
            try Self.seedContinued(seeder)
            try seeder.exec("UPDATE Message SET creation = 'no date' WHERE conversationId = '\(Self.chat)'")
        }) { _, area in
            let package = try #require(FDConvStore.existingPackage(conversationId: Self.other, root: area.conversationsURL))
            try FileManager.default.removeItem(at: package)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 1)
        }
    }

    @Test
    func `the dates alone are those of the whole conversation`() throws {
        try DataAreaSandbox.with("continued-dates") { sandbox in
            let seeder = try SQLiteTestSeeder(databaseDir: sandbox.folder.appendingPathComponent("Objects.db", isDirectory: true))
            try Self.seedContinued(seeder)
            try Self.addMessage("removed", in: Self.chat, at: Self.laterAt, removed: true, to: seeder)
            try seeder.checkpointAndClose()
            let reader = LegacySQLiteReader(databaseDir: seeder.databaseDir)
            defer { reader.close() }
            for id in [Self.chat, Self.chat.uppercased()] {
                let whole = try #require(try reader.legacyConversationSnapshot(identifier: id))
                let dates = try #require(try reader.legacyConversationDates(identifier: id))
                func rows(_ snapshot: LegacyConversationSnapshot) -> Set<[String]> {
                    Set(snapshot.messages.map { [$0.objectId, "\($0.creation)", "\($0.modified)", "\($0.removed)"] })
                }
                #expect(dates.conversation == whole.conversation && rows(dates) == rows(whole) && rows(dates).count == 3)
                #expect(dates.messages.allSatisfy { $0.document.isEmpty })
            }
            #expect(try reader.legacyConversationDates(identifier: "nobody") == nil)
        }
    }

    // MARK: Stays Deleted

    /// Deleted in 5.x: a device without the conversation learns it from the old iCloud history, and writes the marker without knowing when.
    @Test @MainActor
    func `the marker of a device that never had the conversation brings nothing back on one that has it`() async throws {
        var written: Int64?
        try await SyncedDevice.with("marker-without-rows", puller: DeletedInOldCloud(), oldDatabase: { seeder in
            try Self.seedBegun(seeder)
            try seeder.exec("DELETE FROM Conversation WHERE objectId = '\(Self.chat)'")
            try seeder.exec("DELETE FROM Message WHERE conversationId = '\(Self.chat)'")
        }) { device in
            let area = try await device.launch()
            try Self.expectDeleted(device, area)
            if case let .deletedAt(ms)? = ConversationDeletion.marker(at: Self.markerURL(in: area)) { written = ms }
        }
        let marker = try #require(written)
        #expect(marker == NotContinued.atUnknownTime.marker)

        try await Self.withDevice("marker-with-rows", deletedAt: marker) { device, area in
            try Self.expectDeleted(device, area)
            await device.startAgain()
            try Self.expectDeleted(device, area)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
        }
        try await Self.withDeviceOf601("marker-with-rows-601", deletedAt: marker) { device, area in
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
            await device.startAgain()
            try Self.expectDeleted(device, area)
        }
    }

    // MARK: Deleted Again in 5.x

    enum DeletedAgain: CaseIterable, Sendable { case firstRun, opened, after601 }

    /// This device deleted it last, but only its own old database knows. The other one finds in the old iCloud history what was
    /// written between the two deletes.
    @Test(arguments: DeletedAgain.allCases) @MainActor
    func `one deleted in 6 0, continued and then deleted in 5 x stays deleted on the other device`(how: DeletedAgain) async throws {
        var marker: Int64?
        switch how {
        case .firstRun:
            try await Self.withDevice("again-first", oldDatabase: { try Self.seedDeletedAgain($0) }) { device, area in
                marker = Self.markedMs(in: area)
                // It is not written at every start.
                let url = Self.markerURL(in: area), date = Date(timeIntervalSince1970: 1_770_000_000)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
                await device.startAgain()
                _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
                await device.settle()
                #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == date)
                try Self.expectDeleted(device, area)
            }
        case .opened:
            try await SyncedDevice.with("again-opened", oldDatabase: { try Self.seedDeletedAgain($0) }) { device in
                let area = try await device.open()
                try Self.writeMarker(in: area)
                let outcome = try DataAreaMigrationOrchestrator.migrateSingleConversationOnQueue(
                    id: Self.chat, area: area, legacyReader: AppEnvironment.current.legacyDatabase, migrationStateURL: MigrationStateStore.fileURL(for: area),
                )
                #expect(outcome == .deleted)
                marker = Self.markedMs(in: area)
            }
        case .after601:
            try await Self.withDeviceOf601("again-601", oldDatabase: { try Self.seedDeletedAgain($0) }) { device, area in
                await device.startAgain()
                marker = Self.markedMs(in: area)
                await device.startAgain()
                #expect(device.oldDatabaseOpenCount == 0)
            }
        }
        #expect(marker == Self.ms(Self.deletedAgainAt))

        let last = try #require(marker)
        try await Self.withDevice("again-other", deletedAt: last, puller: WentOnInOldCloud(), oldDatabase: { try Self.seedBegun($0) }) { device, area in
            try Self.expectDeleted(device, area)
            _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
            await device.settle()
            try Self.expectDeleted(device, area)
        }
    }

    enum MarkerThatStays: CaseIterable, Sendable { case later, atNoTime, unreadable, notDownloaded, deletedInTheFuture, deletedWithoutDate }

    @Test(arguments: MarkerThatStays.allCases) @MainActor
    func `a delete in 5 x leaves the marker when it was earlier, or one of them cannot be read`(why: MarkerThatStays) async throws {
        try await SyncedDevice.with("again-stays-\(why)", puller: NothingInOldCloud(), oldDatabase: { seeder in
            try Self.seedDeletedAgain(seeder, at: why == .deletedInTheFuture ? Date().addingTimeInterval(86400) : Self.deletedAgainAt)
            if why == .deletedWithoutDate { try seeder.exec("UPDATE Conversation SET modified = 'no date' WHERE objectId = '\(Self.chat)'") }
        }) { device in
            let area = try await device.open()
            let url = Self.markerURL(in: area), manager = FileManager.default
            let placeholder = url.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: Self.chat))
            let marked: Int64 = switch why {
            case .later: Self.ms(Self.deletedAgainAt) + 1
            case .atNoTime: .max
            default: Self.ms(Self.deletedAt)
            }
            try Self.writeMarker(marked, in: area)
            if why == .unreadable { try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path) }
            if why == .notDownloaded {
                try manager.removeItem(at: url)
                _ = try F.placeholder(for: url)
            }
            _ = try await device.launch()
            #expect(device.titlesInApp == [Self.otherTitle])
            if why == .notDownloaded {
                #expect(!manager.fileExists(atPath: url.path) && manager.fileExists(atPath: placeholder.path))
                return
            }
            if why == .unreadable { try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
            #expect(Self.markedMs(in: area) == marked)
        }
    }

    enum NotContinued: String, CaseIterable, Sendable {
        case notTouched, atNoTime, atUnknownTime, removedIn5x, onlyEdited, laterMessageRemoved, datedInTheFuture

        var marker: Int64 {
            switch self {
            case .atNoTime: .max
            // As the old iCloud history has a device without the conversation write it.
            case .atUnknownTime: 2
            default: ms(DeletedThenContinuedTests.deletedAt)
            }
        }

        func seed(_ seeder: SQLiteTestSeeder) throws {
            switch self {
            case .notTouched: try seedBegun(seeder)
            case .atNoTime, .atUnknownTime: try seedContinued(seeder)
            case .removedIn5x:
                try seedBegun(seeder, removed: true)
                try addMessage(laterText, in: chat, at: laterAt, to: seeder)
            case .onlyEdited: try seedBegun(seeder, firstModified: laterAt)
            case .laterMessageRemoved:
                try seedBegun(seeder)
                try addMessage(laterText, in: chat, at: laterAt, removed: true, to: seeder)
            case .datedInTheFuture:
                try seedBegun(seeder)
                try addMessage(laterText, in: chat, at: Date().addingTimeInterval(86400), to: seeder)
            }
        }
    }

    @Test(arguments: NotContinued.allCases) @MainActor
    func `one nobody went on with stays deleted`(how: NotContinued) async throws {
        try await Self.withDevice("stays-\(how)", deletedAt: how.marker, oldDatabase: { try how.seed($0) }) { device, area in
            #expect(device.titlesInApp == [Self.otherTitle])
            await device.startAgain()
            #expect(device.titlesInApp == [Self.otherTitle])
            #expect(try Self.texts(in: area).isEmpty)
            _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
            await device.settle()
            #expect(device.titlesInApp == [Self.otherTitle])
            #expect(try Self.texts(in: area).isEmpty)
            #expect(await LegacyDataCleanup.conversationsNotInThisVersion() == 0)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `one that came back and is deleted here never returns from the old data`(isInHistory: Bool) async throws {
        let puller: any LegacyCloudKitPulling = isInHistory ? WentOnInOldCloud() : NothingInOldCloud()
        try await Self.withDevice("deleted-here", puller: puller) { device, area in
            try Self.expectBack(device, area)
            ConversationManager.shared.deleteConversation(identifier: Self.chat)
            await device.settle()
            try Self.expectDeleted(device, area)

            try Self.forgetCompared(in: area)
            await device.startAgain()
            try Self.expectDeleted(device, area)
            _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
            await device.settle()
            try Self.expectDeleted(device, area)
            _ = try await DataAreaMigrationCoordinator.shared.retryFailedItems()
            await device.settle()
            try Self.expectDeleted(device, area)
            try await Self.deleteOldData(on: device)
            await device.settle()
            try Self.expectDeleted(device, area)
        }
    }

    // MARK: Delete Old Data

    /// Settings > "Delete Old Data", confirmed.
    @MainActor
    private static func deleteOldData(on device: SyncedDevice) async throws {
        let database = AppEnvironment.current.legacyDatabase.databaseLocation, folder = device.sandbox.folder
        let (made, suite) = try StorageUnitTestSupport.makeDefaults("ContinuedLegacyData")
        nonisolated(unsafe) let defaults = made
        defer { defaults.removePersistentDomain(forName: suite) }
        let page = SettingController.SettingContent.MaintenanceController()
        page.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
            documentsDirectory: { folder },
            fileManager: .default,
            closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
            deleteCloudZone: {},
            defaults: defaults,
        )
        page.loadViewIfNeeded()
        try await page.performLegacyDataDeletion()
        #expect(!F.exists(database))
    }
}
