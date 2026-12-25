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
    /// CloudKit user this history belongs to, when the puller knows.
    public var account: String?
    /// Attachments (by `objectId`) whose rows in `attachments` come without their bytes; see `complete(_:)`.
    public var stagedAttachments: [String: LegacyStagedAttachment] = [:]
    /// Non-retired records iCloud failed to deliver or whose payload was missing / could not be decoded.
    public var skippedRecordCount: Int = 0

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

    /// `row` with its bytes, read from the saved batch when they were left there.
    func complete(_ row: LegacyAttachmentRow) throws -> LegacyAttachmentRow {
        guard let staged = stagedAttachments[row.objectId] else { return row }
        return try autoreleasepool {
            try LegacyCloudKitRecordDecoder.attachment(from: Data(contentsOf: staged.file), serverMs: staged.lastModifiedMs)
        }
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
    /// The history of this CloudKit user was merged before; nothing was read.
    case alreadyCompleted(account: String)
    /// Legacy sync is off (and not forced) or CloudKit is not supported on this host.
    case skipped
    /// Offline, unauthenticated, timed out, or transient CloudKit error: caller marks `pendingLegacyCloudPull = true`,
    /// continues immediately with local `Objects.db`, and a future launch continues the pull.
    case deferred(String)
}

/// What one migration run asks of the puller.
public struct LegacyPullRequest: Sendable {
    public var sinceChangeToken: Data?
    /// The person asked for this pull (Settings > Data > Migrate Data).
    public var force: Bool
    public var timeout: TimeInterval
    /// Folder that keeps the progress of an unfinished pull between launches.
    public var stageFolder: URL
    /// CloudKit users whose history was merged before: read again only when `force` is set.
    public var completedAccounts: Set<String>
    /// CloudKit users whose history was erased here: it counts as read, with nothing in it.
    public var erasedAccounts: Set<String> = []
    /// Called with `true` when records start being read from iCloud and with `false` when that ends, however it ends.
    public var onFetching: @Sendable (Bool) -> Void
    /// Called while records are being read with how many were read so far, earlier launches included.
    public var onRecordsRead: @Sendable (Int) -> Void
    /// Whether stopping at a record iCloud could not deliver counts towards going on without it.
    public var countsIncompleteAttempt: Bool

    public init(
        sinceChangeToken: Data? = nil,
        force: Bool = false,
        timeout: TimeInterval = 60,
        stageFolder: URL,
        completedAccounts: Set<String> = [],
        onFetching: @escaping @Sendable (Bool) -> Void = { _ in },
        onRecordsRead: @escaping @Sendable (Int) -> Void = { _ in },
        countsIncompleteAttempt: Bool = true,
    ) {
        self.sinceChangeToken = sinceChangeToken
        self.force = force
        self.timeout = timeout
        self.stageFolder = stageFolder
        self.completedAccounts = completedAccounts
        self.onFetching = onFetching
        self.onRecordsRead = onRecordsRead
        self.countsIncompleteAttempt = countsIncompleteAttempt
    }
}

/// Protocol abstracting the read-only one-time CloudKit pull from the legacy `FlowDownSync` zone so unit tests
/// inject deterministic batches, timeouts, offline errors, and partial deltas without live CloudKit.
public protocol LegacyCloudKitPulling: Sendable {
    func pull(sinceChangeToken: Data?, force: Bool, timeout: TimeInterval) async -> LegacyCloudKitPullResult
    /// Pull that resumes from, and saves its progress to, `request.stageFolder`.
    func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult
    /// The CloudKit user signed in now. Nil when that cannot be told in `timeout` seconds.
    func account(timeout: TimeInterval) async -> String?
}

public extension LegacyCloudKitPulling {
    func account(timeout _: TimeInterval) async -> String? { nil }

