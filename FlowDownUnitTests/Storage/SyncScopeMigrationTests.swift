//
//  SyncScopeMigrationTests.swift
//  FlowDownUnitTests
//

import CloudKit
import Foundation
@testable import Storage
import Testing

/// Covers the one-time upgrade from Sync Scope: which stored preferences need a resync,
/// and that a group that was off gets every local row queued once, under its own record name.
struct SyncScopeMigrationTests {
    private static let zoneID = CKRecordZone.ID(zoneName: "FlowDownSync", ownerName: CKCurrentUserDefaultName)
    private static let recordType: CKRecord.RecordType = "SyncObject"
    private static let memoryKey = "com.flowdown.storage.sync.group.memory"
    private static let conversationsKey = "com.flowdown.storage.sync.group.conversations"
    private static let modelsKey = "com.flowdown.storage.sync.group.models"
    private static let templatesKey = "com.flowdown.storage.sync.group.templates"

    // MARK: - Plan

    @Test
    func plan_nothingStored_doesNothing() {
        let defaults = Self.makeDefaults()
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: true) == .none)
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: false) == .none)
    }

    @Test
    func plan_everyStoredGroupOn_onlyRemovesPreferences() {
        let defaults = Self.makeDefaults()
        defaults.set(true, forKey: Self.templatesKey)
        defaults.set(true, forKey: Self.modelsKey)
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: true) == .removePreferences)
    }

    @Test
    func plan_groupOffWhileSyncOff_onlyRemovesPreferences() {
        let defaults = Self.makeDefaults()
        defaults.set(false, forKey: Self.templatesKey)
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: false) == .removePreferences)
    }

    @Test
    func plan_groupsOffWhileSyncOn_resyncsTheirTables() {
        let defaults = Self.makeDefaults()
        defaults.set(false, forKey: Self.conversationsKey)
        defaults.set(false, forKey: Self.templatesKey)
        defaults.set(true, forKey: Self.modelsKey)

        let expected = [
            Conversation.tableName,
            Message.tableName,
            Attachment.tableName,
            ConversationSummary.tableName,
            ChatTemplateRecord.tableName,
        ]
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: true) == .resync(tables: expected))
    }

    @Test
    func plan_nonBoolValue_readsAsOn() {
        let defaults = Self.makeDefaults()
        defaults.set("off", forKey: Self.templatesKey)
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: true) == .removePreferences)
    }

    /// Memory was removed, so its group being off leaves nothing to sync again.
    @Test
    func plan_memoryGroupOffWhileSyncOn_onlyRemovesPreferences() {
        let defaults = Self.makeDefaults()
        defaults.set(false, forKey: Self.memoryKey)
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: true) == .removePreferences)

        defaults.set(false, forKey: Self.modelsKey)
        #expect(SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: true) == .resync(tables: [CloudModel.tableName]))
    }

    // MARK: - Migration

    @Test
    func migrate_groupOffWhileSyncOn_queuesEveryRowOfThatGroupOnly() async throws {
        let environment = try Environment()
        defer { environment.tearDown() }
        let storage = environment.storage
        let defaults = Self.makeDefaults()
        defaults.set(false, forKey: Self.templatesKey)
        defaults.set(true, forKey: Self.modelsKey)

        // Uploaded before the group was turned off: nothing queued, so only a full re-enqueue sends it again.
        let uploaded = try Self.makeUploadedTemplate(name: "Uploaded", in: storage)
        // Saved while the group was off: still queued.
        let pending = ChatTemplateRecord(deviceId: Storage.deviceId, name: "Pending")
        storage.templateSave(record: pending)
        // Removed on this device after its delete went out.
        let removed = try Self.makeUploadedTemplate(name: "Removed", in: storage)
        storage.templateMarkDelete(identifier: removed.id)
        try storage.pendingUploadDequeueDeleted(by: [(objectId: removed.objectId, tableName: ChatTemplateRecord.tableName)])
        // A group that was on and is fully uploaded stays as it is.
        let model = CloudModel(
            deviceId: Storage.deviceId,
            model_identifier: "synced-model",
            endpoint: "https://example.com/v1/chat/completions",
            token: "synced-token",
        )
        try storage.cloudModelPut(model)
        try storage.pendingUploadDequeueDeleted(by: [(objectId: model.objectId, tableName: CloudModel.tableName)])

        await environment.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)

        let queued = storage.pendingUploadList(tables: [ChatTemplateRecord.tableName])
        #expect(Set(queued.map(\.objectId)) == [uploaded.objectId, pending.objectId, removed.objectId])
        #expect(queued.first { $0.objectId == removed.objectId }?.changes == .delete)
        #expect(queued.first { $0.objectId == uploaded.objectId }?.changes == .insert)
        #expect(storage.pendingUploadList(tables: [CloudModel.tableName]).isEmpty)
        #expect(defaults.object(forKey: Self.templatesKey) == nil)
        #expect(defaults.object(forKey: Self.modelsKey) == nil)

        // Later launches find nothing stored and queue nothing more.
        let queuedIds = storage.pendingUploadList(tables: SyncEngine.syncedTables).map(\.id)
        await environment.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)
        #expect(storage.pendingUploadList(tables: SyncEngine.syncedTables).map(\.id) == queuedIds)
    }

    @Test
    func migrate_queuedRowAlreadyInICloud_savesOverItsOwnRecord() async throws {
        let environment = try Environment()
        defer { environment.tearDown() }
        let storage = environment.storage
        let defaults = Self.makeDefaults()
        defaults.set(false, forKey: Self.templatesKey)

        let template = try Self.makeUploadedTemplate(name: "Uploaded", in: storage)
        let recordName = Self.makeRecordName(objectId: template.objectId, tableName: ChatTemplateRecord.tableName)

        await environment.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)

        let queued = try #require(storage.pendingUploadList(tables: [ChatTemplateRecord.tableName]).first)
        let separator = SyncEngine.CKRecordSentQueueIdSeparator
        environment.mock.state.add(pendingRecordZoneChanges: [
            .saveRecord(CKRecord.ID(
                recordName: "\(queued.id)\(separator)\(template.objectId)\(separator)\(Storage.deviceId)",
                zoneID: Self.zoneID,
            )),
        ])

        let batch = try #require(await environment.engine.nextRecordZoneChangeBatch(
            reason: .manual,
            options: CKSyncEngine.SendChangesOptions(),
            syncEngine: environment.mock,
        ))

        // The record name comes from the object, not the queue entry or the device,
        // so the save lands on the record iCloud already has.
        #expect(batch.recordsToSave.map(\.recordID.recordName) == [recordName])
        #expect(batch.recordIDsToDelete.isEmpty)
    }

    @Test
    func migrate_groupOffWhileSyncOff_removesPreferencesAndQueuesNothing() async throws {
        let environment = try Environment()
        defer { environment.tearDown() }
        let defaults = Self.makeDefaults()
        defaults.set(false, forKey: Self.templatesKey)
        _ = try Self.makeUploadedTemplate(name: "Uploaded", in: environment.storage)

        await environment.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: false)

        #expect(environment.storage.pendingUploadList(tables: [ChatTemplateRecord.tableName]).isEmpty)
        #expect(defaults.object(forKey: Self.templatesKey) == nil)
    }

    @Test
    func migrate_memoryGroupOffWhileSyncOn_removesPreferenceAndQueuesNothing() async throws {
        let environment = try Environment()
        defer { environment.tearDown() }
        let defaults = Self.makeDefaults()
        defaults.set(false, forKey: Self.memoryKey)
        _ = try Self.makeUploadedTemplate(name: "Uploaded", in: environment.storage)

        await environment.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)

        #expect(environment.storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty)
        #expect(defaults.object(forKey: Self.memoryKey) == nil)
    }

    @Test
    func migrate_everyGroupOn_removesPreferencesAndQueuesNothing() async throws {
        let environment = try Environment()
        defer { environment.tearDown() }
        let defaults = Self.makeDefaults()
        for group in SyncScopeMigration.legacyGroups {
            defaults.set(true, forKey: group.key)
        }
        _ = try Self.makeUploadedTemplate(name: "Uploaded", in: environment.storage)

        await environment.engine.migrateSyncScopeIfNeeded(defaults: defaults, isSyncEnabled: true)

        #expect(environment.storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty)
        #expect(SyncScopeMigration.legacyGroups.allSatisfy { defaults.object(forKey: $0.key) == nil })
    }
}

