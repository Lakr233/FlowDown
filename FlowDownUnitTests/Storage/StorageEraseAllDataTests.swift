//
//  StorageEraseAllDataTests.swift
//  FlowDownUnitTests
//

import CloudKit
import Foundation
import SQLite3
@testable import Storage
// Testing has an Attachment of its own
import class Storage.Attachment
import Testing

/// Erase All Data on one device, and what iCloud Sync does with it on that device and on another one.
///
/// Records are named `objectId:tableName` in the FlowDownSync zone. The other device is a second
/// database that holds the same rows, as if it had fetched them earlier.
@Suite(.serialized)
struct StorageEraseAllDataTests {
    private static let zoneID = CKRecordZone.ID(zoneName: "FlowDownSync", ownerName: CKCurrentUserDefaultName)
    private static let recordType: CKRecord.RecordType = "SyncObject"

    @Test
    func eraseAllData_leavesNoRowInUseInAnySyncedTable() throws {
        let device = try Device()
        defer { device.tearDown() }
        let fixture = try Fixture(in: device.storage)

        try device.storage.eraseAllData()

        for table in SyncEngine.syncedTables {
            #expect(try device.count(table, where: "removed = 0") == 0, "\(table)")
        }
        let storage = device.storage
        #expect(storage.conversationList().isEmpty)
        #expect(storage.listMessages(within: fixture.conversation.id).isEmpty)
        #expect(storage.cloudModelList().isEmpty)
        #expect(try storage.getAllMemories().isEmpty)
        #expect(storage.modelContextServerList().isEmpty)
        #expect(storage.templateList().isEmpty)
        #expect(try storage.getRecentSummaries().isEmpty)
        // Removed attachments give up their content now rather than at the next launch.
        #expect(try device.count(Attachment.tableName, where: "length(data) > 0") == 0)
        #expect(try device.count(Message.tableName, where: "document != ''") == 0)
    }

    @Test
    func eraseAllData_queuesOneDeletionForEveryRow() async throws {
        let device = try Device()
        defer { device.tearDown() }
        let fixture = try Fixture(in: device.storage)
        #expect(Set(fixture.records.map(\.tableName)) == Set(SyncEngine.syncedTables))

        try device.storage.eraseAllData()

        let queued = device.storage.pendingUploadList(tables: SyncEngine.syncedTables)
        #expect(queued.allSatisfy { $0.changes == .delete })
        #expect(Set(queued.map(\.ckRecordID)) == fixture.recordNames)
        #expect(queued.count == fixture.records.count)

        // The sync engine sends each of them as a deletion of the record, and saves nothing.
        let batch = try #require(await device.nextBatch())
        #expect(batch.recordsToSave.isEmpty)
        #expect(Set(batch.recordIDsToDelete.map(\.recordName)) == fixture.recordNames)
    }

    @Test
    func eraseAllData_otherDeviceDeletesTheRowsItFetchesDeletionsFor() async throws {
        let device = try Device()
        defer { device.tearDown() }
        let other = try Device()
        defer { other.tearDown() }
        let fixture = try Fixture(in: device.storage)
        try other.storage.handleRemoteUpsert(modifications: fixture.records.map { $0.serverRecord() })
        for table in SyncEngine.syncedTables {
            #expect(try other.count(table, where: "removed = 0") == 1, "\(table)")
        }

        try device.storage.eraseAllData()
        let batch = try #require(await device.nextBatch())
        await other.engine.handleEvent(
            .fetchedRecordZoneChanges(
                modifications: [],
                deletions: batch.recordIDsToDelete.map { (recordID: $0, recordType: Self.recordType) },
            ),
            syncEngine: other.mock,
        )

        for table in SyncEngine.syncedTables {
            #expect(try other.count(table, where: "1") == 0, "\(table)")
        }
        #expect(other.storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty)
    }

    /// A fetch can still bring the records as they were before the deletions reached iCloud.
    @Test
    func eraseAllData_olderCopiesFromICloudDoNotComeBack() throws {
        let device = try Device()
        defer { device.tearDown() }
        let fixture = try Fixture(in: device.storage)

        try device.storage.eraseAllData()
        try device.storage.handleRemoteUpsert(modifications: fixture.records.map { $0.serverRecord() })

        for table in SyncEngine.syncedTables {
            #expect(try device.count(table, where: "removed = 0") == 0, "\(table)")
        }
        let queued = device.storage.pendingUploadList(tables: SyncEngine.syncedTables)
        #expect(queued.allSatisfy { $0.changes == .delete })
        #expect(Set(queued.map(\.ckRecordID)) == fixture.recordNames)
    }

    /// The newer change wins: a row another device edits after the erase, before it fetched
    /// the deletion, comes back here. This pins down the known limit of Erase All Data.
    @Test
    func eraseAllData_newerEditFromAnotherDeviceBringsThatRowBack() throws {
        let device = try Device()
        defer { device.tearDown() }
        let fixture = try Fixture(in: device.storage)
        let conversation = try #require(fixture.records.first { $0.tableName == Conversation.tableName })

        try device.storage.eraseAllData()
        conversation.object.markModified(Date.now.addingTimeInterval(60))
        try device.storage.handleRemoteUpsert(modifications: [conversation.serverRecord()])

        #expect(device.storage.conversationList().map(\.id) == [fixture.conversation.id])
        #expect(try device.count(Message.tableName, where: "removed = 0") == 0)
    }