    /// For pullers without saved progress: the whole call counts as reading from iCloud.
    func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
        request.onFetching(true)
        defer { request.onFetching(false) }
        return await pull(sinceChangeToken: request.sinceChangeToken, force: request.force, timeout: request.timeout)
    }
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
        // Without files there is nothing that can throw.
        (try? decode(fetched: records.map(\.legacyFetched), deletedRecordNames: deletedRecordNames, nextChangeToken: nextChangeToken))
            ?? LegacyPullDelta(nextChangeToken: nextChangeToken)
    }

    static func attachment(from payload: Data, serverMs: Int64) throws -> LegacyAttachmentRow {
        let decoded = try Attachment.decodePayload(payload)
        if serverMs > decoded.modified.millisecondsSince1970 {
            decoded.modified = Date(millisecondsSince1970: serverMs)
        }
        return LegacyAttachmentRow(decoded, rowId: 0)
    }

    /// Throws only when a payload file in `payloadFolder` cannot be read; a payload that cannot be decoded is logged.
    static func decode(
        fetched records: [LegacyFetchedRecord],
        deletedRecordNames: [String] = [],
        nextChangeToken: Data? = nil,
        payloadFolder: URL? = nil,
    ) throws -> LegacyPullDelta {
        var delta = LegacyPullDelta(nextChangeToken: nextChangeToken)
        for record in records {
            try autoreleasepool {
                try decode(record, payloadFolder: payloadFolder, into: &delta)
            }
        }
        for name in deletedRecordNames {
            if let key = LegacyDeletedRecordKey(recordName: name), !SyncSettings.retiredTables.contains(key.tableName) {
                delta.deletedRecordKeys.append(key)
            }
        }
        return delta
    }

    private static func decode(_ record: LegacyFetchedRecord, payloadFolder: URL?, into delta: inout LegacyPullDelta) throws {
        guard let (_, tableName) = SyncSettings.parseCKRecordID(record.recordName) else { return }
        guard !SyncSettings.retiredTables.contains(tableName) else { return }
        let payloadFile = record.payloadFile.flatMap { payloadFolder?.appendingPathComponent($0) }
        guard let payload = try record.payload ?? payloadFile.map({ try Data(contentsOf: $0) }) else {
            // 5.x saved a record like this when it could not encode what it was for: there is nothing in it to lose.
            Logger.syncEngine.errorFile("[MigrationPull] \(record.recordName) has no payload, nothing to migrate")
            return
        }
        let serverMs = record.lastModifiedMs
        switch tableName {
        case Conversation.tableName:
            if let decoded = try? Conversation.decodePayload(payload) {
                if serverMs > decoded.modified.millisecondsSince1970 {
                    decoded.modified = Date(millisecondsSince1970: serverMs)
                }
                delta.conversations.append(LegacyConversationRow(decoded))
            } else {
                Logger.syncEngine.errorFile("[MigrationPull] failed to decode Conversation \(record.recordName)")
                delta.skippedRecordCount += 1
            }
        case Message.tableName:
            if let decoded = try? Message.decodePayload(payload) {
                if serverMs > decoded.modified.millisecondsSince1970 {
                    decoded.modified = Date(millisecondsSince1970: serverMs)
                }
                delta.messages.append(LegacyPulledMessage(conversationId: decoded.conversationId, row: LegacyMessageRow(decoded)))
            } else {
                Logger.syncEngine.errorFile("[MigrationPull] failed to decode Message \(record.recordName)")
                delta.skippedRecordCount += 1
            }
        case Attachment.tableName:
            if var row = try? attachment(from: payload, serverMs: serverMs) {
                if let payloadFile {
                    row.previewImageData = Data()
                    row.imageRepresentation = Data()
                    row.representedDocument = ""
                    delta.stagedAttachments[row.objectId] = LegacyStagedAttachment(file: payloadFile, lastModifiedMs: serverMs)
                }
                delta.attachments.append(row)
            } else {
                Logger.syncEngine.errorFile("[MigrationPull] failed to decode Attachment \(record.recordName)")
                delta.skippedRecordCount += 1
            }
        case CloudModel.tableName:
            if let decoded = try? CloudModel.decodePayload(payload) {
                if serverMs > decoded.modified.millisecondsSince1970 {
                    decoded.modified = Date(millisecondsSince1970: serverMs)
                }
                delta.cloudModels.append(LegacyCloudModelRow(decoded))
            } else {
                Logger.syncEngine.errorFile("[MigrationPull] failed to decode CloudModel \(record.recordName)")
                delta.skippedRecordCount += 1
            }
        case ModelContextServer.tableName:
            if let decoded = try? ModelContextServer.decodePayload(payload) {
                if serverMs > decoded.modified.millisecondsSince1970 {
                    decoded.modified = Date(millisecondsSince1970: serverMs)
                }
                delta.mcpServers.append(LegacyMCPServerRow(decoded))
            } else {
                Logger.syncEngine.errorFile("[MigrationPull] failed to decode ModelContextServer \(record.recordName)")
                delta.skippedRecordCount += 1
            }
        case ChatTemplateRecord.tableName:
            if let decoded = try? ChatTemplateRecord.decodePayload(payload) {
                if serverMs > decoded.modified.millisecondsSince1970 {
                    decoded.modified = Date(millisecondsSince1970: serverMs)
                }
                delta.chatTemplates.append(LegacyChatTemplateRow(decoded))
            } else {
                Logger.syncEngine.errorFile("[MigrationPull] failed to decode ChatTemplateRecord \(record.recordName)")
                delta.skippedRecordCount += 1
            }
        default:
            break
        }
    }
}

