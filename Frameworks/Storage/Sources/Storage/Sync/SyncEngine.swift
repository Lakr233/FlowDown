import CloudKit
import Foundation
import OrderedCollections

public final class MessageNotificationInfo: Sendable {
    public let modifications: [Conversation.ID: [Message.ID]]
    public let deletions: [Conversation.ID: [Message.ID]]
    public var isEmpty: Bool { modifications.isEmpty && deletions.isEmpty }

    public init(modifications: [Conversation.ID: [Message.ID]], deletions: [Conversation.ID: [Message.ID]]) {
        self.modifications = modifications
        self.deletions = deletions
    }
}

public extension SyncEngine {
    static let ConversationChanged: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.ConversationChanged")
    static let MessageChanged: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.MessageChanged")
    static let CloudModelChanged: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.CloudModelChanged")
    static let ModelContextServerChanged: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.ModelContextServerChanged")
    static let ChatTemplateChanged: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.ChatTemplateChanged")
    static let LocalDataDeleted: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.LocalDataDeleted")
    static let ServerDataDeleted: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.ServerDataDeleted")
    static let SyncStatusChanged: Notification.Name = .init("wiki.qaq.flowdown.SyncEngine.SyncStatusChanged")
    static let MessageNotificationKey: String = "Message"
}

public final actor SyncEngine: Sendable {
    public enum Mode: Equatable, Sendable { case live, mock }

    public nonisolated static let syncEnabledDefaultsKey = "com.flowdown.storage.sync.manually.enabled"
    private static let SyncEngineStateKey = "FlowDownSyncEngineState"
    private static let LastSyncDateKey = "FlowDownSyncEngineLastSyncDate"
    private static let zoneID = CKRecordZone.ID(zoneName: "FlowDownSync", ownerName: CKCurrentUserDefaultName)
    private static let recordType: CKRecord.RecordType = "SyncObject"
    package static let CKRecordSentQueueIdSeparator = "##"

    package static let syncedTables: [String] = [
        Conversation.tableName, Message.tableName, Attachment.tableName, ConversationSummary.tableName,
        CloudModel.tableName, ModelContextServer.tableName, ChatTemplateRecord.tableName,
    ]

    /// Tables synced by earlier versions and removed here; left untouched in iCloud for older clients.
    package static let retiredTables: Set<String> = [Memory.tableName]

    package static let temporaryAssetStorage = FileManager.default.temporaryDirectory
        .appendingPathComponent("wiki.qaq.flowdown.syncengine")
        .appending(component: "Asset")

    public nonisolated static var temporaryDirectory: URL { temporaryAssetStorage.deletingLastPathComponent() }
    public nonisolated static var isSyncEnabled: Bool { UserDefaults.standard.bool(forKey: syncEnabledDefaultsKey) }
    public nonisolated static func setSyncEnabled(_ value: Bool) { UserDefaults.standard.set(value, forKey: syncEnabledDefaultsKey) }
    public nonisolated static func resetCachedState() { stateSerializationData = nil }

    public nonisolated static var isCloudSyncSupported: Bool {
        #if targetEnvironment(simulator)
            return false
        #else
            return true
        #endif
    }

    public nonisolated static func isCloudSyncSupported(containerIdentifier _: String?) -> Bool { isCloudSyncSupported }

    public private(set) nonisolated static var LastSyncDate: Date? {
        get { UserDefaults.standard.object(forKey: LastSyncDateKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: LastSyncDateKey) }
    }

    public private(set) static var isSynchronizing = false

    private static var stateSerializationData: Data? {
        get { UserDefaults.standard.data(forKey: SyncEngineStateKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: SyncEngineStateKey)
            UserDefaults.standard.synchronize()
        }
    }

    public let mode: Mode
    public let isAutomaticallySyncing: Bool
    private let createSyncEngine: (@Sendable (SyncEngine) -> any SyncEngineProtocol)?
    private var _syncEngine: (any SyncEngineProtocol)?
    package var isEngineInitialized: Bool { _syncEngine != nil }

    let storage: Storage
    package let container: any CloudContainer
    private var debounceEnqueueTask: Task<Void, Error>?
    private var beginSyncDate: Date = .now
    private var fetchingChangesCount = 0
    private var sendingChangesCount = 0

    public init(storage: Storage, containerIdentifier: String, mode: Mode, automaticallySync: Bool = true) {
        self.storage = storage

        if storage.isReadOnly {
            // 6.0 read-only legacy `Objects.db` path: NEVER instantiate `CKContainer`/`CKSyncEngine`, NEVER attach
            // upload hooks, NEVER create temporary CloudKit asset folders, and NEVER spawn zone creation tasks.
            self.mode = .mock
            isAutomaticallySyncing = false
            container = MockCloudContainer.createContainer(identifier: containerIdentifier)
            createSyncEngine = nil
            return
        }

        self.mode = mode
        isAutomaticallySyncing = automaticallySync

        let makeEngine: @Sendable (SyncEngine) -> any SyncEngineProtocol
        if case .mock = mode {
            // Avoid instantiating CKContainer when CloudKit entitlements are absent (tests/CI).
            let mockContainer = MockCloudContainer.createContainer(identifier: containerIdentifier)
            container = mockContainer
            let privateDatabase = mockContainer.privateCloudDatabase
            makeEngine = { MockSyncEngine(database: privateDatabase, parentSyncEngine: $0, state: MockSyncEngineState(), delegate: $0) }
        } else {
            let liveContainer = CKContainer(identifier: containerIdentifier)
            container = liveContainer
            let privateDatabase = liveContainer.privateCloudDatabase
            makeEngine = { engine in
                var config = CKSyncEngine.Configuration(
                    database: privateDatabase,
                    stateSerialization: SyncEngine.decodeStateSerialization(),
                    delegate: engine,
                )
                config.automaticallySync = automaticallySync
                return CKSyncEngine(config)
            }
        }
        createSyncEngine = SyncEngine.isCloudSyncSupported ? makeEngine : nil

        try? SyncEngine.ensureTemporaryAssetStorage()
        storage.uploadQueueEnqueueHandler = { [weak self] in
            guard let self else { return }
            Task { await self.onUploadQueueEnqueue() }
        }
        Task { await createCustomZoneIfNeeded() }
    }

    static func ensureTemporaryAssetStorage() throws {
        if !FileManager.default.fileExists(atPath: temporaryAssetStorage.path()) {
            try FileManager.default.createDirectory(at: temporaryAssetStorage, withIntermediateDirectories: true)
        }
    }

    private static func decodeStateSerialization() -> CKSyncEngine.State.Serialization? {
        guard let data = stateSerializationData else { return nil }
        do { return try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data) } catch {
            Logger.syncEngine.fault("Failed to decode CKSyncEngine state: \(error)")
            return nil
        }
    }
}

