import CloudKit
import Foundation
import os

// MARK: - Sendable Legacy Small-File Value Snapshots

/// Sendable read-only snapshot of a legacy `CloudModel` row (from `Objects.db` or read-only CloudKit pull).
/// Never logged or printed (may hold `token` and `headers`).
public struct LegacyCloudModelRow: Hashable, Sendable {
    public var objectId: String
    public var deviceId: String
    public var model_identifier: String
    public var model_list_endpoint: String
    public var creation: Date
    public var modified: Date
    public var removed: Bool
    public var endpoint: String
    public var token: String
    public var headers: [String: String]
    public var bodyFields: String
    public var capabilities: Set<ModelCapabilities>
    public var context: ModelContextLength
    public var response_format: CloudModel.ResponseFormat
    public var comment: String
    public var name: String

    public var modifiedMs: Int64 { ConversationTimestamp.milliseconds(of: modified) }

    public init(
        objectId: String,
        deviceId: String = "",
        model_identifier: String = "",
        model_list_endpoint: String = "",
        creation: Date = Date(),
        modified: Date = Date(),
        removed: Bool = false,
        endpoint: String = "",
        token: String = "",
        headers: [String: String] = [:],
        bodyFields: String = "",
        capabilities: Set<ModelCapabilities> = [],
        context: ModelContextLength = .short_8k,
        response_format: CloudModel.ResponseFormat = .default,
        comment: String = "",
        name: String = "",
    ) {
        self.objectId = objectId
        self.deviceId = deviceId
        self.model_identifier = model_identifier
        self.model_list_endpoint = model_list_endpoint
        self.creation = creation
        self.modified = modified
        self.removed = removed
        self.endpoint = endpoint
        self.token = token
        self.headers = headers
        self.bodyFields = bodyFields
        self.capabilities = capabilities
        self.context = context
        self.response_format = response_format
        self.comment = comment
        self.name = name
    }

    public init(_ model: CloudModel) {
        self.init(
            objectId: model.objectId,
            deviceId: model.deviceId,
            model_identifier: model.model_identifier,
            model_list_endpoint: model.model_list_endpoint,
            creation: model.creation,
            modified: model.modified,
            removed: model.removed,
            endpoint: model.endpoint,
            token: model.token,
            headers: model.headers,
            bodyFields: model.bodyFields,
            capabilities: model.capabilities,
            context: model.context,
            response_format: model.response_format,
            comment: model.comment,
            name: model.name,
        )
    }
}

/// Sendable read-only snapshot of a legacy `ModelContextServer` row (never logged; may hold `header`).
public struct LegacyMCPServerRow: Equatable, Sendable {
    public var objectId: String
    public var deviceId: String
    public var name: String
    public var comment: String
    public var type: ModelContextServer.ServerType
    public var endpoint: String
    public var header: String
    public var timeout: Int
    public var isEnabled: Bool
    public var toolsEnabled: ModelContextServer.EnableCodable
    public var resourcesEnabled: ModelContextServer.EnableCodable
    public var templateEnabled: ModelContextServer.EnableCodable
    public var capabilities: StringArrayCodable
    public var removed: Bool
    public var creation: Date
    public var modified: Date

    public var modifiedMs: Int64 { ConversationTimestamp.milliseconds(of: modified) }

    public init(
        objectId: String,
        deviceId: String = "",
        name: String = "",
        comment: String = "",
        type: ModelContextServer.ServerType = .http,
        endpoint: String = "",
        header: String = "",
        timeout: Int = 60,
        isEnabled: Bool = true,
        toolsEnabled: ModelContextServer.EnableCodable = .init(),
        resourcesEnabled: ModelContextServer.EnableCodable = .init(),
        templateEnabled: ModelContextServer.EnableCodable = .init(),
        capabilities: StringArrayCodable = .init([]),
        removed: Bool = false,
        creation: Date = Date(),
        modified: Date = Date(),
    ) {
        self.objectId = objectId
        self.deviceId = deviceId
        self.name = name
        self.comment = comment
        self.type = type
        self.endpoint = endpoint
        self.header = header
        self.timeout = timeout
        self.isEnabled = isEnabled
        self.toolsEnabled = toolsEnabled
        self.resourcesEnabled = resourcesEnabled
        self.templateEnabled = templateEnabled
        self.capabilities = capabilities
        self.removed = removed
        self.creation = creation
        self.modified = modified
    }

