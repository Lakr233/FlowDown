@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// Conversations that were moved to 6.0 first, and that the old iCloud history, read afterwards, says were deleted on a
/// device that still runs 5.x: one that went on in 6.0 meanwhile stays, one nobody touched goes.
@Suite(.serialized, .globalAppState)
struct DeletedOnOldDeviceTests {
    typealias F = DataAreaFixtures

    private static let baseDate = Date(timeIntervalSince1970: 1_766_000_000)
    private static let continuedId = "c0c0c0c0-0000-4000-8000-0000000000c1"
    private static let untouchedId = "d0d0d0d0-0000-4000-8000-0000000000d1"
    private static let continuedTitle = "Went on in 6.0", untouchedTitle = "Not touched since"
    private static let sentText = "sent in 6.0"

    /// Offline at first, then with both conversations deleted on another device.
    private final class DeletedElsewhere: LegacyCloudKitPulling, @unchecked Sendable {
        private let isOnline = OSAllocatedUnfairLock(initialState: false)

        func goOnline() { isOnline.withLock { $0 = true } }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            isOnline.withLock { $0 } ? .completed(DeletedOnOldDeviceTests.deletions) : .deferred("offline")
        }
    }

    private static var deletions: LegacyPullDelta {
        var delta = LegacyPullDelta()
        delta.deletedRecordKeys = [continuedId, untouchedId].map {
            LegacyDeletedRecordKey(tableName: Conversation.tableName, objectId: $0)
        }
        delta.nextChangeToken = Data("deleted-elsewhere".utf8)
        return delta
    }

    /// As 5.x leaves a conversation nobody edited: the last message is as new as anything in it.
    private static func seed(_ seeder: SQLiteTestSeeder) throws {
        for (offset, id, title) in [(100.0, continuedId, continuedTitle), (200.0, untouchedId, untouchedTitle)] {
            let begun = baseDate.addingTimeInterval(offset)
            try seeder.conversationMake {
                $0.update(\.objectId, to: id)
                $0.update(\.title, to: title)
                $0.update(\.creation, to: begun)
                $0.update(\.shouldAutoRename, to: false)
                $0.markModified(begun)
            }
            let said = begun.addingTimeInterval(5)
            try seeder.makeMessage(with: id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Asked in 5.x")
                $0.update(\.creation, to: said)
                $0.markModified(said)
            }
        }
    }

    private static func sendMore(in id: String, root: URL) throws {
        let store = try FDConvStore.open(conversationId: id, creation: baseDate.addingTimeInterval(100), root: root, createIfMissing: false)
        defer { store.close() }
        let ms = ConversationTimestamp.milliseconds(of: Date())
        try store.append(FDConvStore.Record(
            parentId: store.tree.activeLeafId,
            body: .message(.user(PIUserMessage(content: .text(sentText), timestamp: ms))),
        ))
    }

    private static func isMarkedDeleted(_ id: String, in area: any DataArea) -> Bool {
        F.exists(ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id))
    }

    private static func text(of id: String, in area: any DataArea) throws -> String {
        let package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
        return try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: package)), as: UTF8.self)
    }

    @Test @MainActor
    func `one that went on in 6.0 stays in the list, one nobody touched goes`() async throws {
        let puller = DeletedElsewhere()
        try await SyncedDevice.with("deleted-elsewhere", puller: puller, oldDatabase: Self.seed) { device in
            let area = try await device.launch()
            try #require(device.titlesInApp == [Self.untouchedTitle, Self.continuedTitle].sorted())
            try #require(device.conversationIds(in: area) == [Self.continuedId, Self.untouchedId])
            try Self.sendMore(in: Self.continuedId, root: area.conversationsURL)

            puller.goOnline()
            try await device.launch()
            #expect(device.titlesInApp == [Self.continuedTitle])
            #expect(ConversationManager.shared.conversation(identifier: Self.continuedId) != nil)
            #expect(device.conversationIds(in: area) == [Self.continuedId])
            #expect(!Self.isMarkedDeleted(Self.continuedId, in: area))
            #expect(Self.isMarkedDeleted(Self.untouchedId, in: area))
            #expect(try Self.text(of: Self.continuedId, in: area).contains(Self.sentText))

            // Nothing of this is decided anew at the next launch.
            try await device.launch()
            #expect(device.titlesInApp == [Self.continuedTitle])
            #expect(device.conversationIds(in: area) == [Self.continuedId])
        }
    }

    /// The same when the conversation is moved by itself, for someone who opens it.
    @Test
    func `opening one that went on in 6.0 does not report it deleted`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-deleted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let seeder = try SQLiteTestSeeder(databaseDir: folder)
        try Self.seed(seeder)
        try seeder.checkpointAndClose()
        let reader = LegacySQLiteReader(databaseDir: folder)
        defer { reader.close() }

        let sandbox = try DataAreaSandbox("deleted-single")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let reported = OSAllocatedUnfairLock(initialState: [String]())
        let orchestrator = DataAreaMigrationOrchestrator(
            legacyReader: reader,
            area: area,
            migrationStateURL: MigrationStateStore.fileURL(for: area),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
            cloudPuller: DeletedElsewhere(),
            onConversationMigrated: { id, package in
                if package == nil { reported.withLock { $0.append(id) } }
            },
        )
        for id in [Self.continuedId, Self.untouchedId] {
            _ = try await orchestrator.migrateSingleConversation(id: id)
        }
        let package = try #require(FDConvStore.existingPackage(conversationId: Self.continuedId, root: area.conversationsURL))
        try Self.sendMore(in: Self.continuedId, root: area.conversationsURL)

        let continued = try await orchestrator.migrateSingleConversation(id: Self.continuedId, delta: Self.deletions)
        guard case let .migrated(kept) = continued else {
            Issue.record("the conversation that went on: \(continued)")
            return
        }
        #expect(kept.standardizedFileURL == package.standardizedFileURL)
        let untouched = try await orchestrator.migrateSingleConversation(id: Self.untouchedId, delta: Self.deletions)
        #expect(untouched == .deleted)
        #expect(reported.withLock { $0 } == [Self.untouchedId])
        #expect(FDConvStore.existingPackage(conversationId: Self.untouchedId, root: area.conversationsURL) == nil)
    }
}