// MARK: - Public Control API

public extension SyncEngine {
    func stopSyncIfNeeded() async throws {
        guard let syncEngine = _syncEngine else { return }
        await syncEngine.cancelOperations()
        _syncEngine = nil
        sendingChangesCount = 0
        fetchingChangesCount = 0
        await postSyncStatus(isSynchronizing: false, lastSyncDate: .now)
        Logger.syncEngine.infoFile("StopSyncIfNeeded")
    }

    func resumeSyncIfNeeded() async throws {
        Logger.syncEngine.infoFile("ResumeSyncIfNeeded")
        try await fetchChanges()
    }

    func fetchChanges() async throws {
        try await withReadyEngine(requireEnabled: true, label: "FetchChanges") { try await $0.performingFetchChanges() }
    }

    func sendChanges() async throws {
        try await withReadyEngine(requireEnabled: true, label: "SendChanges") { try await $0.performingSendChanges() }
    }

    func deleteLocalData() async throws {
        guard !storage.isReadOnly else { return }
        Logger.syncEngine.infoFile("Deleting local data")
        try storage.clearLocalData(tables: SyncEngine.syncedTables)
        SyncEngine.stateSerializationData = nil
        if SyncEngine.isCloudSyncSupported { initializeSyncEngine() }
        await MainActor.run { NotificationCenter.default.post(name: SyncEngine.LocalDataDeleted, object: nil) }
    }