    public init(_ server: ModelContextServer) {
        self.init(
            objectId: server.objectId,
            deviceId: server.deviceId,
            name: server.name,
            comment: server.comment,
            type: server.type,
            endpoint: server.endpoint,
            header: server.header,
            timeout: server.timeout,
            isEnabled: server.isEnabled,
            toolsEnabled: server.toolsEnabled,
            resourcesEnabled: server.resourcesEnabled,
            templateEnabled: server.templateEnabled,
            capabilities: server.capabilities,
            removed: server.removed,
            creation: server.creation,
            modified: server.modified,
        )
    }
}

/// Sendable read-only snapshot of a legacy `ChatTemplateRecord` row.
public struct LegacyChatTemplateRow: Hashable, Sendable {
    public var objectId: String
    public var deviceId: String
    public var name: String
    public var avatar: Data
    public var prompt: String
    public var inheritApplicationPrompt: Bool
    public var sortIndex: Double
    public var creation: Date
    public var modified: Date
    public var removed: Bool

    public var modifiedMs: Int64 { ConversationTimestamp.milliseconds(of: modified) }

    public init(
        objectId: String,
        deviceId: String = "",
        name: String = "",
        avatar: Data = Data(),
        prompt: String = "",
        inheritApplicationPrompt: Bool = true,
        sortIndex: Double = 0,
        creation: Date = Date(),
        modified: Date = Date(),
        removed: Bool = false,
    ) {
        self.objectId = objectId
        self.deviceId = deviceId
        self.name = name
        self.avatar = avatar
        self.prompt = prompt
        self.inheritApplicationPrompt = inheritApplicationPrompt
        self.sortIndex = sortIndex
        self.creation = creation
        self.modified = modified
        self.removed = removed
    }

    public init(_ record: ChatTemplateRecord) {
        self.init(
            objectId: record.objectId,
            deviceId: record.deviceId,
            name: record.name,
            avatar: record.avatar,
            prompt: record.prompt,
            inheritApplicationPrompt: record.inheritApplicationPrompt,
            sortIndex: record.sortIndex,
            creation: record.creation,
            modified: record.modified,
            removed: record.removed,
        )
    }
}

// MARK: - Read-Only CloudKit Pull Delta & Protocol

/// Identifies one remotely deleted record fetched from the legacy `FlowDownSync` CloudKit zone.
public struct LegacyDeletedRecordKey: Hashable, Codable, Sendable {
    public var tableName: String
    public var objectId: String

    public init(tableName: String, objectId: String) {
        self.tableName = tableName
        self.objectId = objectId
    }

    public init?(recordName: String) {
        guard let (objectId, tableName) = SyncSettings.parseCKRecordID(recordName) else { return nil }
        self.tableName = tableName
        self.objectId = objectId
    }
}

/// Decoded message row pulled from legacy CloudKit, carrying its parent `conversationId`.
public struct LegacyPulledMessage: Hashable, Sendable {
    public var conversationId: String
    public var row: LegacyMessageRow

    public init(conversationId: String, row: LegacyMessageRow) {
        self.conversationId = conversationId
        self.row = row
    }
}

