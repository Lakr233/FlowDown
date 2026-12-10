import CloudKit
import Foundation
import os
@testable import Storage
import Testing

@Suite(.serialized)
struct SyncEngineTests {
    @Test(arguments: [false, true])
    func accountChange_removesLocalRowsPendingUploadsAndMetadata(isSwitch: Bool) async throws {
        try await SyncTestEnv.with { env in
            let model = StorageUnitTestSupport.makeCloudModel()
            try env.storage.cloudModelPut(model)
            let recordName = SyncTestEnv.recordName(objectId: model.objectId, tableName: CloudModel.tableName)
            try env.storage.syncMetadataUpdate([SyncTestEnv.metadata(recordName: recordName)])
            let change: CKSyncEngine.Event.AccountChange.ChangeType = isSwitch
                ? .switchAccounts(previousUser: CKRecord.ID(recordName: "previous-user"), currentUser: CKRecord.ID(recordName: "current-user"))
                : .signOut(previousUser: CKRecord.ID(recordName: "previous-user"))
            await env.engine.handleEvent(.accountChange(changeType: change), syncEngine: env.mock)
            #expect(try env.storage.cloudModel(with: model.id) == nil && env.storage.pendingUploadList(tables: [CloudModel.tableName]).isEmpty && SyncTestEnv.findMetadata(recordName: recordName, in: env.storage) == nil)
        }
    }