    /// Deletes the FlowDownSync zone in iCloud; completion is announced via `ServerDataDeleted`.
    func deleteServerData() async throws {
        try await withReadyEngine(requireEnabled: false, label: "Deleting server data") { syncEngine in
            // Drop queued saves so a pending record does not recreate the zone right after deletion.
            syncEngine.state.remove(pendingRecordZoneChanges: syncEngine.state.pendingRecordZoneChanges)
            syncEngine.state.add(pendingDatabaseChanges: [.deleteZone(SyncEngine.zoneID)])
            try await syncEngine.performingSendChanges()
        }
    }

    func reloadDataForcefully() async throws {
        guard !storage.isReadOnly, SyncEngine.isCloudSyncSupported else { return }
        Logger.syncEngine.infoFile("Reload data forcefully")
        await _syncEngine?.cancelOperations()
        SyncEngine.stateSerializationData = nil

        let (syncEngine, _) = try ensureSyncEngine()
        // A nil-token fetch returns live records only, never deletions; apply deferred deletions first.
        await applyDeferredRemoteDeletions(syncEngine: syncEngine)
        await createCustomZoneIfNeeded()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try await syncEngine.performingFetchChanges()
    }
}

extension SyncEngine {
    package func applyDeferredRemoteDeletions(syncEngine _: any SyncEngineProtocol) async {
        let deferred: [SyncDeferredDeletion]
        do { deferred = try storage.syncDeferredDeletionList(tables: SyncEngine.syncedTables) } catch {
            Logger.syncEngine.errorFile("ListDeferredDeletions error \(error)")
            return
        }
        guard !deferred.isEmpty else { return }
        Logger.syncEngine.infoFile("Applying \(deferred.count) deferred deletions")
        let deletions = deferred.map {
            (recordID: CKRecord.ID(recordName: $0.recordName, zoneID: SyncEngine.zoneID), recordType: SyncEngine.recordType)
        }
        await handleFetchedRecordZoneChanges(deletions: deletions)
    }
}

// MARK: - Internal Engine Management & Events

private extension SyncEngine {
    func withReadyEngine(requireEnabled: Bool, label: String, _ action: (any SyncEngineProtocol) async throws -> Void) async throws {
        guard !storage.isReadOnly, SyncEngine.isCloudSyncSupported, !requireEnabled || SyncEngine.isSyncEnabled else { return }
        let (syncEngine, initialized) = try ensureSyncEngine()
        Logger.syncEngine.infoFile(label)
        if initialized { try await Task.sleep(nanoseconds: 1_000_000_000) }
        try await action(syncEngine)
    }

    func ensureSyncEngine() throws -> (any SyncEngineProtocol, initialized: Bool) {
        guard !storage.isReadOnly, SyncEngine.isCloudSyncSupported else { throw NSError(domain: "Storage.SyncEngine", code: 1) }
        let initialized = _syncEngine == nil
        if initialized { initializeSyncEngine() }
        guard let syncEngine = _syncEngine else { throw NSError(domain: "Storage.SyncEngine", code: 2) }
        return (syncEngine, initialized)
    }

    func initializeSyncEngine() {
        guard !storage.isReadOnly, SyncEngine.isCloudSyncSupported, let createSyncEngine else {
            _syncEngine = nil
            return
        }
        let syncEngine = createSyncEngine(self)
        _syncEngine = syncEngine
        Logger.syncEngine.infoFile("Initialized sync engine: \(syncEngine)")
    }

