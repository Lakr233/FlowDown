//
//  StorageMemoryRemovalTests.swift
//  FlowDownUnitTests
//

import CloudKit
import Foundation
import SQLite3
@testable import Storage
import Testing

/// Database version 8 removed the Memory table. Covers what the upgrade, an old backup and iCloud
/// Sync do with the memories that earlier versions left behind.
///
/// Records are named `objectId:tableName` in the FlowDownSync zone. Devices still on an earlier
/// version keep saving `…:Memory` records there, and this version must leave them alone.
@Suite(.serialized)
struct StorageMemoryRemovalTests {
    private static let zoneID = CKRecordZone.ID(zoneName: "FlowDownSync", ownerName: CKCurrentUserDefaultName)
    private static let recordType: CKRecord.RecordType = "SyncObject"

    // MARK: - Upgrade

    @Test
    func upgradeFromVersion7_dropsTheMemoriesAndTheirSyncState() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try LegacyFixture(in: directory)

        let upgraded = try Storage.makeForTesting(databaseDir: directory)

        #expect(try Self.count("PRAGMA user_version", in: directory) == 8)
        try expectNoMemoryLeft(in: directory, storage: upgraded, fixture: fixture)

        // Everything else stays, including what iCloud knows about it.
        #expect(upgraded.conversationWith(identifier: fixture.conversation.id)?.title == "Kept conversation")
        #expect(upgraded.template(with: fixture.template.id)?.name == "Kept template")
        #expect(upgraded.pendingUploadList(tables: [ChatTemplateRecord.tableName]).map(\.objectId) == [fixture.template.objectId])
        #expect(try Self.findMetadata(recordName: fixture.conversationRecordName, in: upgraded) != nil)