// MARK: - Pull Timeout Policy

/// Timeout policy for the read-only legacy zone fetch: an inactivity timeout (reset by every record, deletion, or change
/// token CloudKit delivers) plus an overall ceiling. Giving up keeps every batch already saved (`LegacyPullStage`).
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
/// - Reads the `FlowDownSync` custom zone batch by batch from its beginning, saving every batch and the change token after
///   it in the request's stage folder, so an interrupted pull continues on the next launch (`LegacyPullRunner`).
/// - NEVER uploads records, NEVER creates/modifies/deletes zones, NEVER writes to legacy upload queues, and NEVER
///   writes to `Documents/Objects.db`.
/// - `timeout` is an INACTIVITY timeout (default 60 s); `LegacyPullTimeoutPolicy.maximumDuration` bounds the whole pull. On
///   inactivity, offline, or unauthenticated state, returns `.deferred` so the caller retries on a future launch.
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

    /// One pull without saved progress.
    public func pull(
        sinceChangeToken: Data?,
        force: Bool = false,
        timeout: TimeInterval = 60,
    ) async -> LegacyCloudKitPullResult {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-pull-\(UUID().uuidString)", isDirectory: true)
        defer { LegacyPullStage.discard(folder) }
        return await pull(LegacyPullRequest(sinceChangeToken: sinceChangeToken, force: force, timeout: timeout, stageFolder: folder))
    }

    public func account(timeout: TimeInterval) async -> String? {
        guard cloudSyncSupportedProvider(), ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
        let folder = FileManager.default.temporaryDirectory
        return try? await LegacyCloudKitZoneFetcher(
            container: CKContainer(identifier: containerIdentifier), incomingFolder: folder, onRecord: {},
        ).prepare(timeout: timeout)
    }

    /// `request.sinceChangeToken` is not used: it belongs to a pull that was merged, and what a new pull still has to
    /// read is known only from its own stage.
    public func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
        if !request.force, !syncEnabledProvider(), !LegacyPullStage.wasRequested(at: request.stageFolder) {
            return .skipped
        }
        guard cloudSyncSupportedProvider() else {
            return request.force ? .deferred("iCloud sync is not available on this device.") : .skipped
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return .skipped
        }
        let counter = LegacyPullCounter(report: request.onRecordsRead)
        return await LegacyPullRunner(
            zoneNames: [Self.zoneID.zoneName],
            fetcher: LegacyCloudKitZoneFetcher(
                container: CKContainer(identifier: containerIdentifier),
                incomingFolder: LegacyPullStage.incomingFolder(in: request.stageFolder),
                onRecord: { counter.recordArrived() },
            ),
            policy: LegacyPullTimeoutPolicy(inactivityTimeout: request.timeout),
            stageFolder: request.stageFolder,
            force: request.force,
            completedAccounts: request.completedAccounts,
            erasedAccounts: request.erasedAccounts,
            onFetching: request.onFetching,
            countsIncompleteAttempt: request.countsIncompleteAttempt,
            counter: counter,
        ).run()
    }
}

/// `LegacyZoneFetching` over CloudKit's private database (`CKFetchRecordZoneChangesOperation` only).
private struct LegacyCloudKitZoneFetcher: LegacyZoneFetching {
    let container: CKContainer
    /// Where payloads that come as files are kept until their batch is saved.
    let incomingFolder: URL
    /// Called for every record as it arrives, before its batch is complete.
    let onRecord: @Sendable () -> Void

    /// `record` for the stage. Large inline payloads and `CKAsset` files are spilled to `incomingFolder` immediately so
    /// they do not sit in memory while the rest of the batch is received. `nil` when iCloud did not deliver an asset;
    /// throws when it cannot be kept on this device.
    private static func received(_ record: CKRecord, incomingFolder: URL) throws -> LegacyFetchedRecord? {
        if let payload = record.encryptedValues[.payload] as? Data {
            guard payload.count > LegacyPullStage.inlinePayloadLimit else {
                return LegacyFetchedRecord(
                    recordName: record.recordID.recordName,
                    payload: payload,
                    lastModifiedMs: record.lastModifiedMilliseconds,
                )
            }
            let copy = incomingFolder.appendingPathComponent(UUID().uuidString, isDirectory: false)
            try FileManager.default.createDirectory(at: incomingFolder, withIntermediateDirectories: true)
            try payload.write(to: copy)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            return LegacyFetchedRecord(
                recordName: record.recordID.recordName, payload: nil, payloadFile: copy.path, lastModifiedMs: record.lastModifiedMilliseconds,
            )
        }
        guard let asset = record[.payloadAsset] as? CKAsset else {
            return record.legacyFetched
        }
        guard let source = asset.fileURL else { return nil }
        let copy = incomingFolder.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try FileManager.default.createDirectory(at: incomingFolder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: copy)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        return LegacyFetchedRecord(
            recordName: record.recordID.recordName, payload: nil, payloadFile: copy.path, lastModifiedMs: record.lastModifiedMilliseconds,
        )
    }