// MARK: - Support

private extension SyncScopeMigrationTests {
    final class Environment {
        let directory: URL
        let storage: Storage
        let engine: SyncEngine
        let mock: MockSyncEngine

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("SyncScopeMigrationTests", isDirectory: true)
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
    }

    /// A throwaway defaults domain, so the cases never touch the app's own preferences.
    static func makeDefaults() -> UserDefaults {
        let suiteName = "SyncScopeMigrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    static func makeRecordName(objectId: String, tableName: String) -> String {
        "\(objectId)\(UploadQueue.CKRecordIDSeparator)\(tableName)"
    }

    /// A template whose upload already finished: no queued upload, one `SyncMetadata` row.
    static func makeUploadedTemplate(name: String, in storage: Storage) throws -> ChatTemplateRecord {
        let template = ChatTemplateRecord(deviceId: Storage.deviceId, name: name)
        storage.templateSave(record: template)
        try storage.pendingUploadDequeueDeleted(by: [(objectId: template.objectId, tableName: ChatTemplateRecord.tableName)])

        let recordName = makeRecordName(objectId: template.objectId, tableName: ChatTemplateRecord.tableName)
        try storage.syncMetadataUpdate([
            SyncMetadata(record: CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: recordName, zoneID: zoneID))),
        ])
        #expect(storage.pendingUploadList(tables: [ChatTemplateRecord.tableName]).allSatisfy { $0.objectId != template.objectId })
        return template
    }
}
