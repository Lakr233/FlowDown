import CloudKit
import Foundation
@testable import Storage
import class Storage.Attachment
import Testing

@Suite(.serialized)
struct StorageEraseAllDataTests {
    @Test
    func eraseAllData_leavesNoRowInUseInAnySyncedTable() throws {
        try withErasedDevice { device, fixture in
            for table in SyncEngine.syncedTables {
                let remaining = try SQLiteProbe.count(table, where: "removed = 0", in: device.directory)
                #expect(remaining == 0, "\(table)")
            }
            let s = device.storage
            #expect(s.conversationList().isEmpty && s.listMessages(within: fixture.conversation.id).isEmpty && s.cloudModelList().isEmpty && s.modelContextServerList().isEmpty && s.templateList().isEmpty)
            #expect(try s.getRecentSummaries().isEmpty && SQLiteProbe.count(Attachment.tableName, where: "length(data) > 0", in: device.directory) == 0 && SQLiteProbe.count(Message.tableName, where: "document != ''", in: device.directory) == 0)
        }
    }

    @Test
    func eraseAllData_queuesOneDeletionForEveryRow() async throws {
        try await SyncTestEnv.with { device in
            let fixture = try Fixture(in: device.storage)
            #expect(Set(fixture.records.map(\.tableName)) == Set(SyncEngine.syncedTables))
            try device.storage.eraseAllData()
            let queued = device.storage.pendingUploadList(tables: SyncEngine.syncedTables)
            #expect(queued.allSatisfy { $0.changes == .delete } && Set(queued.map(\.ckRecordID)) == fixture.recordNames && queued.count == fixture.records.count)
            let batch = try #require(await device.nextBatchForQueue(queued))
            #expect(batch.recordsToSave.isEmpty && Set(batch.recordIDsToDelete.map(\.recordName)) == fixture.recordNames)
        }
    }

    @Test
    func eraseAllData_otherDeviceDeletesTheRowsItFetchesDeletionsFor() async throws {
        try await SyncTestEnv.with { device in
            try await SyncTestEnv.with { other in
                let fixture = try Fixture(in: device.storage)
                try other.storage.handleRemoteUpsert(modifications: try fixture.serverRecords())
                for table in SyncEngine.syncedTables { #expect(try SQLiteProbe.count(table, where: "removed = 0", in: other.directory) == 1, "\(table)") }
                try device.storage.eraseAllData()
                try await other.fetch(deletions: #require(await device.nextBatchForQueue(device.storage.pendingUploadList(tables: SyncEngine.syncedTables))).recordIDsToDelete)
                for table in SyncEngine.syncedTables { #expect(try SQLiteProbe.count(table, in: other.directory) == 0, "\(table)") }
                #expect(other.storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty)
            }
        }
    }

    @Test
    func eraseAllData_olderCopiesFromICloudDoNotComeBack() throws {
        try withErasedDevice { device, fixture in
            try device.storage.handleRemoteUpsert(modifications: try fixture.serverRecords())
            for table in SyncEngine.syncedTables { #expect(try SQLiteProbe.count(table, where: "removed = 0", in: device.directory) == 0, "\(table)") }
            let queued = device.storage.pendingUploadList(tables: SyncEngine.syncedTables)
            #expect(queued.allSatisfy { $0.changes == .delete } && Set(queued.map(\.ckRecordID)) == fixture.recordNames)
        }
    }

    @Test
    func eraseAllData_newerEditFromAnotherDeviceBringsThatRowBack() throws {
        try withErasedDevice { device, fixture in
            let conv = try #require(fixture.records.first { $0.tableName == Conversation.tableName })
            conv.object.markModified(Date.now.addingTimeInterval(60))
            try device.storage.handleRemoteUpsert(modifications: [try SyncTestEnv.serverRecord(for: conv.object, tableName: conv.tableName)])
            #expect(try device.storage.conversationList().map(\.id) == [fixture.conversation.id] && SQLiteProbe.count(Message.tableName, where: "removed = 0", in: device.directory) == 0)
        }
    }

    @Test
    func eraseAllData_keepsSettings() throws {
        let key = "StorageEraseAllDataTests.\(UUID().uuidString)"
        UserDefaults.standard.set("kept", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let syncEnabled = UserDefaults.standard.object(forKey: SyncEngine.syncEnabledDefaultsKey) as? Bool
        try withErasedDevice { _, _ in
            #expect(UserDefaults.standard.string(forKey: key) == "kept" && UserDefaults.standard.object(forKey: SyncEngine.syncEnabledDefaultsKey) as? Bool == syncEnabled)
        }
    }

    private func withErasedDevice(_ body: (SyncTestEnv, Fixture) throws -> Void) throws {
        let device = try SyncTestEnv()
        defer { device.tearDown() }
        let fixture = try Fixture(in: device.storage)
        try device.storage.eraseAllData()
        try body(device, fixture)
    }

    private struct Fixture {
        let conversation: Conversation
        let records: [(tableName: String, object: any Syncable)]
        var recordNames: Set<String> { Set(records.map { SyncTestEnv.recordName(objectId: $0.object.objectId, tableName: $0.tableName) }) }
        func serverRecords() throws -> [CKRecord] { try records.map { try SyncTestEnv.serverRecord(for: $0.object, tableName: $0.tableName) } }

        init(in storage: Storage) throws {
            let deviceId = Storage.deviceId
            conversation = storage.conversationMake { $0.update(\.title, to: "Erased") }
            let message = storage.makeMessage(with: conversation.id) { $0.update(\.document, to: "Erased message") }
            _ = storage.attachmentMake(with: message.id) {
                $0.name = "erased"
                $0.data = Data("erased data".utf8)
            }
            try storage.insertOrUpdateSummary(ConversationSummary(deviceId: deviceId, conversationId: conversation.id))
            try storage.cloudModelPut(StorageUnitTestSupport.makeCloudModel(id: "erased-model", token: "erased-token"))
            _ = storage.modelContextServerMake { $0.endpoint = "https://example.com/mcp" }
            storage.templateSave(record: ChatTemplateRecord(deviceId: deviceId, name: "Erased template"))

            let queued = storage.pendingUploadList(tables: SyncEngine.syncedTables)
            records = try storage.pendingUploadList(queueIds: queued.map(\.id), queryRealObject: true).map { try ($0.tableName, #require($0.realObject)) }
            #expect(records.count == SyncEngine.syncedTables.count)
            try storage.pendingUploadDequeueDeleted(by: records.map { (objectId: $0.object.objectId, tableName: $0.tableName) })
            #expect(storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty)
        }
    }
}
