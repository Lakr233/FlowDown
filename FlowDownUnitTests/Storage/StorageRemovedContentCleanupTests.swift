import CloudKit
import Foundation
import os
@testable import Storage
import class Storage.Attachment
import Testing

@Suite(.serialized)
struct StorageRemovedContentCleanupTests {
    @Test
    func cleanup_emptiesRemovedMessagesAndAttachmentsAndKeepsWhatIdentifiesAndDatesThem() async throws {
        try await withCleanup { fixture, before, after, storage in
            try fixture.expectRemovedIdentityPreserved(between: after, and: before)
            let t = SQLiteProbe.text
            let blobSQL = "SELECT length(data) + length(previewImageData) + length(imageRepresentation) + length(representedDocument) FROM Attachment WHERE removed = 1"
            #expect(try SQLiteProbe.dataRows(blobSQL, in: before).allSatisfy { $0 != [t(0)] } && SQLiteProbe.dataRows(blobSQL, in: after) == [[t(0)], [t(0)]])
            let msgSQL = "SELECT length(document), length(reasoningContent), metadata IS NULL, documentNodes FROM Message WHERE removed = 1"
            let empty = [t(0), t(0), t(1), Data("[]".utf8)]
            #expect(try SQLiteProbe.dataRows(msgSQL, in: before).allSatisfy { $0 != empty } && SQLiteProbe.dataRows(msgSQL, in: after) == [empty, empty])
            try fixture.expectEmptiedRemovedRows(in: storage)
        }
    }

    @Test
    func cleanup_leavesRowsInUseConversationsAndTheUploadQueueAsTheyWere() async throws {
        try await withCleanup { fixture, before, after, storage in
            for (sql, count) in [
                ("SELECT * FROM Message WHERE removed = 0 ORDER BY objectId", 1),
                ("SELECT * FROM Attachment WHERE removed = 0 ORDER BY objectId", 1),
                ("SELECT * FROM Conversation ORDER BY objectId", 2),
                ("SELECT * FROM UploadQueue ORDER BY id", 13),
            ] {
                let rowsAfter = try SQLiteProbe.dataRows(sql, in: after)
                #expect(try rowsAfter.count == count && rowsAfter == SQLiteProbe.dataRows(sql, in: before))
            }
            fixture.expectContentInUse(in: storage)
        }
    }

    @Test
    func clearRemovedContent_writesNoRowASecondTime() throws {
        try StorageUnitTestSupport.withStorage { storage in
            _ = try RemovedContentFixture(in: storage)
            func clear() throws -> (Int, Int) {
                let counts = OSAllocatedUnfairLock(initialState: (0, 0))
                try storage.runTransaction { handle in
                    let c = try storage.clearRemovedContent(modifiedAfter: Date.now.addingTimeInterval(-60 * 60 * 24 * 30), handle: handle)
                    counts.withLock { $0 = c }
                }
                return counts.withLock { $0 }
            }
            #expect(try clear() == (2, 2) && clear() == (0, 0))
        }
    }

    @Test
    @MainActor
    func emptiedRemovedRows_goOutAsDeletionsAndNeverAsSaves() async throws {
        try await SyncTestEnv.with { env in
            let fixture = try RemovedContentFixture(in: env.storage)
            await env.storage.clearDeletedRecords().value
            #expect(try StoredObjects.load(from: env.storage).attachments[fixture.removed.attachment]?.data.isEmpty == true)
            let queue = env.storage.pendingUploadList(tables: StorageUnitTestSupport.coreTables)
            #expect(queue.count == 8)
            let batch = try #require(await env.nextBatchForQueue(queue, deletionsAsSaves: true))
            let saved = batch.recordsToSave.compactMap { SyncTestEnv.objectId(of: $0.recordID) }
            let deleted = batch.recordIDsToDelete.compactMap(SyncTestEnv.objectId)
            #expect(Set(saved) == [fixture.conversation, fixture.inUse.message, fixture.inUse.attachment] && saved.count == 3)
            #expect(Set(deleted) == [fixture.removed.message, fixture.removed.attachment, fixture.removedConversation, fixture.cascaded.message, fixture.cascaded.attachment] && deleted.count == 5)
            try fixture.expectSavedPayloads(in: batch)
        }
    }