    func createCustomZoneIfNeeded() async {
        guard !storage.isReadOnly, SyncEngine.isCloudSyncSupported, SyncEngine.isSyncEnabled else { return }
        do {
            let zones = try await container.privateCloudDatabase.allRecordZones()
            guard !zones.contains(where: { $0.zoneID == SyncEngine.zoneID }) else { return }
            Logger.syncEngine.infoFile("Creating custom zone \(SyncEngine.zoneID)")
            _syncEngine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: SyncEngine.zoneID))])
        } catch {
            Logger.syncEngine.fault("Failed to createCustomZoneIfNeeded: \(error)")
        }
    }

    func onUploadQueueEnqueue() {
        guard !storage.isReadOnly else { return }
        debounceEnqueueTask?.cancel()
        debounceEnqueueTask = Task { [weak self] in
            // 3s debounce reduces churn during streaming inference.
            try await Task.sleep(nanoseconds: 3_000_000_000)
            try Task.checkCancellation()
            try await self?.scheduleUploadIfNeeded()
        }
    }

    func scheduleUploadIfNeeded() async throws {
        try Task.checkCancellation()
        guard !storage.isReadOnly, SyncEngine.isCloudSyncSupported, SyncEngine.isSyncEnabled else { return }
        let accountStatus = try await container.accountStatus()
        guard accountStatus == .available else {
            Logger.syncEngine.infoFile("Skip scheduleUploadIfNeeded because accountStatus=\(accountStatus.rawValue)")
            return
        }

        let objects = storage.pendingUploadList(tables: SyncEngine.syncedTables, batchSize: 100)
        Logger.syncEngine.infoFile("ScheduleUpload \(objects.count)")
        guard !objects.isEmpty, _syncEngine != nil else { return }

        let deviceId = Storage.deviceId
        let pendingChanges: [CKSyncEngine.PendingRecordZoneChange] = objects.map { object in
            if case .delete = object.changes {
                return .deleteRecord(CKRecord.ID(recordName: object.ckRecordID, zoneID: SyncEngine.zoneID))
            }
            let sentQueueId = SyncEngine.makeCKRecordSentQueueId(queueId: object.id, objectId: object.objectId, deviceId: deviceId)
            return .saveRecord(CKRecord.ID(recordName: sentQueueId, zoneID: SyncEngine.zoneID))
        }

        try Task.checkCancellation()
        _syncEngine?.state.add(pendingRecordZoneChanges: pendingChanges)
    }

    func updateSyncActivity(sendingDelta: Int = 0, fetchingDelta: Int = 0) async {
        let wasActive = sendingChangesCount + fetchingChangesCount > 0
        sendingChangesCount = max(sendingChangesCount + sendingDelta, 0)
        fetchingChangesCount = max(fetchingChangesCount + fetchingDelta, 0)
        let isActive = sendingChangesCount + fetchingChangesCount > 0

        if !wasActive, isActive {
            beginSyncDate = .now
            Logger.syncEngine.infoFile("Begin synchronization")
            await postSyncStatus(isSynchronizing: true, lastSyncDate: nil)
        } else if wasActive, !isActive {
            let now = Date.now
            Logger.syncEngine.infoFile("Finish synchronization elapsed \(Int(now.timeIntervalSince(beginSyncDate) * 1000.0))ms")
            await postSyncStatus(isSynchronizing: false, lastSyncDate: now)
        }
    }

    func postSyncStatus(isSynchronizing: Bool, lastSyncDate: Date?) async {
        await MainActor.run {
            if let lastSyncDate { SyncEngine.LastSyncDate = lastSyncDate }
            SyncEngine.isSynchronizing = isSynchronizing
            NotificationCenter.default.post(name: SyncEngine.SyncStatusChanged, object: nil, userInfo: ["isSynchronizing": isSynchronizing])
        }
    }

    func postServerDataDeleted(success: Bool, error: CKError? = nil) async {
        await MainActor.run {
            var info: [AnyHashable: Any] = ["success": success]
            if let error { info["error"] = error }
            NotificationCenter.default.post(name: SyncEngine.ServerDataDeleted, object: nil, userInfo: info)
        }
    }

    func handleFetchedRecordZoneChanges(
        modifications: [CKRecord] = [],
        deletions: [(recordID: CKRecord.ID, recordType: CKRecord.RecordType)] = [],
    ) async {
        Logger.syncEngine.infoFile("Received RecordZoneChanges modifications: \(modifications.count) deletions: \(deletions.count)")
        do { try storage.handleRemoteUpsert(modifications: modifications) }
        catch { Logger.syncEngine.errorFile("HandleRemoteUpsert error \(error)") }
        do { try storage.syncDeferredDeletionRemove(recordNames: modifications.map(\.recordID.recordName)) }
        catch { Logger.syncEngine.errorFile("RemoveDeferredDeletions error \(error)") }

        func objectIdsByTable(_ recordIDs: [CKRecord.ID]) -> [String: [String]] {
            var result: [String: [String]] = [:]
            for recordID in recordIDs {
                guard let (objectId, tableName) = UploadQueue.parseCKRecordID(recordID.recordName) else { continue }
                result[tableName, default: []].append(objectId)
            }
            return result
        }

        // Look up deleted messages' conversations before deleting their rows.
        let deletionsByTable = objectIdsByTable(deletions.map(\.recordID))
        let deletedMessageMap = storage.conversationIds(by: deletionsByTable[Message.tableName] ?? [])

        if !deletions.isEmpty {
            let deletedQueueIds = deletions.compactMap { UploadQueue.parseCKRecordID($0.recordID.recordName) }
            do {
                // Conversations deleted on another device (or by its Erase All Data): their files here go on the list of
                // deletions as their rows go, for the next launch to remove (`handleRemoteDeleted`; review of commit 9,
                // M-1, and of commit 10, L-2).
                try storage.runTransaction { handle in
                    try self.storage.handleRemoteDeleted(deletions: deletions, handle: handle)
                    try self.storage.pendingUploadDequeueDeleted(by: deletedQueueIds, handle: handle)
                    try self.storage.syncDeferredDeletionRemove(recordNames: deletions.map(\.recordID.recordName), handle: handle)
                }
            } catch {
                Logger.syncEngine.errorFile("HandleRemoteDeleted error \(error)")
            }
        }

        let modificationsByTable = objectIdsByTable(modifications.map(\.recordID))
        let modifiedMessageMap = storage.conversationIds(by: modificationsByTable[Message.tableName] ?? [])
        let messageInfo = MessageNotificationInfo(modifications: modifiedMessageMap, deletions: deletedMessageMap)

        let tableNotifications: [(String, Notification.Name)] = [
            (Conversation.tableName, SyncEngine.ConversationChanged),
            (CloudModel.tableName, SyncEngine.CloudModelChanged),
            (ModelContextServer.tableName, SyncEngine.ModelContextServerChanged),
            (ChatTemplateRecord.tableName, SyncEngine.ChatTemplateChanged),
        ]
        let namesToPost = tableNotifications.compactMap { table, name in
            !(modificationsByTable[table] ?? []).isEmpty || !(deletionsByTable[table] ?? []).isEmpty ? name : nil
        }

        await MainActor.run {
            for name in namesToPost { NotificationCenter.default.post(name: name, object: nil) }
            if !messageInfo.isEmpty {
                NotificationCenter.default.post(name: SyncEngine.MessageChanged, object: nil, userInfo: [SyncEngine.MessageNotificationKey: messageInfo])
            }
        }
    }

    func handleSentRecordZoneChanges(
        savedRecords: [CKRecord] = [],
        failedRecordSaves: [(record: CKRecord, error: CKError)] = [],
        deletedRecordIDs: [CKRecord.ID] = [],
        failedRecordDeletes: [CKRecord.ID: CKError] = [:],
        syncEngine: any SyncEngineProtocol,
    ) {
        var newPendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] = []
        var removePendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []

        if !savedRecords.isEmpty {
            var savedLocalQueueIds: [(queueId: UploadQueue.ID, objectId: String, tableName: String)] = []
            var metadatas: [SyncMetadata] = []
            for record in savedRecords {
                guard let (_, tableName) = UploadQueue.parseCKRecordID(record.recordID.recordName),
                      let sentQueueId = record.sentQueueId,
                      let (localQueueId, objectId, _) = SyncEngine.parseCKRecordSentQueueId(sentQueueId)
                else { continue }
                savedLocalQueueIds.append((localQueueId, objectId, tableName))
                metadatas.append(SyncMetadata(record: record))
                record.clearTemporaryAssets(prefix: SyncEngine.temporaryAssetStorage)
            }
            Logger.syncEngine.infoFile("Sent save success record zone: \(savedLocalQueueIds)")
            try? storage.runTransaction { handle in
                try self.storage.syncMetadataUpdate(metadatas, handle: handle)
                try self.storage.pendingUploadDequeue(by: savedLocalQueueIds, handle: handle)
            }
        }

        var pendingUploadChangeStates: [(queueId: UploadQueue.ID, state: UploadQueue.State)] = []
        var needsFullReupload = false

        for (failedRecord, error) in failedRecordSaves {
            failedRecord.clearTemporaryAssets(prefix: SyncEngine.temporaryAssetStorage)
            let recordID = failedRecord.recordID
            let localQueueId = failedRecord.sentQueueId.flatMap(SyncEngine.parseCKRecordSentQueueId)?.queueId
            if error.code != .zoneNotFound {
                removePendingRecordZoneChanges.append(.saveRecord(recordID))
            }

            let nextState: UploadQueue.State
            switch error.code {
            case .serverRecordChanged:
                if let serverRecord = error.serverRecord {
                    try? storage.syncMetadataUpdate([SyncMetadata(record: serverRecord)])
                    nextState = .pending
                } else {
                    Logger.syncEngine.errorFile("No server record for conflict \(error)")
                    nextState = .failed
                }
            case .zoneNotFound:
                Logger.syncEngine.errorFile("zoneNotFound error saving \(recordID): \(error)")
                newPendingDatabaseChanges.append(.saveZone(CKRecordZone(zoneID: recordID.zoneID)))
                if error.userInfo[CKErrorUserDidResetEncryptedDataKey] != nil { needsFullReupload = true }
                nextState = .pending
            case .unknownItem:
                Logger.syncEngine.errorFile("unknownItem error saving \(recordID): \(error)")
                try? storage.syncMetadataRemove(zoneName: recordID.zoneID.zoneName, ownerName: recordID.zoneID.ownerName, recordName: recordID.recordName)
                nextState = .failed
            case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated, .operationCancelled:
                Logger.syncEngine.errorFile("Retryable error saving \(recordID): \(error)")
                nextState = .pending
            default:
                Logger.syncEngine.fault("Unknown error saving record \(recordID): \(error)")
                nextState = .failed
            }
            if let localQueueId { pendingUploadChangeStates.append((localQueueId, nextState)) }
        }

        try? storage.pendingUploadChangeState(by: pendingUploadChangeStates)
        if needsFullReupload {
            try? storage.syncMetadataRemoveAll()
            try? storage.reinitializeUploadQueue()
        }

        var finalDeletedRecordIDs = deletedRecordIDs
        for (recordID, error) in failedRecordDeletes {
            switch error.code {
            case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated,
                 .operationCancelled, .batchRequestFailed, .limitExceeded, .requestRateLimited, .accountTemporarilyUnavailable:
                Logger.database.errorFile("Retryable error deleting \(recordID): \(error)")
            default:
                finalDeletedRecordIDs.append(recordID)
                removePendingRecordZoneChanges.append(.deleteRecord(recordID))
                Logger.syncEngine.fault("Unknown error deleting record \(recordID): \(error)")
            }
        }

        if !finalDeletedRecordIDs.isEmpty {
            let deletedIds = finalDeletedRecordIDs.compactMap { UploadQueue.parseCKRecordID($0.recordName) }
            Logger.syncEngine.debugFile("Sent deleted success record zone: \(deletedIds)")
            try? storage.pendingUploadDequeueDeleted(by: deletedIds)
        }

        if SyncEngine.isCloudSyncSupported {
            syncEngine.state.remove(pendingRecordZoneChanges: removePendingRecordZoneChanges)
            syncEngine.state.add(pendingDatabaseChanges: newPendingDatabaseChanges)
        }
    }

    static func makeCKRecordSentQueueId(queueId: UploadQueue.ID, objectId: String, deviceId: String) -> String {
        "\(queueId)\(CKRecordSentQueueIdSeparator)\(objectId)\(CKRecordSentQueueIdSeparator)\(deviceId)"
    }

    static func parseCKRecordSentQueueId(_ value: String) -> (queueId: UploadQueue.ID, objectId: String, deviceId: String)? {
        let splits = value.split(separator: CKRecordSentQueueIdSeparator)
        guard splits.count == 3, let queueId = UploadQueue.ID(splits[0]) else { return nil }
        return (queueId, String(splits[1]), String(splits[2]))
    }
}