/// In-memory result of a read-only incremental CloudKit pull from the legacy `FlowDownSync` zone.
/// Overlaid over read-only `Objects.db` rows without ever mutating `Objects.db` or uploading to CloudKit.
public struct LegacyPullDelta: Equatable, Sendable {
    public var conversations: [LegacyConversationRow]
    public var messages: [LegacyPulledMessage]
    public var attachments: [LegacyAttachmentRow]
    public var cloudModels: [LegacyCloudModelRow]
    public var mcpServers: [LegacyMCPServerRow]
    public var chatTemplates: [LegacyChatTemplateRow]
    public var deletedRecordKeys: [LegacyDeletedRecordKey]
    public var nextChangeToken: Data?

    public init(
        conversations: [LegacyConversationRow] = [],
        messages: [LegacyPulledMessage] = [],
        attachments: [LegacyAttachmentRow] = [],
        cloudModels: [LegacyCloudModelRow] = [],
        mcpServers: [LegacyMCPServerRow] = [],
        chatTemplates: [LegacyChatTemplateRow] = [],
        deletedRecordKeys: [LegacyDeletedRecordKey] = [],
        nextChangeToken: Data? = nil,
    ) {
        self.conversations = conversations
        self.messages = messages
        self.attachments = attachments
        self.cloudModels = cloudModels
        self.mcpServers = mcpServers
        self.chatTemplates = chatTemplates
        self.deletedRecordKeys = deletedRecordKeys
        self.nextChangeToken = nextChangeToken
    }

    public var isEmpty: Bool {
        conversations.isEmpty && messages.isEmpty && attachments.isEmpty && cloudModels.isEmpty
            && mcpServers.isEmpty && chatTemplates.isEmpty && deletedRecordKeys.isEmpty
    }

    public var hasSmallFileChanges: Bool {
        if !cloudModels.isEmpty || !mcpServers.isEmpty || !chatTemplates.isEmpty { return true }
        return deletedRecordKeys.contains {
            $0.tableName == CloudModel.tableName
                || $0.tableName == ModelContextServer.tableName
                || $0.tableName == ChatTemplateRecord.tableName
        }
    }
}

/// Outcome of one read-only legacy CloudKit pull attempt (`LegacyCloudKitPulling`).
public enum LegacyCloudKitPullResult: Equatable, Sendable {
    case completed(LegacyPullDelta)
    /// Legacy sync is off (and not forced) or CloudKit is not supported on this host.
    case skipped
    /// Offline, unauthenticated, timed out, or transient CloudKit error: caller marks `pendingLegacyCloudPull = true`,
    /// continues immediately with local `Objects.db`, and retries on future launches.
    case deferred(String)
}

/// Protocol abstracting the read-only one-time CloudKit pull from the legacy `FlowDownSync` zone so unit tests
/// inject deterministic batches, timeouts, offline errors, and partial deltas without live CloudKit.
public protocol LegacyCloudKitPulling: Sendable {
    func pull(sinceChangeToken: Data?, force: Bool, timeout: TimeInterval) async -> LegacyCloudKitPullResult
}

// MARK: - CKRecord Payload Decoder (Read-Only, Reuses Storage+SyncPayload)

