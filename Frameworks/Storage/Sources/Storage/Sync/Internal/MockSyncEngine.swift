import CloudKit
import OrderedCollections
import os

package final class MockCloudContainer: CloudContainer {
    private static let containers = OSAllocatedUnfairLock<[String: MockCloudContainer]>(initialState: [:])
    private let accountStatusLock: OSAllocatedUnfairLock<CKAccountStatus>

    package let containerIdentifier: String?
    package let privateCloudDatabase: MockCloudDatabase

    private init(unregisteredAccountStatus accountStatus: CKAccountStatus, containerIdentifier: String?, privateCloudDatabase: MockCloudDatabase) {
        accountStatusLock = OSAllocatedUnfairLock(initialState: accountStatus)
        self.containerIdentifier = containerIdentifier
        self.privateCloudDatabase = privateCloudDatabase
    }

    package convenience init(accountStatus: CKAccountStatus = .available, containerIdentifier: String?, privateCloudDatabase: MockCloudDatabase) {
        self.init(unregisteredAccountStatus: accountStatus, containerIdentifier: containerIdentifier, privateCloudDatabase: privateCloudDatabase)
        if let containerIdentifier { Self.containers.withLock { $0[containerIdentifier] = self } }
    }

    package func accountStatus() async throws -> CKAccountStatus { accountStatusLock.withLock { $0 } }

    package static func createContainer(identifier containerIdentifier: String) -> MockCloudContainer {
        containers.withLock { map in
            if let existing = map[containerIdentifier] { return existing }
            let database = MockCloudDatabase()
            let container = MockCloudContainer(unregisteredAccountStatus: .available, containerIdentifier: containerIdentifier, privateCloudDatabase: database)
            database.set(container: container)
            map[containerIdentifier] = container
            return container
        }
    }

    package static func == (lhs: MockCloudContainer, rhs: MockCloudContainer) -> Bool { lhs === rhs }
    package func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

package final class MockCloudDatabase: CloudDatabase {
    private struct WeakContainer: @unchecked Sendable { weak var value: MockCloudContainer? }

    private let records = OSAllocatedUnfairLock<[CKRecordZone.ID: [CKRecord.ID: CKRecord]]>(initialState: [:])
    private let containerBox = OSAllocatedUnfairLock<WeakContainer>(initialState: WeakContainer())

    package init() {}

    package func set(container: MockCloudContainer) {
        containerBox.withLock {
            precondition($0.value == nil)
            $0.value = container
        }
    }

    private func requireAvailableAccount() async throws {
        guard let container = containerBox.withLock({ $0.value }) else { return }
        let status = try await container.accountStatus()
        guard status == .available else {
            throw status == .temporarilyUnavailable ? CKError(.accountTemporarilyUnavailable) : CKError(.notAuthenticated)
        }
    }

    package func allRecordZones() async throws -> [CKRecordZone] {
        try await requireAvailableAccount()
        return records.withLock { $0.keys.map { CKRecordZone(zoneID: $0) } }
    }

    func applyZoneChanges(saving zonesToSave: [CKRecordZone], deleting zoneIDsToDelete: [CKRecordZone.ID]) async throws -> (
        saved: [CKRecordZone], deleted: [CKRecordZone.ID], failedDeletes: [CKRecordZone.ID: CKError],
    ) {
        try await requireAvailableAccount()
        return records.withLock { storage in
            var deleted: [CKRecordZone.ID] = []
            var failedDeletes: [CKRecordZone.ID: CKError] = [:]
            for zone in zonesToSave { storage[zone.zoneID] = storage[zone.zoneID] ?? [:] }
            for zoneID in zoneIDsToDelete {
                guard storage[zoneID] != nil else {
                    failedDeletes[zoneID] = CKError(.zoneNotFound)
                    continue
                }
                storage[zoneID] = nil
                deleted.append(zoneID)
            }
            return (zonesToSave, deleted, failedDeletes)
        }
    }

    func applyRecordChanges(saving recordsToSave: [CKRecord], deleting recordIDsToDelete: [CKRecord.ID]) async throws -> (
        saved: [CKRecord], failedSaves: [(record: CKRecord, error: CKError)],
        deleted: [CKRecord.ID], failedDeletes: [CKRecord.ID: CKError],
    ) {
        try await requireAvailableAccount()
        return records.withLock { storage in
            var saved: [CKRecord] = []
            var failedSaves: [(record: CKRecord, error: CKError)] = []
            var deleted: [CKRecord.ID] = []
            var failedDeletes: [CKRecord.ID: CKError] = [:]
            let now = Date.now

            for record in recordsToSave {
                guard storage[record.recordID.zoneID] != nil else {
                    failedSaves.append((record, CKError(.zoneNotFound)))
                    continue
                }
                guard let copy = record.copy() as? CKRecord else { fatalError("Could not copy CKRecord.") }
                if copy.creationDate == nil { copy[CKRecord.SystemFieldKey.creationDate] = now }
                copy[CKRecord.SystemFieldKey.modificationDate] = now
                storage[record.recordID.zoneID]?[record.recordID] = copy
                saved.append(copy)
            }
            for recordID in recordIDsToDelete {
                guard storage[recordID.zoneID] != nil else {
                    failedDeletes[recordID] = CKError(.zoneNotFound)
                    continue
                }
                storage[recordID.zoneID]?[recordID] = nil
                deleted.append(recordID)
            }
            return (saved, failedSaves, deleted, failedDeletes)
        }
    }

    package nonisolated static func == (lhs: MockCloudDatabase, rhs: MockCloudDatabase) -> Bool { lhs === rhs }
    package nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

package final class MockSyncEngine: SyncEngineProtocol {
    package let database: MockCloudDatabase
    package let parentSyncEngine: SyncEngine
    package let state: MockSyncEngineState
    package let delegate: (any SyncEngineDelegate)?
    package var description: String { "\(type(of: self))" }

    package init(database: MockCloudDatabase, parentSyncEngine: SyncEngine, state: MockSyncEngineState, delegate: any SyncEngineDelegate) {
        self.database = database
        self.parentSyncEngine = parentSyncEngine
        self.state = state
        self.delegate = delegate
    }

    package func cancelOperations() async {}
    package func performingFetchChanges() async throws {}

    package func performingSendChanges() async throws {
        var zonesToSave: [CKRecordZone] = []
        var zoneIDsToDelete: [CKRecordZone.ID] = []
        for change in state.pendingDatabaseChanges {
            switch change {
            case let .saveZone(zone): zonesToSave.append(zone)
            case let .deleteZone(zoneID): zoneIDsToDelete.append(zoneID)
            default: break
            }
        }
        if !zonesToSave.isEmpty || !zoneIDsToDelete.isEmpty {
            try Task.checkCancellation()
            let result = try await database.applyZoneChanges(saving: zonesToSave, deleting: zoneIDsToDelete)
            try Task.checkCancellation()
            state.remove(pendingDatabaseChanges: result.saved.map { .saveZone($0) } + result.deleted.map { .deleteZone($0) })
            await parentSyncEngine.handleEvent(
                .sentDatabaseChanges(savedZones: result.saved, failedZoneSaves: [], deletedZoneIDs: result.deleted, failedZoneDeletes: result.failedDeletes),
                syncEngine: self,
            )
        }

        guard !state.pendingRecordZoneChanges.isEmpty, let delegate,
              let batch = await delegate.nextRecordZoneChangeBatch(reason: .manual, options: .init(), syncEngine: self)
        else { return }
        try Task.checkCancellation()
        let result = try await database.applyRecordChanges(saving: batch.recordsToSave, deleting: batch.recordIDsToDelete)
        try Task.checkCancellation()
        state.remove(pendingRecordZoneChanges: result.saved.compactMap { record in
            record.sentQueueId.map { .saveRecord(CKRecord.ID(recordName: $0, zoneID: record.recordID.zoneID)) }
        } + result.deleted.map { .deleteRecord($0) })
        await parentSyncEngine.handleEvent(
            .sentRecordZoneChanges(savedRecords: result.saved, failedRecordSaves: result.failedSaves, deletedRecordIDs: result.deleted, failedRecordDeletes: result.failedDeletes),
            syncEngine: self,
        )
    }
}

package final class MockSyncEngineState: CKSyncEngineStateProtocol {
    private struct Store: Sendable {
        var recordZoneChanges: OrderedSet<CKSyncEngine.PendingRecordZoneChange> = []
        var databaseChanges: OrderedSet<CKSyncEngine.PendingDatabaseChange> = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: Store())

    package init() {}
    package var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { lock.withLock { Array($0.recordZoneChanges) } }
    package var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { lock.withLock { Array($0.databaseChanges) } }
    package func add(pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange]) { lock.withLock { $0.recordZoneChanges.append(contentsOf: pendingRecordZoneChanges) } }
    package func remove(pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange]) { lock.withLock { $0.recordZoneChanges.subtract(pendingRecordZoneChanges) } }
    package func add(pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange]) { lock.withLock { $0.databaseChanges.append(contentsOf: pendingDatabaseChanges) } }
    package func remove(pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange]) { lock.withLock { $0.databaseChanges.subtract(pendingDatabaseChanges) } }
}
