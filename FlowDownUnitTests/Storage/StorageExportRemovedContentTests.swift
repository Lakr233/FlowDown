import CloudKit
@testable import FlowDown
import Foundation
@testable import Storage
import class Storage.Attachment
import Testing

@Suite(.serialized)
struct StorageExportRemovedContentTests {
    @Test
    func exportDatabase_copiesRowsInUseWholeAndEmptiesRemovedMessagesAndAttachments() throws {
        try withExport { fixture, source, live, exported in
            for (sql, count) in [
                ("SELECT * FROM Conversation WHERE removed = 0 ORDER BY objectId", 1),
                ("SELECT * FROM Message WHERE removed = 0 ORDER BY objectId", 2),
                ("SELECT * FROM Attachment WHERE removed = 0 ORDER BY objectId", 2),
                ("SELECT * FROM Conversation WHERE removed = 1 ORDER BY objectId", 2),
            ] {
                #expect(try SQLiteProbe.dataRows(sql, in: exported).count == count && SQLiteProbe.differences(sql, between: exported, and: live) == [])
            }
            try fixture.expectRemovedIdentityPreserved(between: exported, and: live)
            let blobs = "length(data) + length(previewImageData) + length(imageRepresentation)"
            let t = SQLiteProbe.text
            #expect(try SQLiteProbe.dataRows("SELECT \(blobs) FROM Attachment WHERE removed = 1", in: live) == [[t(RemovedContentFixture.blobSize * 3)], [t(RemovedContentFixture.blobSize * 3)]])
            #expect(try SQLiteProbe.dataRows("SELECT \(blobs) + length(representedDocument) FROM Attachment WHERE removed = 1", in: exported) == [[t(0)], [t(0)]])
            #expect(try SQLiteProbe.dataRows("SELECT length(document), length(reasoningContent), metadata IS NULL FROM Message WHERE removed = 1", in: exported) == [[t(0), t(0), t(1)], [t(0), t(0), t(1)]])
            #expect(try SQLiteProbe.int("SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()", in: exported, readOnly: false) < RemovedContentFixture.blobSize * 10)

            let exportedStorage = try Storage.makeForTesting(name: "Exported", databaseDir: exported)
            fixture.expectContentInUse(in: exportedStorage)
            try exportedStorage.reinitializeUploadQueue()
            for id in [fixture.removed.message, fixture.cascaded.message] {
                let msg = try #require(source.messages[id])
                #expect(msg.removed && !msg.document.isEmpty && !msg.reasoningContent.isEmpty && !msg.documentNodes.isEmpty && msg.webSearchStatus.queries == ["query"] && msg.toolStatus.message == "tool result" && msg.metadata == Data("metadata".utf8))
            }
            try fixture.expectEmptiedRemovedRows(in: exportedStorage)
        }
    }

    @Test
    func exportDatabase_keepsContentOfRowsInUseUnderARemovedConversation() throws {
        try withExport { fixture, _, live, exported in
            let orphan = try #require(fixture.orphan)
            #expect(try SQLiteProbe.dataRows("SELECT removed FROM Conversation WHERE objectId = '\(orphan.conversation)'", in: exported) == [[SQLiteProbe.text(1)]])
            for (table, id) in [("Message", orphan.pair.message), ("Attachment", orphan.pair.attachment)] {
                let row = "SELECT * FROM \(table) WHERE objectId = '\(id)'"
                #expect(try SQLiteProbe.dataRows(row, in: exported).count == 1 && SQLiteProbe.differences(row, between: exported, and: live) == [])
                #expect(try SQLiteProbe.dataRows("SELECT removed FROM \(table) WHERE objectId = '\(id)'", in: exported) == [[SQLiteProbe.text(0)]])
            }
            #expect(try SQLiteProbe.dataRows("SELECT data, previewImageData, imageRepresentation FROM Attachment WHERE objectId = '\(orphan.pair.attachment)'", in: exported) == [orphan.pair.blobs])
        }
    }

    @Test
    @MainActor
    func importDatabase_ofAnExport_keepsRowsInUseAndQueuesRemovedRowsAsDeletions() async throws {
        try await withImportedExport { fixture, storage in
            let orphan = try #require(fixture.orphan)
            fixture.expectContentInUse(in: storage)
            #expect(storage.conversationWith(identifier: fixture.removedConversation) == nil && storage.listMessages(within: fixture.removedConversation).isEmpty)
            #expect(storage.attachment(for: fixture.removed.message).isEmpty && storage.attachment(for: fixture.cascaded.message).isEmpty)
            #expect(storage.conversationWith(identifier: orphan.conversation) == nil && storage.listMessages(within: orphan.conversation).map(\.document) == ["Orphan document"])
            let orphanAtts = storage.attachment(for: orphan.pair.message)
            #expect(orphanAtts.map(\.id) == [orphan.pair.attachment] && orphanAtts.map { [$0.data, $0.previewImageData, $0.imageRepresentation] } == [orphan.pair.blobs])
            let queue = storage.pendingUploadList(tables: StorageUnitTestSupport.coreTables)
            #expect(Dictionary(uniqueKeysWithValues: queue.map { ($0.objectId, $0.changes) }) == fixture.expectedChanges)
        }
    }