    func prepare(timeout: TimeInterval) async throws -> String {
        let container = container
        return try await CloudKitTimeLimit.run(timeout, timedOut: Self.failure("Timed out waiting for iCloud.")) {
            let status = try await container.accountStatus()
            guard status == .available else {
                Logger.syncEngine.infoFile("[MigrationPull] deferred because iCloud accountStatus=\(status.rawValue)")
                throw Self.failure("iCloud account is not available.")
            }
            return try await container.userRecordID().recordName
        }
    }

    /// One operation per batch (`fetchAllChanges = false`): the token in the zone's result covers exactly the records this
    /// operation delivered before it.
    func fetchBatch(
        zone: String,
        token: Data?,
        policy: LegacyPullTimeoutPolicy,
        startedAt: Date,
    ) async -> LegacyZoneFetchOutcome {
        var serverToken: CKServerChangeToken?
        if let token {
            serverToken = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token)
            // An unreadable token cannot continue anything.
            guard serverToken != nil else { return .tokenExpired }
        }
        let zoneID = CKRecordZone.ID(zoneName: zone, ownerName: CKCurrentUserDefaultName)
        let config = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
        config.previousServerChangeToken = serverToken

        let operation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [zoneID],
            configurationsByRecordZoneID: [zoneID: config],
        )
        operation.fetchAllChanges = false
        operation.qualityOfService = .userInitiated

        struct Collected {
            var batch = LegacyFetchedBatch()
            var undelivered: [String] = []
            var lastActivity = LegacyPullClock.shared.now
            var end: (token: Data, moreComing: Bool)?
            var zoneError: Error?
            var localError: Error?
            var resumed = false
            var continuation: CheckedContinuation<LegacyZoneFetchOutcome, Never>?
        }
        let collected = OSAllocatedUnfairLock(uncheckedState: Collected())

        let finish: @Sendable (LegacyZoneFetchOutcome) -> Void = { outcome in
            let continuation = collected.withLockUnchecked { s -> CheckedContinuation<LegacyZoneFetchOutcome, Never>? in
                guard !s.resumed else { return nil }
                s.resumed = true
                defer { s.continuation = nil }
                return s.continuation
            }
            continuation?.resume(returning: outcome)
        }

        let incomingFolder = incomingFolder
        operation.recordWasChangedBlock = { recordID, result in
            var fetched: LegacyFetchedRecord?
            if case let .success(record) = result {
                do {
                    fetched = try Self.received(record, incomingFolder: incomingFolder)
                } catch {
                    // For example no space left: the batch is not complete, but not because of iCloud.
                    Logger.syncEngine.errorFile("[MigrationPull] cannot keep the payload of \(recordID.recordName): \(error.logCode)")
                    collected.withLockUnchecked { $0.localError = error }
                    return
                }
            }
            collected.withLockUnchecked { s in
                s.lastActivity = LegacyPullClock.shared.now
                if let fetched {
                    s.batch.records.append(fetched)
                } else {
                    s.undelivered.append(recordID.recordName)
                }
            }
            if fetched != nil { onRecord() }
        }
        operation.recordWithIDWasDeletedBlock = { recordID, _ in
            collected.withLockUnchecked { s in
                s.lastActivity = LegacyPullClock.shared.now
                s.batch.deletedRecordNames.append(recordID.recordName)
            }
        }
        operation.recordZoneFetchResultBlock = { fetchedZoneID, result in
            guard fetchedZoneID == zoneID else { return }
            collected.withLockUnchecked { s in
                s.lastActivity = LegacyPullClock.shared.now
                switch result {
                case let .success((serverChangeToken, _, moreComing)):
                    if let data = try? NSKeyedArchiver.archivedData(withRootObject: serverChangeToken, requiringSecureCoding: true) {
                        s.end = (data, moreComing)
                    }
                case let .failure(error):
                    s.zoneError = error
                }
            }
        }
        operation.fetchRecordZoneChangesResultBlock = { result in
            let snapshot = collected.withLockUnchecked { $0 }
            var error = snapshot.zoneError
            if error == nil, case let .failure(operationError) = result { error = operationError }
            if let localError = snapshot.localError {
                finish(.failed(localError.localizedDescription))
            } else if let error {
                finish(Self.outcome(for: error))
            } else if let end = snapshot.end {
                finish(.batch(snapshot.batch, token: end.token, moreComing: end.moreComing, undelivered: snapshot.undelivered))
            } else {
                finish(.failed("iCloud returned no change token."))
            }
        }

        let watchdog = Task.detached(priority: .utility) {
            // Gives up only after `inactivityTimeout` without any CloudKit progress (or the overall ceiling).
            while !Task.isCancelled {
                let (lastActivity, done) = collected.withLockUnchecked { ($0.lastActivity, $0.resumed) }
                if done { return }
                let now = LegacyPullClock.shared.now
                if policy.shouldGiveUp(startedAt: startedAt, lastActivity: lastActivity, now: now) {
                    Logger.syncEngine.infoFile(
                        "[MigrationPull] giving up after \(Int(now.timeIntervalSince(startedAt))) s (idle \(Int(now.timeIntervalSince(lastActivity))) s)",
                    )
                    operation.cancel()
                    finish(.failed("Timed out waiting for iCloud."))
                    return
                }
                let wait = policy.nextCheckInterval(startedAt: startedAt, lastActivity: lastActivity, now: now)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
        defer { watchdog.cancel() }

        let database = container.privateCloudDatabase
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyDone = collected.withLockUnchecked { s -> Bool in
                    if s.resumed { return true }
                    s.continuation = continuation
                    return false
                }
                if alreadyDone {
                    continuation.resume(returning: .failed("Cancelled"))
                    return
                }
                database.add(operation)
            }
        } onCancel: {
            operation.cancel()
            finish(.failed("Cancelled"))
        }
    }

    private static func outcome(for error: Error) -> LegacyZoneFetchOutcome {
        guard let ckError = error as? CKError else { return .failed(error.localizedDescription) }
        switch ckError.code {
        case .zoneNotFound, .userDeletedZone:
            return .zoneMissing
        case .changeTokenExpired:
            return .tokenExpired
        case .requestRateLimited, .zoneBusy, .serviceUnavailable:
            return ckError.retryAfterSeconds.map { .busy($0) } ?? .failed(error.localizedDescription)
        case .partialFailure:
            if let zoneError = ckError.partialErrorsByItemID?.values.first, (zoneError as? CKError)?.code != .partialFailure {
                return outcome(for: zoneError)
            }
            return .failed(error.localizedDescription)
        default:
            return .failed(error.localizedDescription)
        }
    }

    private static func failure(_ reason: String) -> NSError {
        NSError(domain: "LegacyCloudKitPuller", code: -1001, userInfo: [NSLocalizedDescriptionKey: reason])
    }
}