        // A second launch finds version 8 and changes nothing.
        let reopened = try Storage.makeForTesting(databaseDir: directory)
        #expect(try Self.count("PRAGMA user_version", in: directory) == 8)
        #expect(reopened.conversationWith(identifier: fixture.conversation.id) != nil)
        try expectNoMemoryLeft(in: directory, storage: reopened, fixture: fixture)
    }

    @Test
    func freshDatabase_hasNoMemoryTable() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        _ = try Storage.makeForTesting(databaseDir: directory)

        #expect(try Self.count("PRAGMA user_version", in: directory) == 8)
        #expect(try Self.count("SELECT COUNT(*) FROM sqlite_master WHERE tbl_name = 'Memory'", in: directory) == 0)
        #expect(!SyncEngine.syncedTables.contains(Memory.tableName))
    }

    // MARK: - Import

    /// A backup made by an earlier version holds the Memory table with its rows. Importing it
    /// succeeds, leaves the memories out, and queues the rest for upload as usual.
    @Test
    @MainActor
    func importingABackupFromVersion7_skipsTheMemories() async throws {
        let source = try makeDirectory()
        let target = try makeDirectory()
        let archiveDirectory = try makeDirectory()
        defer {
            for directory in [source, target, archiveDirectory] {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let fixture = try LegacyFixture(in: source)

        // The backup holds one self-contained database file, as an export does.
        let backup = archiveDirectory.appendingPathComponent("database.db")
        try Self.execute(["VACUUM INTO '\(backup.path)'"], in: source)
        try Self.execute(["PRAGMA user_version = 7"], in: archiveDirectory)
        #expect(try Self.count("PRAGMA user_version", in: archiveDirectory) == 7)
        #expect(try Self.count("SELECT COUNT(*) FROM Memory", in: archiveDirectory) == fixture.memoryRecordNames.count)
        let archive = archiveDirectory.appendingPathComponent("Exported Database.zip")
        try StoredZipArchive.write(entries: [(name: "database.db", data: Data(contentsOf: backup))], to: archive)

        let current = try Storage.makeForTesting(name: "Target", databaseDir: target)
        _ = current.conversationMake { $0.update(\.title, to: "Replaced") }
        let result = await withCheckedContinuation { continuation in
            current.importDatabase(from: archive) { continuation.resume(returning: $0) }
        }
        try result.get()

        let imported = try Storage.makeForTesting(name: "Imported", databaseDir: target)
        #expect(try Self.count("PRAGMA user_version", in: target) == 8)
        try expectNoMemoryLeft(in: target, storage: imported, fixture: fixture)
        #expect(imported.conversationList().map(\.id) == [fixture.conversation.id])
        #expect(imported.template(with: fixture.template.id)?.name == "Kept template")
        #expect(imported.pendingUploadList(tables: [Conversation.tableName]).map(\.objectId) == [fixture.conversation.objectId])
        #expect(imported.pendingUploadList(tables: [ChatTemplateRecord.tableName]).map(\.objectId) == [fixture.template.objectId])
    }

    // MARK: - iCloud Sync

    @Test
    func fetchedMemoryRecord_isSkippedWithoutMetadataAndTheRestOfTheBatchApplies() async throws {
        let environment = try SyncEnvironment()
        defer { environment.tearDown() }

        let memoryRecord = try Self.memoryRecord(objectId: "memory-of-an-older-device")
        let template = ChatTemplateRecord(deviceId: "older-device", name: "Synced template")
        let templateRecord = CKRecord(
            recordType: Self.recordType,
            recordID: Self.recordID(objectId: template.objectId, tableName: ChatTemplateRecord.tableName),
        )
        templateRecord.encryptedValues["payload"] = try template.encodePayload()
        templateRecord.lastModifiedMilliseconds = template.modified.millisecondsSince1970
        let queuedBefore = try Self.count("SELECT COUNT(*) FROM UploadQueue", in: environment.directory)

        // Applied directly first, so an error would fail the test instead of being logged.
        try environment.storage.handleRemoteUpsert(modifications: [memoryRecord])
        await environment.engine.handleEvent(
            .fetchedRecordZoneChanges(modifications: [memoryRecord, templateRecord], deletions: []),
            syncEngine: environment.mock,
        )

        #expect(try Self.findMetadata(recordName: memoryRecord.recordID.recordName, in: environment.storage) == nil)
        #expect(try Self.count("SELECT COUNT(*) FROM sqlite_master WHERE tbl_name = 'Memory'", in: environment.directory) == 0)
        #expect(try Self.count("SELECT COUNT(*) FROM UploadQueue", in: environment.directory) == queuedBefore)
        #expect(environment.storage.template(with: template.id)?.name == "Synced template")
        #expect(try Self.findMetadata(recordName: templateRecord.recordID.recordName, in: environment.storage) != nil)

        // Nothing is sent back for the memory record.
        let batch = await environment.engine.nextRecordZoneChangeBatch(
            reason: .manual,
            options: CKSyncEngine.SendChangesOptions(),
            syncEngine: environment.mock,
        )
        #expect(batch == nil)
    }

    @Test
    func fetchedMemoryDeletion_changesNothing() async throws {
        let environment = try SyncEnvironment()
        defer { environment.tearDown() }
        let conversation = environment.storage.conversationMake { $0.update(\.title, to: "Kept conversation") }
        let queuedBefore = try Self.count("SELECT COUNT(*) FROM UploadQueue", in: environment.directory)

        let recordID = Self.recordID(objectId: "memory-of-an-older-device", tableName: Memory.tableName)
        await environment.engine.handleEvent(
            .fetchedRecordZoneChanges(modifications: [], deletions: [(recordID: recordID, recordType: Self.recordType)]),
            syncEngine: environment.mock,
        )

        #expect(environment.storage.conversationWith(identifier: conversation.id) != nil)
        #expect(try Self.count("SELECT COUNT(*) FROM UploadQueue", in: environment.directory) == queuedBefore)
        #expect(try Self.count("SELECT COUNT(*) FROM sqlite_master WHERE tbl_name = 'Memory'", in: environment.directory) == 0)
        #expect(try environment.storage.syncDeferredDeletionList(tables: [Memory.tableName]).isEmpty)
    }

    /// CKSyncEngine keeps its pending changes across launches, so a memory deletion queued by the
    /// earlier version can still be waiting. Sending it would delete the record for the devices that
    /// still use it.
    @Test
    func pendingMemoryDeletionFromBeforeTheUpgrade_isDroppedAndNeverSent() async throws {
        let environment = try SyncEnvironment()
        defer { environment.tearDown() }
        let conversation = environment.storage.conversationMake { _ in }
        environment.storage.conversationRemove(conversationWith: conversation.id)
        let conversationRecordID = Self.recordID(objectId: conversation.objectId, tableName: Conversation.tableName)
        let memoryRecordID = Self.recordID(objectId: "memory-deleted-before-the-upgrade", tableName: Memory.tableName)
        environment.mock.state.add(pendingRecordZoneChanges: [
            .deleteRecord(memoryRecordID),
            .deleteRecord(conversationRecordID),
        ])

        let batch = try #require(await environment.engine.nextRecordZoneChangeBatch(
            reason: .manual,
            options: CKSyncEngine.SendChangesOptions(),
            syncEngine: environment.mock,
        ))

        #expect(batch.recordIDsToDelete.map(\.recordName) == [conversationRecordID.recordName])
        #expect(batch.recordsToSave.isEmpty)
        #expect(!environment.mock.state.pendingRecordZoneChanges.contains(.deleteRecord(memoryRecordID)))
    }

    /// A memory save queued by the earlier version points at an upload queue entry the upgrade
    /// removed, so it is dropped instead of saving an empty record over the one in iCloud.
    @Test
    func pendingMemorySaveFromBeforeTheUpgrade_isDroppedAndNeverSent() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try LegacyFixture(in: directory)
        let environment = try SyncEnvironment(directory: directory)
        defer { environment.tearDown() }

        let separator = SyncEngine.CKRecordSentQueueIdSeparator
        let saves: [CKSyncEngine.PendingRecordZoneChange] = fixture.memoryQueueIds.map { queueId in
            .saveRecord(CKRecord.ID(
                recordName: "\(queueId)\(separator)\(fixture.memory.objectId)\(separator)\(Storage.deviceId)",
                zoneID: Self.zoneID,
            ))
        }
        environment.mock.state.add(pendingRecordZoneChanges: saves)

        let batch = await environment.engine.nextRecordZoneChangeBatch(
            reason: .manual,
            options: CKSyncEngine.SendChangesOptions(),
            syncEngine: environment.mock,
        )

        #expect(batch == nil)
        #expect(saves.allSatisfy { !environment.mock.state.pendingRecordZoneChanges.contains($0) })
    }
}

