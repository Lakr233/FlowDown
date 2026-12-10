import CloudKit

// MARK: - CloudKit Protocols

package protocol CloudDatabase: AnyObject, Hashable, Sendable {
    func allRecordZones() async throws -> [CKRecordZone]
}

extension CKDatabase: CloudDatabase {}

package protocol CloudContainer<Database>: AnyObject, Equatable, Hashable, Sendable {
    associatedtype Database: CloudDatabase
    func accountStatus() async throws -> CKAccountStatus
    var containerIdentifier: String? { get }
    var privateCloudDatabase: Database { get }
    static func createContainer(identifier containerIdentifier: String) -> Self
}

extension CKContainer: CloudContainer {
    package static func createContainer(identifier containerIdentifier: String) -> Self { Self(identifier: containerIdentifier) }
}

package protocol SyncEngineDelegate: AnyObject, Sendable {
    func handleEvent(_ event: SyncEngine.Event, syncEngine: any SyncEngineProtocol) async
    func nextRecordZoneChangeBatch(
        reason: CKSyncEngine.SyncReason,
        options: CKSyncEngine.SendChangesOptions,
        syncEngine: any SyncEngineProtocol,
    ) async -> CKSyncEngine.RecordZoneChangeBatch?
}

package protocol CKSyncEngineStateProtocol: Sendable {
    var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { get }
    var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { get }
    func add(pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange])
    func remove(pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange])
    func add(pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange])
    func remove(pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange])
}

package protocol SyncEngineProtocol<Database, State>: AnyObject, Sendable, CustomStringConvertible {
    associatedtype State: CKSyncEngineStateProtocol
    associatedtype Database: CloudDatabase
    var database: Database { get }
    var state: State { get }
    func cancelOperations() async
    func performingFetchChanges() async throws
    func performingSendChanges() async throws
}

extension CKSyncEngine: SyncEngineProtocol {
    package func performingFetchChanges() async throws { try await fetchChanges() }
    package func performingSendChanges() async throws { try await sendChanges() }
}

extension CKSyncEngine.State: CKSyncEngineStateProtocol {}

// MARK: - SyncEngine.Event