/// Waits for CloudKit, but never longer than `timeout` seconds, and throws `timedOut` then. Not a task group: that waits for
/// `operation` even when CloudKit does not react to cancellation, and an area switch or an erase would wait with it.
public enum CloudKitTimeLimit {
    private struct Waiting<T> {
        var continuation: CheckedContinuation<T, Error>?
        var result: Result<T, Error>?
    }

    public static func run<T: Sendable>(
        _ timeout: TimeInterval, timedOut: any Error, _ operation: @escaping @Sendable () async throws -> T,
    ) async throws -> T {
        let waiting = OSAllocatedUnfairLock(uncheckedState: Waiting<T>())
        let finish: @Sendable (Result<T, Error>) -> Void = { result in
            let continuation = waiting.withLockUnchecked { w -> CheckedContinuation<T, Error>? in
                guard w.result == nil else { return nil }
                w.result = result
                defer { w.continuation = nil }
                return w.continuation
            }
            continuation?.resume(with: result)
        }
        let work = Task {
            do { try await finish(.success(operation())) } catch { finish(.failure(error)) }
        }
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
            finish(.failure(timedOut))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let early = waiting.withLockUnchecked { w -> Result<T, Error>? in
                    if w.result == nil { w.continuation = continuation }
                    return w.result
                }
                if let early { continuation.resume(with: early) }
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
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

    var legacyFetched: LegacyFetchedRecord {
        // One that is there and cannot be read is empty data, which cannot be decoded; nil says that there is none.
        let hasPayload = encryptedValues.allKeys().contains(.payload) || allKeys().contains(.payloadAsset)
        return LegacyFetchedRecord(
            recordName: recordID.recordName, payload: payloadData ?? (hasPayload ? Data() : nil), lastModifiedMs: lastModifiedMilliseconds,
        )
    }
}