/// Decodes fetched `CKRecord`s and record deletions from the legacy `FlowDownSync` zone into a `LegacyPullDelta`
/// using the existing `Syncable.decodePayload(_:)` format (`Storage+SyncPayload.swift`), never writing to `Objects.db`.
public enum LegacyCloudKitRecordDecoder {
    public static func decode(
        records: [CKRecord],
        deletedRecordNames: [String] = [],
        nextChangeToken: Data? = nil,
    ) -> LegacyPullDelta {
        var delta = LegacyPullDelta(nextChangeToken: nextChangeToken)
        for record in records {
            guard let (_, tableName) = SyncSettings.parseCKRecordID(record.recordID.recordName) else { continue }
            guard !SyncSettings.retiredTables.contains(tableName) else { continue }
            guard let payload = record.payloadData else {
                Logger.syncEngine.errorFile("[MigrationPull] missing payload for \(record.recordID.recordName)")
                continue
            }
            let serverMs = record.lastModifiedMilliseconds
            switch tableName {
            case Conversation.tableName:
                if let decoded = try? Conversation.decodePayload(payload) {
                    if serverMs > decoded.modified.millisecondsSince1970 {
                        decoded.modified = Date(millisecondsSince1970: serverMs)
                    }
                    delta.conversations.append(LegacyConversationRow(decoded))
                } else {
                    Logger.syncEngine.errorFile("[MigrationPull] failed to decode Conversation \(record.recordID.recordName)")
                }
            case Message.tableName:
                if let decoded = try? Message.decodePayload(payload) {
                    if serverMs > decoded.modified.millisecondsSince1970 {
                        decoded.modified = Date(millisecondsSince1970: serverMs)
                    }
                    delta.messages.append(LegacyPulledMessage(conversationId: decoded.conversationId, row: LegacyMessageRow(decoded)))
                } else {
                    Logger.syncEngine.errorFile("[MigrationPull] failed to decode Message \(record.recordID.recordName)")
                }
            case Attachment.tableName:
                if let decoded = try? Attachment.decodePayload(payload) {
                    if serverMs > decoded.modified.millisecondsSince1970 {
                        decoded.modified = Date(millisecondsSince1970: serverMs)
                    }
                    delta.attachments.append(LegacyAttachmentRow(decoded, rowId: 0))
                } else {
                    Logger.syncEngine.errorFile("[MigrationPull] failed to decode Attachment \(record.recordID.recordName)")
                }
            case CloudModel.tableName:
                if let decoded = try? CloudModel.decodePayload(payload) {
                    if serverMs > decoded.modified.millisecondsSince1970 {
                        decoded.modified = Date(millisecondsSince1970: serverMs)
                    }
                    delta.cloudModels.append(LegacyCloudModelRow(decoded))
                } else {
                    Logger.syncEngine.errorFile("[MigrationPull] failed to decode CloudModel \(record.recordID.recordName)")
                }
            case ModelContextServer.tableName:
                if let decoded = try? ModelContextServer.decodePayload(payload) {
                    if serverMs > decoded.modified.millisecondsSince1970 {
                        decoded.modified = Date(millisecondsSince1970: serverMs)
                    }
                    delta.mcpServers.append(LegacyMCPServerRow(decoded))
                } else {
                    Logger.syncEngine.errorFile("[MigrationPull] failed to decode ModelContextServer \(record.recordID.recordName)")
                }
            case ChatTemplateRecord.tableName:
                if let decoded = try? ChatTemplateRecord.decodePayload(payload) {
                    if serverMs > decoded.modified.millisecondsSince1970 {
                        decoded.modified = Date(millisecondsSince1970: serverMs)
                    }
                    delta.chatTemplates.append(LegacyChatTemplateRow(decoded))
                } else {
                    Logger.syncEngine.errorFile("[MigrationPull] failed to decode ChatTemplateRecord \(record.recordID.recordName)")
                }
            default:
                continue
            }
        }
        for name in deletedRecordNames {
            if let key = LegacyDeletedRecordKey(recordName: name), !SyncSettings.retiredTables.contains(key.tableName) {
                delta.deletedRecordKeys.append(key)
            }
        }
        return delta
    }
}

// MARK: - Pull Timeout Policy

/// Timeout policy for the read-only legacy zone fetch: an inactivity timeout (reset by every record, deletion, or change
/// token CloudKit delivers) plus an overall ceiling. A plain wall-clock deadline used to cancel large 5.x histories
/// mid-transfer, discard everything fetched, and repeat on every launch, so the pulled history never got migrated.
public struct LegacyPullTimeoutPolicy: Equatable, Sendable {
    public static let defaultMaximumDuration: TimeInterval = 30 * 60

    public var inactivityTimeout: TimeInterval
    public var maximumDuration: TimeInterval