// MARK: - SyncEngineDelegate & CKSyncEngineDelegate

extension SyncEngine: SyncEngineDelegate {
    package func handleEvent(_ event: SyncEngine.Event, syncEngine: any SyncEngineProtocol) async {
        Logger.syncEngine.infoFile("Handling event \(event)")
        switch event {
        case let .accountChange(changeType):
            switch changeType {
            case .signIn: await createCustomZoneIfNeeded()
            case .switchAccounts, .signOut: try? await deleteLocalData()
            @unknown default: Logger.syncEngine.infoFile("Unknown account change")
            }
        case let .stateUpdate(stateSerialization):
            SyncEngine.stateSerializationData = try? JSONEncoder().encode(stateSerialization)
        case let .fetchedDatabaseChanges(modifications, deletions):
            Logger.syncEngine.infoFile("Received DatabaseChanges modifications: \(modifications.count) deletions: \(deletions.count)")
            if deletions.contains(where: { $0.zoneID.zoneName == SyncEngine.zoneID.zoneName && $0.reason == .encryptedDataReset }) {
                Logger.syncEngine.infoFile("Zone deleted by encrypted data reset, re-uploading local data")
                try? storage.syncMetadataRemoveAll()
                try? storage.reinitializeUploadQueue()
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: SyncEngine.zoneID))])
            }
        case let .fetchedRecordZoneChanges(modifications, deletions):
            await handleFetchedRecordZoneChanges(modifications: modifications, deletions: deletions)
        case let .sentDatabaseChanges(savedZones, failedZoneSaves, deletedZoneIDs, failedZoneDeletes):
            for zone in savedZones { Logger.syncEngine.infoFile("SavedRecordZone: \(zone.zoneID)") }
            for (zone, error) in failedZoneSaves { Logger.syncEngine.errorFile("FailedRecordZoneSave: \(zone.zoneID) \(error)") }
            for zoneID in deletedZoneIDs where zoneID == SyncEngine.zoneID {
                await postServerDataDeleted(success: true)
            }
            for (zoneID, error) in failedZoneDeletes {
                Logger.syncEngine.errorFile("failedRecordZoneDelete: \(zoneID) \(error)")
                if zoneID == SyncEngine.zoneID { await postServerDataDeleted(success: false, error: error) }
            }
        case let .sentRecordZoneChanges(savedRecords, failedRecordSaves, deletedRecordIDs, failedRecordDeletes):
            handleSentRecordZoneChanges(
                savedRecords: savedRecords, failedRecordSaves: failedRecordSaves,
                deletedRecordIDs: deletedRecordIDs, failedRecordDeletes: failedRecordDeletes, syncEngine: syncEngine,
            )
        case .willFetchRecordZoneChanges, .willFetchChanges:
            await updateSyncActivity(fetchingDelta: 1)
        case .didFetchRecordZoneChanges:
            await updateSyncActivity(fetchingDelta: -1)
        case .didFetchChanges:
            await updateSyncActivity(fetchingDelta: -1)
            try? await scheduleUploadIfNeeded()
        case .willSendChanges:
            await updateSyncActivity(sendingDelta: 1)
        case .didSendChanges:
            await updateSyncActivity(sendingDelta: -1)
            try? await scheduleUploadIfNeeded()
        }
    }

    package func nextRecordZoneChangeBatch(
        reason: CKSyncEngine.SyncReason,
        options: CKSyncEngine.SendChangesOptions,
        syncEngine: any SyncEngineProtocol,
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        Logger.syncEngine.infoFile("Next push by reason: \(reason)")
        let changes = syncEngine.state.pendingRecordZoneChanges.filter { options.scope.contains($0) }

        var recordsToSave: [CKRecord] = []
        var deleteRecordIDs: OrderedSet<CKRecord.ID> = []
        var saveQueueEntries: [(queueId: UploadQueue.ID, recordId: CKRecord.ID)] = []
        var staleChanges: [CKSyncEngine.PendingRecordZoneChange] = []

        for change in changes {
            switch change {
            case let .saveRecord(recordId):
                guard let (queueId, _, _) = SyncEngine.parseCKRecordSentQueueId(recordId.recordName) else {
                    staleChanges.append(.saveRecord(recordId))
                    continue
                }
                saveQueueEntries.append((queueId, recordId))
            case let .deleteRecord(recordId):
                if let (_, tableName) = UploadQueue.parseCKRecordID(recordId.recordName), SyncEngine.retiredTables.contains(tableName) {
                    staleChanges.append(.deleteRecord(recordId))
                    continue
                }
                deleteRecordIDs.append(recordId)
            @unknown default:
                continue
            }
        }
        if !staleChanges.isEmpty {
            syncEngine.state.remove(pendingRecordZoneChanges: staleChanges)
            staleChanges.removeAll()
        }
        guard !saveQueueEntries.isEmpty || !deleteRecordIDs.isEmpty else { return nil }

        let objects = storage.pendingUploadList(queueIds: saveQueueEntries.map(\.queueId), queryRealObject: true)
        let existingIds = Set(objects.map(\.id))
        staleChanges.append(contentsOf: saveQueueEntries.filter { !existingIds.contains($0.queueId) }.map { .saveRecord($0.recordId) })

        let deviceId = Storage.deviceId
        var latestObjects: [UploadQueue] = []
        for group in Dictionary(grouping: objects, by: \.ckRecordID).values {
            guard let latest = group.max(by: { $0.id < $1.id }) else { continue }
            latestObjects.append(latest)
            for old in group where old.id != latest.id {
                let name = SyncEngine.makeCKRecordSentQueueId(queueId: old.id, objectId: old.objectId, deviceId: deviceId)
                staleChanges.append(.saveRecord(CKRecord.ID(recordName: name, zoneID: SyncEngine.zoneID)))
            }
        }
        if !staleChanges.isEmpty { syncEngine.state.remove(pendingRecordZoneChanges: staleChanges) }

        for object in latestObjects {
            let recordID = CKRecord.ID(recordName: object.ckRecordID, zoneID: SyncEngine.zoneID)
            if object.changes == .delete {
                deleteRecordIDs.append(recordID)
                continue
            }
            let metadata = try? storage.findSyncMetadata(zoneName: SyncEngine.zoneID.zoneName, ownerName: SyncEngine.zoneID.ownerName, recordName: object.ckRecordID)
            let record = metadata?.lastKnownRecord ?? CKRecord(recordType: SyncEngine.recordType, recordID: recordID)
            record.sentQueueId = SyncEngine.makeCKRecordSentQueueId(queueId: object.id, objectId: object.objectId, deviceId: deviceId)
            record.lastModifiedByDeviceId = deviceId
            do {
                try object.populateRecord(record)
                recordsToSave.append(record)
            } catch {
                Logger.syncEngine.errorFile("populateRecord error \(error)")
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            }
        }

        try? storage.pendingUploadChangeState(by: objects.map { ($0.id, .uploading) })
        let recordIDsToDelete = deleteRecordIDs.elements
        guard !recordsToSave.isEmpty || !recordIDsToDelete.isEmpty else { return nil }
        Logger.syncEngine.infoFile("Push batch modifications \(recordsToSave.count) deletions \(recordIDsToDelete.count)")
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: recordsToSave, recordIDsToDelete: recordIDsToDelete, atomicByZone: true)
    }
}

