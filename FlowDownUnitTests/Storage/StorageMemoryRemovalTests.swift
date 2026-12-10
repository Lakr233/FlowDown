import CloudKit
import Foundation
@testable import Storage
import Testing
import zlib

@Suite(.serialized)
struct StorageMemoryRemovalTests {
    @Test
    func upgradeFromVersion7_dropsTheMemoriesAndTheirSyncState() throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageMemoryRemovalTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = try LegacyFixture(in: dir)

        let upgraded = try Storage.makeForTesting(databaseDir: dir)
        #expect(try SQLiteProbe.int("PRAGMA user_version", in: dir) == 8)
        try expectNoMemoryLeft(in: dir, storage: upgraded, fixture: fixture)
        #expect(upgraded.conversationWith(identifier: fixture.conversation.id)?.title == "Kept conversation" && upgraded.template(with: fixture.template.id)?.name == "Kept template")
        #expect(try upgraded.pendingUploadList(tables: [ChatTemplateRecord.tableName]).map(\.objectId) == [fixture.template.objectId] && SyncTestEnv.findMetadata(recordName: fixture.conversationRecordName, in: upgraded) != nil)

        let reopened = try Storage.makeForTesting(databaseDir: dir)
        #expect(try SQLiteProbe.int("PRAGMA user_version", in: dir) == 8 && reopened.conversationWith(identifier: fixture.conversation.id) != nil)
        try expectNoMemoryLeft(in: dir, storage: reopened, fixture: fixture)
    }

    @Test
    func freshDatabase_hasNoMemoryTable() throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageMemoryRemovalTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try Storage.makeForTesting(databaseDir: dir)
        #expect(try SQLiteProbe.int("PRAGMA user_version", in: dir) == 8 && SQLiteProbe.count("sqlite_master", where: "tbl_name = 'Memory'", in: dir) == 0 && !SyncEngine.syncedTables.contains(Memory.tableName))
    }

    @Test
    @MainActor
    func importingABackupFromVersion7_skipsTheMemories() async throws {
        let (source, target, archiveDir) = try (StorageUnitTestSupport.makeTempDir("MemSrc"), StorageUnitTestSupport.makeTempDir("MemDst"), StorageUnitTestSupport.makeTempDir("MemZip"))
        defer { for dir in [source, target, archiveDir] { try? FileManager.default.removeItem(at: dir) } }
        let fixture = try LegacyFixture(in: source)

        let backup = archiveDir.appendingPathComponent("database.db")
        try SQLiteProbe.execute(["VACUUM INTO '\(backup.path)'"], in: source)
        try SQLiteProbe.setUserVersion(7, in: archiveDir)
        #expect(try SQLiteProbe.int("PRAGMA user_version", in: archiveDir) == 7 && SQLiteProbe.count("Memory", in: archiveDir) == fixture.memoryRecordNames.count)
        let archive = archiveDir.appendingPathComponent("Exported Database.zip")
        try writeStoredZip(fileName: "database.db", data: Data(contentsOf: backup), to: archive)

        let current = try Storage.makeForTesting(name: "Target", databaseDir: target)
        _ = current.conversationMake { $0.update(\.title, to: "Replaced") }
        try await StorageUnitTestSupport.importDatabase(from: archive, into: current)

        let imported = try Storage.makeForTesting(name: "Imported", databaseDir: target)
        #expect(try SQLiteProbe.int("PRAGMA user_version", in: target) == 8)
        try expectNoMemoryLeft(in: target, storage: imported, fixture: fixture)
        #expect(imported.conversationList().map(\.id) == [fixture.conversation.id] && imported.template(with: fixture.template.id)?.name == "Kept template")
        #expect(imported.pendingUploadList(tables: [Conversation.tableName]).map(\.objectId) == [fixture.conversation.objectId] && imported.pendingUploadList(tables: [ChatTemplateRecord.tableName]).map(\.objectId) == [fixture.template.objectId])
    }

    @Test
    func fetchedMemoryRecord_isSkippedWithoutMetadataAndTheRestOfTheBatchApplies() async throws {
        try await SyncTestEnv.with { env in
            let memory = Memory(deviceId: "older-device", content: "Prefers green tea")
            memory.objectId = "memory-of-an-older-device"
            let memoryRecord = try SyncTestEnv.serverRecord(for: memory, tableName: Memory.tableName)
            let template = ChatTemplateRecord(deviceId: "older-device", name: "Synced template")
            let templateRecord = try SyncTestEnv.serverRecord(for: template, tableName: ChatTemplateRecord.tableName)
            let queuedBefore = try SQLiteProbe.count("UploadQueue", in: env.directory)
            try env.storage.handleRemoteUpsert(modifications: [memoryRecord])
            await env.fetch(modifications: [memoryRecord, templateRecord])
            #expect(try SyncTestEnv.findMetadata(recordName: memoryRecord.recordID.recordName, in: env.storage) == nil && SQLiteProbe.count("sqlite_master", where: "tbl_name = 'Memory'", in: env.directory) == 0 && SQLiteProbe.count("UploadQueue", in: env.directory) == queuedBefore)
            #expect(try await env.nextBatch() == nil && env.storage.template(with: template.id)?.name == "Synced template" && SyncTestEnv.findMetadata(recordName: templateRecord.recordID.recordName, in: env.storage) != nil)
        }
    }

    @Test
    func fetchedMemoryDeletion_changesNothing() async throws {
        try await SyncTestEnv.with { env in
            let conv = env.storage.conversationMake { $0.update(\.title, to: "Kept conversation") }
            let queuedBefore = try SQLiteProbe.count("UploadQueue", in: env.directory)
            await env.fetch(deletions: [SyncTestEnv.recordID(objectId: "memory-of-an-older-device", tableName: Memory.tableName)])
            #expect(try env.storage.conversationWith(identifier: conv.id) != nil && SQLiteProbe.count("UploadQueue", in: env.directory) == queuedBefore && SQLiteProbe.count("sqlite_master", where: "tbl_name = 'Memory'", in: env.directory) == 0 && env.storage.syncDeferredDeletionList(tables: [Memory.tableName]).isEmpty)
        }
    }

    @Test
    func pendingMemoryDeletionFromBeforeTheUpgrade_isDroppedAndNeverSent() async throws {
        try await SyncTestEnv.with { env in
            let conv = env.storage.conversationMake { _ in }
            env.storage.conversationRemove(conversationWith: conv.id)
            let convID = SyncTestEnv.recordID(objectId: conv.objectId, tableName: Conversation.tableName)
            let memID = SyncTestEnv.recordID(objectId: "memory-deleted-before-the-upgrade", tableName: Memory.tableName)
            env.mock.state.add(pendingRecordZoneChanges: [.deleteRecord(memID), .deleteRecord(convID)])
            let batch = try #require(await env.nextBatch())
            #expect(batch.recordIDsToDelete.map(\.recordName) == [convID.recordName] && batch.recordsToSave.isEmpty && !env.mock.state.pendingRecordZoneChanges.contains(.deleteRecord(memID)))
        }
    }

    @Test
    func pendingMemorySaveFromBeforeTheUpgrade_isDroppedAndNeverSent() async throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageMemoryRemovalTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = try LegacyFixture(in: dir)
        let env = try SyncTestEnv(directory: dir)
        let saves: [CKSyncEngine.PendingRecordZoneChange] = fixture.memoryQueueIds.map { .saveRecord(SyncTestEnv.sentSaveRecordID(queueId: $0, objectId: fixture.memory.objectId)) }
        env.mock.state.add(pendingRecordZoneChanges: saves)
        #expect(await env.nextBatch() == nil && saves.allSatisfy { !env.mock.state.pendingRecordZoneChanges.contains($0) })
    }

    private struct LegacyFixture {
        let conversation: Conversation
        let template: ChatTemplateRecord
        let memory: Memory
        let memoryRecordNames: [String]
        let memoryQueueIds: [UploadQueue.ID]
        let conversationRecordName: String

        init(in directory: URL) throws {
            let seed = try StorageUnitTestSupport.makeTempDir("Seed")
            defer { try? FileManager.default.removeItem(at: seed) }
            let storage = try Storage.makeForTesting(name: "Seed", databaseDir: seed)
            conversation = storage.conversationMake { $0.update(\.title, to: "Kept conversation") }
            conversationRecordName = try SyncTestEnv.markUploaded(conversation, in: storage)
            template = ChatTemplateRecord(deviceId: Storage.deviceId, name: "Kept template")
            storage.templateSave(record: template)
            memory = Memory(deviceId: Storage.deviceId, content: "Prefers green tea", conversationId: conversation.id)
            let removed = Memory(deviceId: Storage.deviceId, content: "Lived in Kyoto")
            try storage.pendingUploadEnqueue(sources: [(memory, .insert), (removed, .insert)])
            removed.removed = true
            removed.markModified()
            try storage.pendingUploadEnqueue(sources: [(removed, .delete)])
            memoryQueueIds = storage.pendingUploadList(tables: [Memory.tableName]).map(\.id)
            #expect(memoryQueueIds.count == 2)
            memoryRecordNames = [memory, removed].map { SyncTestEnv.recordName(objectId: $0.objectId, tableName: Memory.tableName) }
            try storage.syncMetadataUpdate(memoryRecordNames.map(SyncTestEnv.metadata))
            try storage.syncDeferredDeletionSave([SyncDeferredDeletion(tableName: Memory.tableName, recordName: SyncTestEnv.recordName(objectId: "deferred-memory", tableName: Memory.tableName))])
            try SQLiteProbe.copyDatabaseFiles(from: seed, to: directory)

            let inserts = [memory, removed].map {
                "INSERT INTO Memory(objectId, deviceId, content, creation, conversationId, removed, modified) VALUES('\($0.objectId)', '\($0.deviceId)', '\($0.content)', \($0.creation.timeIntervalSince1970), \($0.conversationId.map { "'\($0)'" } ?? "NULL"), \($0.removed ? 1 : 0), \($0.modified.timeIntervalSince1970))"
            }
            try SQLiteProbe.execute([
                "CREATE TABLE Memory(objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, content TEXT NOT NULL DEFAULT '', creation REAL NOT NULL, conversationId TEXT DEFAULT NULL, removed INTEGER DEFAULT 0, modified REAL NOT NULL)",
                "CREATE INDEX Memory_creationIndex ON Memory(creation)",
                "CREATE INDEX Memory_modifiedIndex ON Memory(modified)",
                "CREATE INDEX Memory_conversationIdIndex ON Memory(conversationId)",
            ] + inserts + ["PRAGMA user_version = 7"], in: directory)
            #expect(try SQLiteProbe.count("Memory", in: directory) == 2 && SQLiteProbe.count("UploadQueue", where: "tableName = 'Memory'", in: directory) == 3 && SQLiteProbe.int("PRAGMA user_version", in: directory) == 7)
        }
    }

    private func expectNoMemoryLeft(in dir: URL, storage: Storage, fixture: LegacyFixture) throws {
        #expect(try SQLiteProbe.count("sqlite_master", where: "tbl_name = 'Memory'", in: dir) == 0 && SQLiteProbe.count("UploadQueue", where: "tableName = 'Memory'", in: dir) == 0 && SQLiteProbe.count("SyncDeferredDeletion", where: "tableName = 'Memory'", in: dir) == 0 && storage.pendingUploadList(tables: [Memory.tableName]).isEmpty)
        for name in fixture.memoryRecordNames { #expect(try SyncTestEnv.findMetadata(recordName: name, in: storage) == nil) }
    }

    private func writeStoredZip(fileName: String, data: Data, to url: URL) throws {
        func put(_ dst: inout Data, _ values: (any FixedWidthInteger)...) {
            func one<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { dst.append(contentsOf: $0) } }
            for value in values { one(value) }
        }
        let name = Data(fileName.utf8)
        let crc = data.withUnsafeBytes { UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
        let (size, len) = (UInt32(data.count), UInt16(name.count))
        var archive = Data()
        put(&archive, UInt32(0x0403_4B50), UInt16(20), UInt16(0), UInt16(0), UInt16(0), UInt16(0x21), crc, size, size, len, UInt16(0))
        archive.append(name + data)
        let centralOffset = UInt32(archive.count)
        var central = Data()
        put(&central, UInt32(0x0201_4B50), UInt16(0x031E), UInt16(20), UInt16(0), UInt16(0), UInt16(0), UInt16(0x21), crc, size, size, len, UInt16(0), UInt16(0), UInt16(0), UInt16(0), UInt32(0o100644) << 16, UInt32(0))
        central.append(name)
        archive.append(central)
        put(&archive, UInt32(0x0605_4B50), UInt16(0), UInt16(0), UInt16(1), UInt16(1), UInt32(central.count), centralOffset, UInt16(0))
        try archive.write(to: url)
    }
}