    public init(inactivityTimeout: TimeInterval, maximumDuration: TimeInterval = LegacyPullTimeoutPolicy.defaultMaximumDuration) {
        self.inactivityTimeout = max(1, inactivityTimeout)
        self.maximumDuration = max(self.inactivityTimeout, maximumDuration)
    }

    public func shouldGiveUp(startedAt: Date, lastActivity: Date, now: Date) -> Bool {
        if now.timeIntervalSince(startedAt) >= maximumDuration { return true }
        return now.timeIntervalSince(lastActivity) >= inactivityTimeout
    }

    /// Seconds until the watchdog should check again (never more than 1 s, never less than 50 ms).
    public func nextCheckInterval(startedAt: Date, lastActivity: Date, now: Date) -> TimeInterval {
        let idleLeft = inactivityTimeout - now.timeIntervalSince(lastActivity)
        let totalLeft = maximumDuration - now.timeIntervalSince(startedAt)
        return min(max(min(idleLeft, totalLeft), 0.05), 1)
    }
}

// MARK: - Production Read-Only CloudKit Puller

/// Production read-only CloudKit puller for upgrading 5.x data into FlowDown 6.0 (step 3, commit 7; table 5).
///
/// - Uses `CKFetchRecordZoneChangesOperation` on the `FlowDownSync` custom zone with the incremental token stored in
///   `Local/migration.json` (nil on first pull to pull all existing records without reading or modifying
///   `FlowDownSyncEngineState`).
/// - NEVER uploads records, NEVER creates/modifies/deletes zones, NEVER writes to legacy upload queues, and NEVER
///   writes to `Documents/Objects.db`.
/// - `timeout` is an INACTIVITY timeout (default 60 s): the zone fetch keeps running as long as CloudKit keeps delivering
///   records, deletions, or change tokens, so a large 5.x history is never cut off mid-transfer (which used to throw away
///   everything fetched so far and repeat forever on every launch). A generous overall ceiling
///   (`LegacyPullTimeoutPolicy.maximumDuration`) still bounds a stuck transfer. On inactivity, offline, or
///   unauthenticated state, returns `.deferred` so the caller retries on a future launch.
public final class LegacyCloudKitPuller: LegacyCloudKitPulling, @unchecked Sendable {
    public static let zoneID = CKRecordZone.ID(zoneName: "FlowDownSync", ownerName: CKCurrentUserDefaultName)

    public let containerIdentifier: String
    private let syncEnabledProvider: @Sendable () -> Bool
    private let cloudSyncSupportedProvider: @Sendable () -> Bool

    public init(
        containerIdentifier: String,
        syncEnabledProvider: @escaping @Sendable () -> Bool = { SyncSettings.isSyncEnabled },
        cloudSyncSupportedProvider: @escaping @Sendable () -> Bool = { SyncSettings.isCloudSyncSupported },
    ) {
        self.containerIdentifier = containerIdentifier
        self.syncEnabledProvider = syncEnabledProvider
        self.cloudSyncSupportedProvider = cloudSyncSupportedProvider
    }