    @Test
    @MainActor
    func importedExport_sendsRemovedRowsAsDeletionsAndRowsInUseWithTheirContent() async throws {
        try await withImportedExport { fixture, storage in
            let env = try SyncTestEnv(storage: storage)
            let queue = storage.pendingUploadList(tables: StorageUnitTestSupport.coreTables)
            #expect(queue.count == fixture.expectedChanges.count)
            let saved = Set(fixture.expectedChanges.filter { $0.value == .insert }.keys)
            let deleted = Set(fixture.expectedChanges.filter { $0.value == .delete }.keys)
            for deletionsAsSaves in [false, true] {
                let batch = try #require(await env.nextBatchForQueue(queue, deletionsAsSaves: deletionsAsSaves, freshMock: true))
                #expect(Set(batch.recordsToSave.compactMap { SyncTestEnv.objectId(of: $0.recordID) }) == saved && batch.recordsToSave.count == saved.count)
                #expect(Set(batch.recordIDsToDelete.compactMap(SyncTestEnv.objectId)) == deleted && batch.recordIDsToDelete.count == deleted.count)
                try fixture.expectSavedPayloads(in: batch)
            }
        }
    }

    @Test
    @MainActor
    func importedExport_fetchedRecordOfARemovedRow_neverSavesTheEmptyRow() async throws {
        try await withImportedExport { fixture, storage in
            let env = try SyncTestEnv(storage: storage)
            let local = try #require(try StoredObjects.load(from: storage).attachments[fixture.removed.attachment])
            #expect(local.removed && local.imageRepresentation.isEmpty)
            let recordName = SyncTestEnv.recordName(objectId: fixture.removed.attachment, tableName: Attachment.tableName)
            func upsert(deltaMs: Int64) throws {
                try storage.handleRemoteUpsert(modifications: [SyncTestEnv.serverRecord(recordName: recordName, payload: fixture.removedAttachmentPayload, modifiedMilliseconds: local.modified.millisecondsSince1970 + deltaMs)])
            }
            func nextBatch() async throws -> CKSyncEngine.RecordZoneChangeBatch {
                try #require(await env.nextBatchForQueue(storage.pendingUploadList(queueIds: Array(0 ... 1000)), deletionsAsSaves: true, freshMock: true))
            }

            try upsert(deltaMs: -1000)
            #expect(storage.attachment(for: fixture.removed.message).isEmpty && storage.pendingUploadList(tables: [Attachment.tableName]).filter { $0.objectId == fixture.removed.attachment }.map(\.changes) == [.delete])
            var batch = try await nextBatch()
            #expect(!batch.recordsToSave.compactMap { SyncTestEnv.objectId(of: $0.recordID) }.contains(fixture.removed.attachment) && batch.recordIDsToDelete.compactMap(SyncTestEnv.objectId).contains(fixture.removed.attachment))

            try upsert(deltaMs: 1000)
            let restored = storage.attachment(for: fixture.removed.message)
            #expect(restored.map(\.id) == [fixture.removed.attachment] && restored.map { [$0.data, $0.previewImageData, $0.imageRepresentation] } == [fixture.removed.blobs])
            batch = try await nextBatch()
            #expect(!batch.recordsToSave.compactMap { SyncTestEnv.objectId(of: $0.recordID) }.contains(fixture.removed.attachment))
        }
    }

    private func withExport(_ body: (RemovedContentFixture, _ source: StoredObjects, _ live: URL, _ exported: URL) throws -> Void) throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageExportRemovedContentTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (fixture, source, exported): (RemovedContentFixture, StoredObjects, URL) = try {
            let storage = try Storage.makeForTesting(databaseDir: dir)
            let fixture = try RemovedContentFixture(in: storage, includeOrphan: true)
            let source = try StoredObjects.load(from: storage)
            let exported = try storage.exportDatabase().get()
            #expect(try StoredObjects.load(from: storage).contents == source.contents)
            return (fixture, source, exported)
        }()
        defer { try? FileManager.default.removeItem(at: exported) }
        try SQLiteProbe.withCopy(of: dir) { try body(fixture, source, $0, exported) }
    }

    @MainActor
    private func withImportedExport(_ body: (RemovedContentFixture, Storage) async throws -> Void) async throws {
        let (sourceDir, targetDir) = try (StorageUnitTestSupport.makeTempDir("ExportSrc"), StorageUnitTestSupport.makeTempDir("ExportDst"))
        let source = try Storage.makeForTesting(databaseDir: sourceDir)
        let fixture = try RemovedContentFixture(in: source, includeOrphan: true)
        let archive = try source.exportZipFile().get()
        defer { for dir in [sourceDir, targetDir, archive.deletingLastPathComponent()] { try? FileManager.default.removeItem(at: dir) } }
        let target = try Storage.makeForTesting(name: "Target", databaseDir: targetDir)
        _ = target.conversationMake { $0.update(\.title, to: "Replaced") }
        try await StorageUnitTestSupport.importDatabase(from: archive, into: target)
        try await body(fixture, Storage.makeForTesting(name: "Imported", databaseDir: targetDir))
    }
}