// MARK: - Support

private extension StorageMemoryRemovalTests {
    struct QueryError: Error {
        let message: String
    }

    /// A database as version 7 left it: memories in their table, queued for upload, known to
    /// iCloud and with a deletion kept from Sync Scope, next to a conversation and a template.
    ///
    /// The current version has no Memory table, so the database is made in `seed`, copied, and the
    /// copy given the table with the system SQLite and marked version 7. Storage has no handle on
    /// the copy until a test opens it.
    struct LegacyFixture {
        let conversation: Conversation
        let template: ChatTemplateRecord
        let memory: Memory
        let memoryRecordNames: [String]
        let memoryQueueIds: [UploadQueue.ID]
        let conversationRecordName: String

        init(in directory: URL) throws {
            let seed = directory.appendingPathComponent("seed", isDirectory: true)
            try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
            let storage = try Storage.makeForTesting(name: "Seed", databaseDir: seed)

            conversation = storage.conversationMake { $0.update(\.title, to: "Kept conversation") }
            try storage.pendingUploadDequeueDeleted(by: [(objectId: conversation.objectId, tableName: Conversation.tableName)])
            conversationRecordName = StorageMemoryRemovalTests.recordName(objectId: conversation.objectId, tableName: Conversation.tableName)
            template = ChatTemplateRecord(deviceId: Storage.deviceId, name: "Kept template")
            storage.templateSave(record: template)

            // The upload queue and the sync tables only hold the names of the memories.
            memory = Memory(deviceId: Storage.deviceId, content: "Prefers green tea", conversationId: conversation.id)
            let removed = Memory(deviceId: Storage.deviceId, content: "Lived in Kyoto")
            try storage.pendingUploadEnqueue(sources: [(memory, .insert), (removed, .insert)])
            removed.removed = true
            removed.markModified()
            try storage.pendingUploadEnqueue(sources: [(removed, .delete)])
            memoryQueueIds = storage.pendingUploadList(tables: [Memory.tableName]).map(\.id)
            #expect(memoryQueueIds.count == 2)

            memoryRecordNames = [memory, removed].map {
                StorageMemoryRemovalTests.recordName(objectId: $0.objectId, tableName: Memory.tableName)
            }
            try storage.syncMetadataUpdate(([conversationRecordName] + memoryRecordNames).map {
                StorageMemoryRemovalTests.metadata(recordName: $0)
            })
            let deferredRecordName = StorageMemoryRemovalTests.recordName(objectId: "deferred-memory", tableName: Memory.tableName)
            try storage.syncDeferredDeletionSave([
                SyncDeferredDeletion(tableName: Memory.tableName, recordName: deferredRecordName),
            ])

            // The write-ahead log goes first: it holds the newest pages whatever was moved to the
            // database since. SQLite rebuilds the shared memory file from it.
            for name in ["database.db-wal", "database.db"] {
                let file = seed.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                try FileManager.default.copyItem(at: file, to: directory.appendingPathComponent(name))
            }

            // The table as versions 2 to 7 created it.
            let rows = [memory, removed].map { item in
                let conversationId = item.conversationId.map { "'\($0)'" } ?? "NULL"
                return """
                INSERT INTO Memory(objectId, deviceId, content, creation, conversationId, removed, modified) \
                VALUES('\(item.objectId)', '\(item.deviceId)', '\(item.content)', \
                \(item.creation.timeIntervalSince1970), \(conversationId), \(item.removed ? 1 : 0), \
                \(item.modified.timeIntervalSince1970))
                """
            }
            try StorageMemoryRemovalTests.execute([
                """
                CREATE TABLE Memory(objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, \
                content TEXT NOT NULL DEFAULT '', creation REAL NOT NULL, conversationId TEXT DEFAULT NULL, \
                removed INTEGER DEFAULT 0, modified REAL NOT NULL)
                """,
                "CREATE INDEX Memory_creationIndex ON Memory(creation)",
                "CREATE INDEX Memory_modifiedIndex ON Memory(modified)",
                "CREATE INDEX Memory_conversationIdIndex ON Memory(conversationId)",
            ] + rows + [
                "PRAGMA user_version = 7",
            ], in: directory)

            #expect(try StorageMemoryRemovalTests.count("SELECT COUNT(*) FROM Memory", in: directory) == 2)
            #expect(try StorageMemoryRemovalTests.count("SELECT COUNT(*) FROM UploadQueue WHERE tableName = 'Memory'", in: directory) == 3)
            #expect(try StorageMemoryRemovalTests.count("PRAGMA user_version", in: directory) == 7)
        }
    }