    @Test
    func eraseAllData_keepsSettings() throws {
        let device = try Device()
        defer { device.tearDown() }
        _ = try Fixture(in: device.storage)
        let key = "StorageEraseAllDataTests.\(UUID().uuidString)"
        UserDefaults.standard.set("kept", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let syncEnabled = UserDefaults.standard.object(forKey: SyncEngine.syncEnabledDefaultsKey) as? Bool

        try device.storage.eraseAllData()

        #expect(UserDefaults.standard.string(forKey: key) == "kept")
        #expect(UserDefaults.standard.object(forKey: SyncEngine.syncEnabledDefaultsKey) as? Bool == syncEnabled)
    }
}

// MARK: - Support

private extension StorageEraseAllDataTests {
    final class Device {
        let directory: URL
        let storage: Storage
        let engine: SyncEngine
        let mock: MockSyncEngine

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("StorageEraseAllDataTests", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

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
            try? FileManager.default.removeItem(at: directory)
        }

        /// Hands the queued uploads to the sync engine the way the upload scheduler does, then
        /// asks it for the batch it would send.
        func nextBatch() async -> CKSyncEngine.RecordZoneChangeBatch? {
            let separator = SyncEngine.CKRecordSentQueueIdSeparator
            let changes: [CKSyncEngine.PendingRecordZoneChange] = storage
                .pendingUploadList(tables: SyncEngine.syncedTables)
                .map { queue in
                    if case .delete = queue.changes {
                        return .deleteRecord(CKRecord.ID(recordName: queue.ckRecordID, zoneID: zoneID))
                    }
                    let name = "\(queue.id)\(separator)\(queue.objectId)\(separator)\(Storage.deviceId)"
                    return .saveRecord(CKRecord.ID(recordName: name, zoneID: zoneID))
                }
            mock.state.add(pendingRecordZoneChanges: changes)
            return await engine.nextRecordZoneChangeBatch(
                reason: .manual,
                options: CKSyncEngine.SendChangesOptions(),
                syncEngine: mock,
            )
        }

        /// The number of rows of a table that match an SQL condition, read from the database file.
        func count(_ table: String, where condition: String) throws -> Int {
            var database: OpaquePointer?
            let path = directory.appendingPathComponent("database.db").path
            defer { sqlite3_close(database) }
            guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                throw QueryError(message: "open \(path)")
            }

            var statement: OpaquePointer?
            let sql = "SELECT COUNT(*) FROM \(table) WHERE \(condition)"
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

    struct QueryError: Error {
        let message: String
    }

    /// One row in every synced table, uploaded already: nothing is queued.
    struct Fixture {
        struct Record {
            let tableName: String
            let object: any Syncable

            var recordName: String {
                "\(object.objectId)\(UploadQueue.CKRecordIDSeparator)\(tableName)"
            }

            /// The record as iCloud holds it, with the row as it is now.
            func serverRecord() -> CKRecord {
                let record = CKRecord(
                    recordType: StorageEraseAllDataTests.recordType,
                    recordID: CKRecord.ID(recordName: recordName, zoneID: StorageEraseAllDataTests.zoneID),
                )
                record.encryptedValues["payload"] = try? object.encodePayload()
                record.lastModifiedMilliseconds = object.modified.millisecondsSince1970
                return record
            }
        }

        let conversation: Conversation
        let records: [Record]

        var recordNames: Set<String> {
            Set(records.map(\.recordName))
        }

        init(in storage: Storage) throws {
            let deviceId = Storage.deviceId
            conversation = storage.conversationMake { $0.update(\.title, to: "Erased") }
            let message = storage.makeMessage(with: conversation.id) {
                $0.update(\.document, to: "Erased message")
            }
            _ = storage.attachmentMake(with: message.id) {
                $0.name = "erased"
                $0.data = Data("erased data".utf8)
            }
            try storage.insertOrUpdateSummary(ConversationSummary(deviceId: deviceId, conversationId: conversation.id))
            try storage.cloudModelPut(CloudModel(
                deviceId: deviceId,
                model_identifier: "erased-model",
                endpoint: "https://example.com/v1/chat/completions",
                token: "erased-token",
            ))
            try storage.insertMemory(Memory(deviceId: deviceId, content: "Erased memory", conversationId: conversation.id))
            _ = storage.modelContextServerMake { $0.endpoint = "https://example.com/mcp" }
            storage.templateSave(record: ChatTemplateRecord(deviceId: deviceId, name: "Erased template"))

            // Separate copies of the rows as they are now, the way the upload reads them.
            let queued = storage.pendingUploadList(tables: SyncEngine.syncedTables)
            let objects = storage.pendingUploadList(queueIds: queued.map(\.id), queryRealObject: true)
            records = try objects.map { queue in
                try Record(tableName: queue.tableName, object: #require(queue.realObject))
            }
            #expect(records.count == SyncEngine.syncedTables.count)

            try storage.pendingUploadDequeueDeleted(by: records.map {
                (objectId: $0.object.objectId, tableName: $0.tableName)
            })
            #expect(storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty)
        }
    }
}
