import CloudKit
import Foundation
@testable import Storage
import class Storage.Attachment
import Testing

struct SyncScopeMigrationTests {
    private static func key(_ group: String) -> String { "com.flowdown.storage.sync.group.\(group)" }

    /// `expectedTables`: `nil` -> `.none`, `[]` -> `.removePreferences`, non-empty -> `.resync(tables:)`.
    static let planCases: [(bools: [String: Bool], sync: Bool, expectedTables: [String]?)] = [
        ([:], true, nil), ([:], false, nil),
        ([key("templates"): true, key("models"): true], true, []),
        ([key("templates"): false], false, []),
        ([key("conversations"): false, key("templates"): false, key("models"): true], true, [Conversation.tableName, Message.tableName, Attachment.tableName, ConversationSummary.tableName, ChatTemplateRecord.tableName]),
        ([key("memory"): false], true, []),
        ([key("memory"): false, key("models"): false], true, [CloudModel.tableName]),
    ]

    @Test(arguments: planCases)
    func plan_matchesLegacyPreferences(_ testCase: (bools: [String: Bool], sync: Bool, expectedTables: [String]?)) throws {
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("SyncScopeMigrationTests")
        defer { defaults.removePersistentDomain(forName: suite) }
        for (k, v) in testCase.bools { defaults.set(v, forKey: k) }
        let expected: SyncScopeMigration.Plan = testCase.expectedTables.map { $0.isEmpty ? .removePreferences : .resync(tables: $0) } ?? .none
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: testCase.sync) == expected)
    }

    @Test
    func plan_nonBoolValue_readsAsOn() throws {
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("SyncScopeMigrationTests")
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("off", forKey: Self.key("templates"))
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: true) == .removePreferences)
    }

    @Test
    func migrate_groupOffWhileSyncOn_queuesEveryRowOfThatGroupOnly() async throws {
        try await withMigrationEnv([Self.key("templates"): false, Self.key("models"): true]) { env, defaults in
            let uploaded = try makeUploadedTemplate(name: "Uploaded", in: env.storage)
            let pending = ChatTemplateRecord(deviceId: Storage.deviceId, name: "Pending")
            env.storage.templateSave(record: pending)
            let removed = try makeUploadedTemplate(name: "Removed", in: env.storage)
            env.storage.templateMarkDelete(identifier: removed.id)
            try env.storage.pendingUploadDequeueDeleted(by: [(objectId: removed.objectId, tableName: ChatTemplateRecord.tableName)])
            let model = StorageUnitTestSupport.makeCloudModel()
            try env.storage.cloudModelPut(model)
            try env.storage.pendingUploadDequeueDeleted(by: [(objectId: model.objectId, tableName: CloudModel.tableName)])

            await env.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)
            let queued = env.storage.pendingUploadList(tables: [ChatTemplateRecord.tableName])
            #expect(Set(queued.map(\.objectId)) == [uploaded.objectId, pending.objectId, removed.objectId])
            #expect(queued.first { $0.objectId == removed.objectId }?.changes == .delete && queued.first { $0.objectId == uploaded.objectId }?.changes == .insert)
            #expect(env.storage.pendingUploadList(tables: [CloudModel.tableName]).isEmpty && defaults.object(forKey: Self.key("templates")) == nil && defaults.object(forKey: Self.key("models")) == nil)

            let queuedIds = env.storage.pendingUploadList(tables: SyncEngine.syncedTables).map(\.id)
            await env.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)
            #expect(env.storage.pendingUploadList(tables: SyncEngine.syncedTables).map(\.id) == queuedIds)
        }
    }

    @Test
    func migrate_queuedRowAlreadyInICloud_savesOverItsOwnRecord() async throws {
        try await withMigrationEnv([Self.key("templates"): false]) { env, defaults in
            let template = try makeUploadedTemplate(name: "Uploaded", in: env.storage)
            await env.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)
            let queued = try #require(env.storage.pendingUploadList(tables: [ChatTemplateRecord.tableName]).first)
            env.mock.state.add(pendingRecordZoneChanges: [.saveRecord(SyncTestEnv.sentSaveRecordID(queueId: queued.id, objectId: template.objectId))])
            let batch = try #require(await env.nextBatch())
            #expect(batch.recordsToSave.map(\.recordID.recordName) == [SyncTestEnv.recordName(objectId: template.objectId, tableName: ChatTemplateRecord.tableName)] && batch.recordIDsToDelete.isEmpty)
        }
    }

    static let noResyncCases: [(keys: [String: Bool], sync: Bool)] = [
        ([key("templates"): false], false),
        ([key("memory"): false], true),
        (Dictionary(uniqueKeysWithValues: SyncScopeMigration.legacyGroups.map { ($0.key, true) }), true),
    ]

    @Test(arguments: noResyncCases)
    func migrate_withoutResyncNeeded_removesPreferencesAndQueuesNothing(keys: [String: Bool], sync: Bool) async throws {
        try await withMigrationEnv(keys) { env, defaults in
            _ = try makeUploadedTemplate(name: "Uploaded", in: env.storage)
            await env.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: sync)
            #expect(env.storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty && keys.keys.allSatisfy { defaults.object(forKey: $0) == nil })
        }
    }

    private func withMigrationEnv(_ prefs: [String: Bool], _ body: (SyncTestEnv, UserDefaults) async throws -> Void) async throws {
        try await SyncTestEnv.with { env in
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("SyncScopeMigrationTests")
            defer { defaults.removePersistentDomain(forName: suite) }
            for (k, v) in prefs { defaults.set(v, forKey: k) }
            try await body(env, defaults)
        }
    }

    private func makeUploadedTemplate(name: String, in storage: Storage) throws -> ChatTemplateRecord {
        let template = ChatTemplateRecord(deviceId: Storage.deviceId, name: name)
        storage.templateSave(record: template)
        try SyncTestEnv.markUploaded(template, in: storage)
        return template
    }
}