extension SyncEngine: CKSyncEngineDelegate {
    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard let mapped = SyncEngine.Event(event) else { return }
        await handleEvent(mapped, syncEngine: syncEngine)
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await nextRecordZoneChangeBatch(reason: context.reason, options: context.options, syncEngine: syncEngine)
    }

    public func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine _: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        Logger.syncEngine.infoFile("Next fetch by reason: \(context.reason)")
        return context.options
    }
}

private extension UploadQueue {
    func populateRecord(_ record: CKRecord) throws {
        record[.createByDeviceId] = deviceId
        record.lastModifiedMilliseconds = modified.millisecondsSince1970
        guard changes != .delete, let realObject else { return }

        guard let payload = try? realObject.encodePayload() else {
            record.encryptedValues[.payload] = nil
            record[.payloadAsset] = nil
            return
        }
        // Payloads larger than 20 KB are stored as encrypted CKAssets.
        guard payload.count > 1024 * 20 else {
            record.encryptedValues[.payload] = payload
            record[.payloadAsset] = nil
            return
        }
        record.encryptedValues[.payload] = nil
        try SyncEngine.ensureTemporaryAssetStorage()
        let tempURL = SyncEngine.temporaryAssetStorage.appending(component: "\(UUID().uuidString).asset")
        try payload.write(to: tempURL, options: .atomic)
        record[.payloadAsset] = CKAsset(fileURL: tempURL)
    }
}