    final class SyncEnvironment {
        let directory: URL
        let storage: Storage
        let engine: SyncEngine
        let mock: MockSyncEngine
        private let ownsDirectory: Bool

        init(directory existing: URL? = nil) throws {
            if let existing {
                directory = existing
                ownsDirectory = false
            } else {
                directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("StorageMemoryRemovalTests", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                ownsDirectory = true
            }

            storage = try Storage.makeForTesting(databaseDir: directory)

            let containerIdentifier = "iCloud.wiki.qaq.flowdown.tests.\(UUID().uuidString)"
            engine = SyncEngine(
                storage: storage,
                containerIdentifier: containerIdentifier,
                mode: .mock,
                automaticallySync: false,
            )
            let container = MockCloudContainer.createContainer(identifier: containerIdentifier)
            mock = MockSyncEngine(
                database: container.privateCloudDatabase,
                parentSyncEngine: engine,
                state: MockSyncEngineState(),
                delegate: engine,
            )
        }

        func tearDown() {
            guard ownsDirectory else { return }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func expectNoMemoryLeft(in directory: URL, storage: Storage, fixture: LegacyFixture) throws {
        #expect(try Self.count("SELECT COUNT(*) FROM sqlite_master WHERE tbl_name = 'Memory'", in: directory) == 0)
        #expect(try Self.count("SELECT COUNT(*) FROM UploadQueue WHERE tableName = 'Memory'", in: directory) == 0)
        #expect(try Self.count("SELECT COUNT(*) FROM SyncDeferredDeletion WHERE tableName = 'Memory'", in: directory) == 0)
        for recordName in fixture.memoryRecordNames {
            #expect(try Self.findMetadata(recordName: recordName, in: storage) == nil)
        }
        #expect(storage.pendingUploadList(tables: [Memory.tableName]).isEmpty)
    }

    func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StorageMemoryRemovalTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func recordName(objectId: String, tableName: String) -> String {
        "\(objectId)\(UploadQueue.CKRecordIDSeparator)\(tableName)"
    }

    static func recordID(objectId: String, tableName: String) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName(objectId: objectId, tableName: tableName), zoneID: zoneID)
    }