    @Test
    func shrink_makesTheFileSmallerAndKeepsTheContentInUse() async throws {
        try await withShrinkFixture { fixture, storage, defaults in
            var policy = Storage.ShrinkPolicy()
            policy.minimumReclaimableBytes = 256 * 1024
            let before = try storage.databaseUsage()
            #expect(before.reclaimableBytes >= Int64(RemovedContentFixture.blobSize * 6))
            let result = storage.shrinkIfWorthwhile(policy: policy, defaults: defaults)
            let after = try storage.databaseUsage()
            #expect(result == .shrunk(bytesBefore: before.totalBytes, bytesAfter: after.totalBytes) && after.totalBytes <= before.totalBytes - Int64(RemovedContentFixture.blobSize * 6) && after.freePageCount == 0)
            fixture.expectContentInUse(in: storage)
            #expect(try StoredObjects.load(from: storage).messages[fixture.removed.message]?.removed == true)
            let written = storage.makeMessage(with: fixture.conversation) { $0.update(\.document, to: "After the shrink") }
            #expect(storage.listMessages(within: fixture.conversation).map(\.id) == [fixture.inUse.message, written.id] && storage.shrinkIfWorthwhile(policy: policy, defaults: defaults) == .skipped(.tooSoon))
        }
    }

    @Test
    func shrink_isSkippedBelowTheThreshold() async throws {
        try await withShrinkFixture { fixture, storage, defaults in
            let before = try storage.databaseUsage()
            #expect(before.reclaimableBytes > 0 && before.reclaimableBytes < Storage.ShrinkPolicy().minimumReclaimableBytes)
            #expect(try storage.shrinkIfWorthwhile(defaults: defaults) == .skipped(.notEnoughReclaimable) && storage.databaseUsage() == before && defaults.object(forKey: Storage.nextShrinkDateKey) == nil)
            fixture.expectContentInUse(in: storage)
        }
    }

    @Test
    func reopen_withALeftoverPartialVacuumCopy_readsAndWritesTheDatabase() async throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageRemovedContentCleanupTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture: RemovedContentFixture
        do {
            let storage = try Storage.makeForTesting(databaseDir: dir)
            defer { _ = storage }
            fixture = try RemovedContentFixture(in: storage)
            await storage.clearDeletedRecords().value
        }
        let database = try Data(contentsOf: dir.appendingPathComponent("database.db"))
        try StorageUnitTestSupport.writeFiles(["database.db.factory/vacuum/temp/database.db": Data(database.prefix(database.count / 2))], in: dir)
        let storage = try Storage.makeForTesting(name: "Reopened", databaseDir: dir)
        fixture.expectContentInUse(in: storage)
        let written = storage.makeMessage(with: fixture.conversation) { $0.update(\.document, to: "After the reopen") }
        #expect(storage.listMessages(within: fixture.conversation).map(\.id) == [fixture.inUse.message, written.id])
    }

    private func withCleanup(_ body: (RemovedContentFixture, _ before: URL, _ after: URL, Storage) throws -> Void) async throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageRemovedContentCleanupTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = try { try RemovedContentFixture(in: Storage.makeForTesting(databaseDir: dir)) }()
        let before = try SQLiteProbe.copyDatabase(of: dir)
        defer { try? FileManager.default.removeItem(at: before) }
        do {
            let storage = try Storage.makeForTesting(databaseDir: dir)
            defer { _ = storage }
            await storage.clearDeletedRecords().value
        }
        try SQLiteProbe.withCopy(of: dir) { try body(fixture, before, $0, Storage.makeForTesting(databaseDir: dir)) }
    }

    private func withShrinkFixture(_ body: (RemovedContentFixture, Storage, UserDefaults) throws -> Void) async throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageRemovedContentCleanupTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("StorageRemovedContentCleanupTests")
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = try Storage.makeForTesting(databaseDir: dir)
        let fixture = try RemovedContentFixture(in: storage)
        await storage.clearDeletedRecords().value
        try body(fixture, storage, defaults)
    }
}
