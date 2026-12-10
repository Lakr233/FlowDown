import CloudKit
import Foundation
@testable import Storage
import Testing

@Suite(.serialized)
struct SyncDeferredDeletionTests {
    @Test
    func deferredDeletionTable_freshDatabase_savesListsAndRemovesByRecordName() throws {
        try StorageUnitTestSupport.withStorage { storage in
            let (serverName, templateName) = (SyncTestEnv.recordName(objectId: "server-id", tableName: ModelContextServer.tableName), SyncTestEnv.recordName(objectId: "template-id", tableName: ChatTemplateRecord.tableName))
            try storage.syncDeferredDeletionSave([
                SyncDeferredDeletion(tableName: ModelContextServer.tableName, recordName: serverName),
                SyncDeferredDeletion(tableName: ChatTemplateRecord.tableName, recordName: templateName),
            ])
            try storage.syncDeferredDeletionSave([SyncDeferredDeletion(tableName: ModelContextServer.tableName, recordName: serverName)])
            #expect(try storage.syncDeferredDeletionList(tables: [ModelContextServer.tableName]).map(\.recordName) == [serverName] && storage.syncDeferredDeletionList(tables: []).isEmpty)
            let both = try storage.syncDeferredDeletionList(tables: [ModelContextServer.tableName, ChatTemplateRecord.tableName])
            #expect(both.count == 2 && Set(both.map(\.recordName)) == [serverName, templateName])
            try storage.syncDeferredDeletionRemove(recordNames: [serverName])
            #expect(try storage.syncDeferredDeletionList(tables: [ModelContextServer.tableName]).isEmpty && storage.syncDeferredDeletionList(tables: [ChatTemplateRecord.tableName]).map(\.recordName) == [templateName])
        }
    }

    @Test(arguments: [false, true])
    func remoteDeletion_deletesRowAndClearsDeferredEntry(hadLeftoverDeferred: Bool) async throws {
        try await withServerEnv(named: "Deleted MCP", deferred: hadLeftoverDeferred) { env, server, recordName in
            await env.fetchRecordNames(deletions: [recordName])
            let deferred = try env.storage.syncDeferredDeletionList(tables: [ModelContextServer.tableName])
            #expect(env.storage.modelContextServerWith(server.id) == nil && env.storage.pendingUploadList(tables: [ModelContextServer.tableName]).isEmpty && deferred.isEmpty)
        }
    }

    @Test
    func remoteModification_afterLeftoverDeferredDeletion_dropsDeferredDeletion() async throws {
        try await withServerEnv(named: "Re-created MCP", deferred: true) { env, server, recordName in
            await env.fetchRecordNames(modifications: [recordName])
            let deferred = try env.storage.syncDeferredDeletionList(tables: [ModelContextServer.tableName])
            #expect(deferred.isEmpty)
            await env.engine.applyDeferredRemoteDeletions(syncEngine: env.mock)
            #expect(env.storage.modelContextServerWith(server.id) != nil && env.storage.pendingUploadList(tables: [ModelContextServer.tableName]).map(\.objectId) == [server.objectId])
        }
    }

    @Test
    func leftoverDeferredDeletion_applied_deletesRowPendingUploadAndMetadata() async throws {
        try await withServerEnv(named: "Deleted MCP", deferred: true) { env, server, recordName in
            try env.storage.syncMetadataUpdate([SyncTestEnv.metadata(recordName: recordName)])
            await env.engine.applyDeferredRemoteDeletions(syncEngine: env.mock)
            #expect(env.storage.modelContextServerWith(server.id) == nil && env.storage.pendingUploadList(tables: [ModelContextServer.tableName]).isEmpty)
            #expect(try SyncTestEnv.findMetadata(recordName: recordName, in: env.storage) == nil && env.storage.syncDeferredDeletionList(tables: [ModelContextServer.tableName]).isEmpty)
        }
    }

    @Test
    func accountSwitch_clearsLeftoverDeferredDeletions() async throws {
        try await withServerEnv(named: "Local MCP", deferred: true) { env, _, _ in
            await env.engine.handleEvent(.accountChange(changeType: .switchAccounts(previousUser: CKRecord.ID(recordName: "previous-user"), currentUser: CKRecord.ID(recordName: "current-user"))), syncEngine: env.mock)
            let deferred = try env.storage.syncDeferredDeletionList(tables: [ModelContextServer.tableName])
            #expect(deferred.isEmpty)
        }
    }

    private func withServerEnv(named name: String, deferred: Bool, _ body: (SyncTestEnv, ModelContextServer, String) async throws -> Void) async throws {
        try await SyncTestEnv.with { env in
            let server = env.storage.modelContextServerMake { $0.update(\.name, to: name) }
            let recordName = SyncTestEnv.recordName(objectId: server.objectId, tableName: ModelContextServer.tableName)
            if deferred { try env.storage.syncDeferredDeletionSave([SyncDeferredDeletion(tableName: ModelContextServer.tableName, recordName: recordName)]) }
            try await body(env, server, recordName)
        }
    }
}