    static func metadata(recordName: String) -> SyncMetadata {
        SyncMetadata(record: CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: recordName, zoneID: zoneID)))
    }

    static func findMetadata(recordName: String, in storage: Storage) throws -> SyncMetadata? {
        try storage.findSyncMetadata(zoneName: zoneID.zoneName, ownerName: zoneID.ownerName, recordName: recordName)
    }

    /// A memory record as an earlier version saves it.
    static func memoryRecord(objectId: String) throws -> CKRecord {
        let memory = Memory(deviceId: "older-device", content: "Prefers green tea")
        memory.objectId = objectId
        let record = CKRecord(recordType: recordType, recordID: recordID(objectId: objectId, tableName: Memory.tableName))
        record.encryptedValues["payload"] = try memory.encodePayload()
        record.lastModifiedMilliseconds = memory.modified.millisecondsSince1970
        return record
    }

    // MARK: Database files

    /// Runs statements on the database file with the system SQLite, next to the handles Storage keeps.
    static func execute(_ statements: [String], in directory: URL) throws {
        var database: OpaquePointer?
        let path = directory.appendingPathComponent("database.db").path
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw QueryError(message: "open \(path)")
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5000)

        for sql in statements {
            var error: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
                let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
                sqlite3_free(error)
                throw QueryError(message: "\(sql): \(message)")
            }
        }
    }

    /// The single integer an SQL query reads from the database file.
    static func count(_ sql: String, in directory: URL) throws -> Int {
        var database: OpaquePointer?
        let path = directory.appendingPathComponent("database.db").path
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw QueryError(message: "open \(path)")
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5000)

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw QueryError(message: String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw QueryError(message: String(cString: sqlite3_errmsg(database)))
        }
        return Int(sqlite3_column_int64(statement, 0))
    }
}

/// Writes a ZIP archive whose entries are stored without compression, the smallest archive the
/// import can read. The test target does not link ZIPFoundation.
private enum StoredZipArchive {
    static func write(entries: [(name: String, data: Data)], to url: URL) throws {
        var archive = Data()
        var centralDirectory = Data()
        // Regular file, rw-r--r--, as made on UNIX by ZIP 3.0.
        let versionMadeBy: UInt16 = 0x031E
        let externalAttributes = UInt32(0o100644) << 16
        let dosDate: UInt16 = 0x21 // 1980-01-01

        for entry in entries {
            let name = Data(entry.name.utf8)
            let checksum = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let offset = UInt32(archive.count)

            archive.append(uint32: 0x0403_4B50)
            archive.append(uint16: 20) // version needed
            archive.append(uint16: 0) // flags
            archive.append(uint16: 0) // stored
            archive.append(uint16: 0) // time
            archive.append(uint16: dosDate)
            archive.append(uint32: checksum)
            archive.append(uint32: size)
            archive.append(uint32: size)
            archive.append(uint16: UInt16(name.count))
            archive.append(uint16: 0) // extra field
            archive.append(name)
            archive.append(entry.data)

            centralDirectory.append(uint32: 0x0201_4B50)
            centralDirectory.append(uint16: versionMadeBy)
            centralDirectory.append(uint16: 20)
            centralDirectory.append(uint16: 0)
            centralDirectory.append(uint16: 0)
            centralDirectory.append(uint16: 0)
            centralDirectory.append(uint16: dosDate)
            centralDirectory.append(uint32: checksum)
            centralDirectory.append(uint32: size)
            centralDirectory.append(uint32: size)
            centralDirectory.append(uint16: UInt16(name.count))
            centralDirectory.append(uint16: 0) // extra field
            centralDirectory.append(uint16: 0) // comment
            centralDirectory.append(uint16: 0) // disk
            centralDirectory.append(uint16: 0) // internal attributes
            centralDirectory.append(uint32: externalAttributes)
            centralDirectory.append(uint32: offset)
            centralDirectory.append(name)
        }

        let centralDirectoryOffset = UInt32(archive.count)
        archive.append(centralDirectory)
        archive.append(uint32: 0x0605_4B50)
        archive.append(uint16: 0) // disk
        archive.append(uint16: 0) // disk with the central directory
        archive.append(uint16: UInt16(entries.count))
        archive.append(uint16: UInt16(entries.count))
        archive.append(uint32: UInt32(centralDirectory.count))
        archive.append(uint32: centralDirectoryOffset)
        archive.append(uint16: 0) // comment
        try archive.write(to: url)
    }

    private static let crcTable: [UInt32] = (0 ..< 256).map { index in
        var value = UInt32(index)
        for _ in 0 ..< 8 {
            value = value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1
        }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return ~crc
    }
}

private extension Data {
    mutating func append(uint16 value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func append(uint32 value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