    public func pull(
        sinceChangeToken: Data?,
        force: Bool = false,
        timeout: TimeInterval = 60,
    ) async -> LegacyCloudKitPullResult {
        if !force, !syncEnabledProvider() {
            return .skipped
        }
        guard cloudSyncSupportedProvider() else {
            return force ? .deferred("iCloud sync is not available on this device.") : .skipped
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return .skipped
        }

        let policy = LegacyPullTimeoutPolicy(inactivityTimeout: timeout)
        let deadline = Date().addingTimeInterval(policy.inactivityTimeout)
        let container = CKContainer(identifier: containerIdentifier)

        let accountStatus: CKAccountStatus
        do {
            accountStatus = try await runWithTimeout(until: deadline) {
                try await container.accountStatus()
            }
        } catch {
            Logger.syncEngine.infoFile("[MigrationPull] deferred before fetch (account check): \(error.localizedDescription)")
            return .deferred(error.localizedDescription)
        }
        guard accountStatus == .available else {
            Logger.syncEngine.infoFile("[MigrationPull] deferred because iCloud accountStatus=\(accountStatus.rawValue)")
            return .deferred("iCloud account is not available.")
        }

        let initialToken = sinceChangeToken.flatMap(Self.unarchiveToken)
        let firstAttempt = await fetchZoneChanges(database: container.privateCloudDatabase, token: initialToken, policy: policy)
        switch firstAttempt {
        case .changeTokenExpired:
            Logger.syncEngine.infoFile("[MigrationPull] change token expired; retrying full read-only zone fetch")
            let retry = await fetchZoneChanges(database: container.privateCloudDatabase, token: nil, policy: policy)
            switch retry {
            case let .completed(delta): return .completed(delta)
            case let .deferred(reason): return .deferred(reason)
            case .changeTokenExpired: return .deferred("iCloud change token expired.")
            }
        case let .completed(delta):
            return .completed(delta)
        case let .deferred(reason):
            return .deferred(reason)
        }
    }

    private enum FetchOutcome: Sendable {
        case completed(LegacyPullDelta)
        case changeTokenExpired
        case deferred(String)
    }

    private func fetchZoneChanges(
        database: CKDatabase,
        token: CKServerChangeToken?,
        policy: LegacyPullTimeoutPolicy,
    ) async -> FetchOutcome {
        let zoneID = Self.zoneID
        let config = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
        config.previousServerChangeToken = token

        let operation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [zoneID],
            configurationsByRecordZoneID: [zoneID: config],
        )
        operation.fetchAllChanges = true
        operation.qualityOfService = .userInitiated

        final class Collector: @unchecked Sendable {
            let lock = OSAllocatedUnfairLock(initialState: CollectedState())
            struct CollectedState {
                var records: [CKRecord] = []
                var deletedNames: [String] = []
                var lastActivity = Date()
                var nextTokenData: Data?
                var zoneError: Error?
                var resumed = false
                var continuation: CheckedContinuation<FetchOutcome, Never>?
            }
        }

        let collector = Collector()

        let finish: @Sendable (FetchOutcome) -> Void = { outcome in
            let cont = collector.lock.withLock { s -> CheckedContinuation<FetchOutcome, Never>? in
                guard !s.resumed else { return nil }
                s.resumed = true
                defer { s.continuation = nil }
                return s.continuation
            }
            cont?.resume(returning: outcome)
        }

        operation.recordWasChangedBlock = { _, result in
            collector.lock.withLock { s in
                s.lastActivity = Date()
                if case let .success(record) = result {
                    s.records.append(record)
                }
            }
        }
        operation.recordWithIDWasDeletedBlock = { recordID, _ in
            collector.lock.withLock { s in
                s.lastActivity = Date()
                s.deletedNames.append(recordID.recordName)
            }
        }
        operation.recordZoneChangeTokensUpdatedBlock = { _, _, _ in
            // Intermediate batch boundary: CloudKit is still making progress on a large zone.
            collector.lock.withLock { $0.lastActivity = Date() }
        }
        operation.recordZoneFetchResultBlock = { fetchedZoneID, result in
            collector.lock.withLock { $0.lastActivity = Date() }
            guard fetchedZoneID == zoneID else { return }
            switch result {
            case let .success((serverChangeToken, _, _)):
                let data = Self.archiveToken(serverChangeToken)
                collector.lock.withLock { $0.nextTokenData = data }
            case let .failure(error):
                collector.lock.withLock { $0.zoneError = error }
            }
        }
        operation.fetchRecordZoneChangesResultBlock = { result in
            let snapshot = collector.lock.withLock { s in
                (s.records, s.deletedNames, s.nextTokenData, s.zoneError)
            }
            let effectiveError: Error? = switch result {
            case .success: snapshot.3
            case let .failure(err): snapshot.3 ?? err
            }
            if let error = effectiveError {
                if let ckError = error as? CKError {
                    switch ckError.code {
                    case .zoneNotFound, .userDeletedZone:
                        Logger.syncEngine.infoFile("[MigrationPull] legacy FlowDownSync zone not found; nothing to pull")
                        finish(.completed(LegacyPullDelta()))
                        return
                    case .changeTokenExpired:
                        finish(.changeTokenExpired)
                        return
                    default:
                        break
                    }
                }
                Logger.syncEngine.infoFile("[MigrationPull] fetch deferred: \(error.localizedDescription)")
                finish(.deferred(error.localizedDescription))
                return
            }
            let delta = LegacyCloudKitRecordDecoder.decode(
                records: snapshot.0,
                deletedRecordNames: snapshot.1,
                nextChangeToken: snapshot.2,
            )
            Logger.syncEngine.infoFile(
                "[MigrationPull] read-only pull succeeded: conv=\(delta.conversations.count) msg=\(delta.messages.count) att=\(delta.attachments.count) models=\(delta.cloudModels.count) mcp=\(delta.mcpServers.count) tpl=\(delta.chatTemplates.count) del=\(delta.deletedRecordKeys.count)",
            )
            finish(.completed(delta))
        }