    @Test
    func remoteMessageDeletion_notifiesConversationOfDeletedMessage() async throws {
        try await SyncTestEnv.with { env in
            let conv = env.storage.conversationMake { _ in }
            let msg = env.storage.makeMessage(with: conv.id) { _ in }
            let recorder = OSAllocatedUnfairLock(initialState: [MessageNotificationInfo]())
            let observer = NotificationCenter.default.addObserver(forName: SyncEngine.MessageChanged, object: nil, queue: nil) { notification in
                if let info = notification.userInfo?[SyncEngine.MessageNotificationKey] as? MessageNotificationInfo { recorder.withLock { $0.append(info) } }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            await env.fetch(deletions: [SyncTestEnv.recordID(objectId: msg.objectId, tableName: Message.tableName)])
            #expect(recorder.withLock { $0 }.compactMap { $0.deletions[conv.id] } == [[msg.objectId]] && env.storage.listMessages(within: conv.id).isEmpty && env.storage.pendingUploadList(tables: [Message.tableName]).isEmpty)
        }
    }

    @Test
    func remoteDeletion_pendingSave_dropsQueuedUploadAndSendsNoRecord() async throws {
        try await SyncTestEnv.with { env in
            let template = ChatTemplateRecord(deviceId: Storage.deviceId, name: "Queued template")
            env.storage.templateSave(record: template)
            let queued = try #require(env.storage.pendingUploadList(tables: [ChatTemplateRecord.tableName]).first)
            let sentSave = CKSyncEngine.PendingRecordZoneChange.saveRecord(SyncTestEnv.sentSaveRecordID(queueId: queued.id, objectId: template.objectId))
            env.mock.state.add(pendingRecordZoneChanges: [sentSave])
            await env.fetch(deletions: [SyncTestEnv.recordID(objectId: template.objectId, tableName: ChatTemplateRecord.tableName)])
            #expect(env.storage.template(with: template.id) == nil && env.storage.pendingUploadList(tables: [ChatTemplateRecord.tableName]).isEmpty)
            #expect(await env.nextBatch() == nil && !env.mock.state.pendingRecordZoneChanges.contains(sentSave))
        }
    }

    @Test
    func olderRemoteCopyOfLocallyDeletedRow_keepsTheDeleteQueued() throws {
        try StorageUnitTestSupport.withStorage { storage in
            let template = ChatTemplateRecord(deviceId: Storage.deviceId, name: "Deleted template")
            storage.templateSave(record: template)
            let record = try SyncTestEnv.serverRecord(for: template, tableName: ChatTemplateRecord.tableName, modifiedDeltaMs: -1000)
            storage.templateMarkDelete(identifier: template.id)
            try storage.handleRemoteUpsert(modifications: [record])
            #expect(storage.pendingUploadList(tables: [ChatTemplateRecord.tableName]).filter { $0.objectId == template.objectId }.map(\.changes) == [.delete])
        }
    }

    @Test(arguments: [true, false])
    func zoneDeletion_requeuesOnlyOnEncryptedDataReset(isEncryptedDataReset: Bool) async throws {
        try await SyncTestEnv.with { env in
            let conv = env.storage.conversationMake { _ in }
            let recordName = try SyncTestEnv.markUploaded(conv, in: env.storage)
            let reason: CKDatabase.DatabaseChange.Deletion.Reason = isEncryptedDataReset ? .encryptedDataReset : .deleted
            await env.engine.handleEvent(.fetchedDatabaseChanges(modifications: [], deletions: [(zoneID: SyncTestEnv.zoneID, reason: reason)]), syncEngine: env.mock)
            let queued = env.storage.pendingUploadList(tables: [Conversation.tableName]).map(\.objectId)
            #expect(queued == (isEncryptedDataReset ? [conv.objectId] : []))
            #expect(try (SyncTestEnv.findMetadata(recordName: recordName, in: env.storage) == nil) == isEncryptedDataReset)
            #expect(isEncryptedDataReset ? hasSaveZone(in: env) : env.mock.state.pendingDatabaseChanges.isEmpty)
        }
    }

    @Test
    func saveFailedAfterEncryptedDataReset_requeuesLocalRows() async throws {
        try await SyncTestEnv.with { env in
            let conv = env.storage.conversationMake { _ in }
            let recordName = try SyncTestEnv.markUploaded(conv, in: env.storage)
            let failed = CKRecord(recordType: SyncTestEnv.recordType, recordID: SyncTestEnv.recordID(recordName))
            let error = CKError(.zoneNotFound, userInfo: [CKErrorUserDidResetEncryptedDataKey: true])
            await env.engine.handleEvent(.sentRecordZoneChanges(savedRecords: [], failedRecordSaves: [(record: failed, error: error)], deletedRecordIDs: [], failedRecordDeletes: [:]), syncEngine: env.mock)
            #expect(try env.storage.pendingUploadList(tables: [Conversation.tableName]).map(\.objectId) == [conv.objectId] && SyncTestEnv.findMetadata(recordName: recordName, in: env.storage) == nil)
            if SyncEngine.isCloudSyncSupported {
                #expect(hasSaveZone(in: env) && !env.mock.state.pendingDatabaseChanges.contains { if case .deleteZone = $0 { true } else { false } })
            }
        }
    }

    @Test(arguments: [true, false])
    func failedDelete_dequeuesOnlyOnZoneNotFound(isZoneNotFound: Bool) async throws {
        try await SyncTestEnv.with { env in
            let conv = env.storage.conversationMake { _ in }
            env.storage.conversationRemove(conversationWith: conv.id)
            #expect(env.storage.pendingUploadList(tables: [Conversation.tableName]).first?.changes == .delete)
            let recordID = SyncTestEnv.recordID(objectId: conv.objectId, tableName: Conversation.tableName)
            env.mock.state.add(pendingRecordZoneChanges: [.deleteRecord(recordID)])
            let error = CKError(isZoneNotFound ? .zoneNotFound : .batchRequestFailed)
            await env.engine.handleEvent(.sentRecordZoneChanges(savedRecords: [], failedRecordSaves: [], deletedRecordIDs: [], failedRecordDeletes: [recordID: error]), syncEngine: env.mock)
            #expect(env.storage.pendingUploadList(tables: [Conversation.tableName]).first?.changes == (isZoneNotFound ? nil : .delete))
            if isZoneNotFound && SyncEngine.isCloudSyncSupported { #expect(!env.mock.state.pendingRecordZoneChanges.contains(.deleteRecord(recordID))) }
        }
    }

    private func hasSaveZone(in env: SyncTestEnv) -> Bool {
        env.mock.state.pendingDatabaseChanges.contains { if case let .saveZone(z) = $0 { z.zoneID.zoneName == SyncTestEnv.zoneID.zoneName } else { false } }
    }
}