package extension SyncEngine {
    enum Event: CustomStringConvertible {
        case stateUpdate(stateSerialization: CKSyncEngine.State.Serialization)
        case accountChange(changeType: CKSyncEngine.Event.AccountChange.ChangeType)
        case fetchedDatabaseChanges(modifications: [CKRecordZone.ID], deletions: [(zoneID: CKRecordZone.ID, reason: CKDatabase.DatabaseChange.Deletion.Reason)])
        case fetchedRecordZoneChanges(modifications: [CKRecord], deletions: [(recordID: CKRecord.ID, recordType: CKRecord.RecordType)])
        case sentDatabaseChanges(savedZones: [CKRecordZone], failedZoneSaves: [(zone: CKRecordZone, error: CKError)], deletedZoneIDs: [CKRecordZone.ID], failedZoneDeletes: [CKRecordZone.ID: CKError])
        case sentRecordZoneChanges(savedRecords: [CKRecord], failedRecordSaves: [(record: CKRecord, error: CKError)], deletedRecordIDs: [CKRecord.ID], failedRecordDeletes: [CKRecord.ID: CKError])
        case willFetchChanges, willFetchRecordZoneChanges, didFetchChanges, didFetchRecordZoneChanges
        case willSendChanges, didSendChanges

        init?(_ event: CKSyncEngine.Event) {
            switch event {
            case let .stateUpdate(e): self = .stateUpdate(stateSerialization: e.stateSerialization)
            case let .accountChange(e): self = .accountChange(changeType: e.changeType)
            case let .fetchedDatabaseChanges(e):
                self = .fetchedDatabaseChanges(
                    modifications: e.modifications.map(\.zoneID),
                    deletions: e.deletions.map { (zoneID: $0.zoneID, reason: $0.reason) },
                )
            case let .fetchedRecordZoneChanges(e):
                self = .fetchedRecordZoneChanges(
                    modifications: e.modifications.map(\.record),
                    deletions: e.deletions.map { (recordID: $0.recordID, recordType: $0.recordType) },
                )
            case let .sentDatabaseChanges(e):
                self = .sentDatabaseChanges(
                    savedZones: e.savedZones,
                    failedZoneSaves: e.failedZoneSaves.map { (zone: $0.zone, error: $0.error) },
                    deletedZoneIDs: e.deletedZoneIDs,
                    failedZoneDeletes: e.failedZoneDeletes,
                )
            case let .sentRecordZoneChanges(e):
                self = .sentRecordZoneChanges(
                    savedRecords: e.savedRecords,
                    failedRecordSaves: e.failedRecordSaves.map { (record: $0.record, error: $0.error) },
                    deletedRecordIDs: e.deletedRecordIDs,
                    failedRecordDeletes: e.failedRecordDeletes,
                )
            case .willFetchChanges: self = .willFetchChanges
            case .willFetchRecordZoneChanges: self = .willFetchRecordZoneChanges
            case .didFetchChanges: self = .didFetchChanges
            case .didFetchRecordZoneChanges: self = .didFetchRecordZoneChanges
            case .willSendChanges: self = .willSendChanges
            case .didSendChanges: self = .didSendChanges
            @unknown default: return nil
            }
        }

        package var description: String {
            switch self {
            case .stateUpdate: "stateUpdate"
            case .accountChange: "accountChange"
            case .fetchedDatabaseChanges: "fetchedDatabaseChanges"
            case .fetchedRecordZoneChanges: "fetchedRecordZoneChanges"
            case .sentDatabaseChanges: "sentDatabaseChanges"
            case .sentRecordZoneChanges: "sentRecordZoneChanges"
            case .willFetchChanges: "willFetchChanges"
            case .willFetchRecordZoneChanges: "willFetchRecordZoneChanges"
            case .didFetchRecordZoneChanges: "didFetchRecordZoneChanges"
            case .didFetchChanges: "didFetchChanges"
            case .willSendChanges: "willSendChanges"
            case .didSendChanges: "didSendChanges"
            }
        }
    }
}

// MARK: - CKRecord & UploadQueue Wire Helpers

package extension CKRecord.FieldKey {
    static let sentQueueId = "sentQueueId"
    static let createByDeviceId = "createByDeviceId"
    static let lastModifiedByDeviceId = "lastModifiedByDeviceId"
    static let payload = "payload"
    static let payloadAsset = "payloadAsset"
    static let lastModifiedMilliseconds = "lastModifiedMilliseconds"
}

package extension CKRecord {
    var sentQueueId: String? {
        get { self[.sentQueueId] as? String }
        set { self[.sentQueueId] = newValue }
    }

    var lastModifiedByDeviceId: String? {
        get { self[.lastModifiedByDeviceId] as? String }
        set { self[.lastModifiedByDeviceId] = newValue }
    }

    var lastModifiedMilliseconds: Int64 {
        get { self[.lastModifiedMilliseconds] as? Int64 ?? 0 }
        set { self[.lastModifiedMilliseconds] = newValue }
    }

    var payloadData: Data? {
        if let payload = encryptedValues[.payload] as? Data { return payload }
        if let asset = self[.payloadAsset] as? CKAsset, let url = asset.fileURL { return try? Data(contentsOf: url) }
        return nil
    }

    func clearTemporaryAssets(prefix: URL) {
        guard let asset = self[.payloadAsset] as? CKAsset, let url = asset.fileURL, url.path().hasPrefix(prefix.path()) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

package extension UploadQueue {
    static let CKRecordIDSeparator: String = ":"
    var ckRecordID: String { "\(objectId)\(Self.CKRecordIDSeparator)\(tableName)" }

    static func parseCKRecordID(_ recordID: String) -> (objectId: String, tableName: String)? {
        let splits = recordID.split(separator: Self.CKRecordIDSeparator)
        guard splits.count == 2 else { return nil }
        return (String(splits[0]), String(splits[1]))
    }
}

extension CKRecord: @unchecked @retroactive Sendable {}
extension CKRecordZone: @unchecked @retroactive Sendable {}
extension CKRecordZone.ID: @unchecked @retroactive Sendable {}