        let startedAt = Date()
        let timeoutTask = Task.detached(priority: .utility) {
            // Watchdog: give up only after `inactivityTimeout` without any CloudKit progress (or the overall ceiling),
            // never while a large history is still streaming in.
            while !Task.isCancelled {
                let (lastActivity, done) = collector.lock.withLock { ($0.lastActivity, $0.resumed) }
                if done { return }
                let now = Date()
                if policy.shouldGiveUp(startedAt: startedAt, lastActivity: lastActivity, now: now) {
                    Logger.syncEngine.infoFile(
                        "[MigrationPull] giving up after \(Int(now.timeIntervalSince(startedAt))) s (idle \(Int(now.timeIntervalSince(lastActivity))) s)",
                    )
                    operation.cancel()
                    finish(.deferred("Timed out waiting for iCloud."))
                    return
                }
                let wait = policy.nextCheckInterval(startedAt: startedAt, lastActivity: lastActivity, now: now)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyDone = collector.lock.withLock { s -> Bool in
                    if s.resumed { return true }
                    s.continuation = continuation
                    return false
                }
                if alreadyDone {
                    continuation.resume(returning: .deferred("Cancelled"))
                    return
                }
                database.add(operation)
            }
        } onCancel: {
            operation.cancel()
            finish(.deferred("Cancelled"))
        }
    }

    private func runWithTimeout<T: Sendable>(
        until deadline: Date,
        _ operation: @escaping @Sendable () async throws -> T,
    ) async throws -> T {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            throw NSError(domain: "LegacyCloudKitPuller", code: -1001, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for iCloud."])
        }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                throw NSError(domain: "LegacyCloudKitPuller", code: -1001, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for iCloud."])
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            return first
        }
    }

    private static func archiveToken(_ token: CKServerChangeToken) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    private static func unarchiveToken(_ data: Data) -> CKServerChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }
}

// MARK: - Legacy 5.x CKRecord Read-Only Field Accessors

package extension CKRecord.FieldKey {
    static let payload = "payload"
    static let payloadAsset = "payloadAsset"
    static let lastModifiedMilliseconds = "lastModifiedMilliseconds"
}

package extension CKRecord {
    var lastModifiedMilliseconds: Int64 {
        get { self[.lastModifiedMilliseconds] as? Int64 ?? 0 }
        set { self[.lastModifiedMilliseconds] = newValue }
    }

    var payloadData: Data? {
        if let payload = encryptedValues[.payload] as? Data { return payload }
        if let asset = self[.payloadAsset] as? CKAsset, let url = asset.fileURL { return try? Data(contentsOf: url) }
        return nil
    }
}
