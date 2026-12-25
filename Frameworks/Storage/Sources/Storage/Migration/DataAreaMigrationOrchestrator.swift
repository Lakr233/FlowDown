import CryptoKit
import Foundation
import os

// MARK: - Progress, Result & Errors

/// Live progress published while migrating FlowDown 5.x data into a 6.0 data area.
public struct MigrationProgress: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case idle
        case pullingLegacyCloud
        case smallFiles
        case conversations
        case completed
        case stopped
    }

    public var phase: Phase
    /// While `pullingLegacyCloud`, the records read so far: how many there are is not known, and `total` stays 0.
    public var completed: Int
    public var total: Int
    public var failedCount: Int

    public init(phase: Phase = .idle, completed: Int = 0, total: Int = 0, failedCount: Int = 0) {
        self.phase = phase
        self.completed = completed
        self.total = total
        self.failedCount = failedCount
    }

    public var isMigrating: Bool {
        phase == .pullingLegacyCloud || phase == .smallFiles || phase == .conversations
    }

    public var fractionCompleted: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(completed) / Double(total), 0), 1)
    }
}

/// The conversations written from the saved batches of a pull (`LegacyPullStage`), saved now and then while the rest is.
struct LegacyWrittenConversations {
    /// Nil without a finished pull.
    private let stageFolder: URL?
    private var ids: Set<String>
    private var unsaved = 0
    private var savedAt = Date()

    init(stageFolder: URL?) {
        self.stageFolder = stageFolder
        ids = stageFolder.map(LegacyPullStage.writtenConversations(at:)) ?? []
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    mutating func insert(_ id: String) {
        guard stageFolder != nil, ids.insert(id).inserted else { return }
        unsaved += 1
        if unsaved >= 20 || Date().timeIntervalSince(savedAt) >= 2 { save() }
    }

    mutating func save() {
        guard let stageFolder, unsaved > 0 else { return }
        LegacyPullStage.saveWrittenConversations(ids, at: stageFolder)
        unsaved = 0
        savedAt = Date()
    }
}

/// Reason a migration run stopped before finishing all items.
public enum MigrationStopReason: String, Equatable, Sendable {
    case cancelled
    case rootChanged
    case readOnly
}

/// How the read-only legacy CloudKit pull of one migration run ended (`DataAreaMigrationOrchestrator.onLegacyPullEnded`).
public enum LegacyPullEndOutcome: Equatable, Sendable {
    /// The pull finished; the run now migrates every conversation and deletion it brought (`touchedConversations`).
    case completed(touchedConversations: Int)
    /// Offline, signed out, or no progress from iCloud: a later launch continues it, unless a pull completed before.
    case deferred
    /// Legacy sync is off or unsupported on this host.
    case skipped
}

/// Summary returned by `DataAreaMigrationOrchestrator.run(...)` and `runPhase1SmallFilesOnly(...)`.
public struct MigrationRunResult: Equatable, Sendable {
    public var stoppedEarly = false
    public var stoppedReason: MigrationStopReason?
    public var legacyPullDeferred = false
    public var legacyPullHadSmallFileChanges = false
    public var smallFilesMigrated = 0
    public var smallFilesSkipped = 0
    public var smallFilesFailed = 0
    public var smallFilesDeferredNotDownloaded = 0
    public var conversationsMigrated = 0
    public var conversationsSkipped = 0
    public var conversationsFailed = 0
    public var conversationsDeferredNotDownloaded = 0
    /// Those of `conversationsFailed` that were moved before and whose packages can be neither read nor filled again: nothing of
    /// them is still to be moved.
    public var damagedConversations = 0
    /// Whether this run completed a legacy CloudKit pull (its conversations and deletions are migrated in the same run).
    public var legacyPullCompleted = false
    /// The name Files shows of a package that cannot be read and may be the one of an old conversation: nothing says whose it is.
    public var unreadablePackage: String?
    public var state: MigrationState = .init()

    public init() {}
}

/// Outcome of on-demand single-conversation migration (`migrateSingleConversationOnQueue`).
public enum SingleConversationMigrationOutcome: Equatable, Sendable {
    /// Package exists on disk, verified, and recorded in `Local/migration.json`.
    case migrated(packageURL: URL)
    /// Conversation had a deletion marker or was removed in legacy DB; marker verified, no package written.
    case deleted
    /// Package or deletion marker is in iCloud and not downloaded yet; download was requested.
    case notDownloaded
    /// Conversation does not exist in `Objects.db` (e.g. brand-new 6.0 conversation).
    case notFoundInLegacyDB
    /// Data area is read-only.
    case readOnly
}

/// Post-write read-back verification errors (table 5: items are marked complete ONLY after verification passes).
public enum MigrationVerificationError: Error, Equatable, Sendable, CustomStringConvertible {
    case fileMissing(String)
    case deletionMarkerMissing(String)
    case smallFileDecodeFailed(kind: SmallFileKind, id: String)
    case smallFileFieldMismatch(kind: SmallFileKind, id: String, field: String)
    case keychainSecretMismatch(kind: SmallFileKind, id: String)
    case conversationHeaderMismatch(id: String, expected: String, actual: String?)
    case conversationRecordCountMismatch(id: String, expected: Int, actual: Int)
    case conversationRecordMissing(id: String, recordId: String)
    case conversationRecordMismatch(id: String, recordId: String)
    case conversationAttachmentMissing(id: String, fileName: String)
    case conversationAttachmentBytesMismatch(id: String, fileName: String)

    public var description: String {
        switch self {
        case let .fileMissing(path): "migrated file missing on disk: \(path)"
        case let .deletionMarkerMissing(path): "deletion marker missing on disk: \(path)"
        case let .smallFileDecodeFailed(kind, id): "cannot decode migrated \(kind.fileExtension) \(id)"
        case let .smallFileFieldMismatch(kind, id, field): "migrated \(kind.fileExtension) \(id) field mismatch: \(field)"
        case let .keychainSecretMismatch(kind, id): "migrated Keychain secret mismatch for \(kind.rawValue) \(id)"
        case let .conversationHeaderMismatch(id, expected, actual):
            "migrated conversation \(id) header mismatch: expected \(expected), got \(actual ?? "<nil>")"
        case let .conversationRecordCountMismatch(id, expected, actual):
            "migrated conversation \(id) record count mismatch: expected \(expected), got \(actual)"
        case let .conversationRecordMissing(id, recordId):
            "migrated conversation \(id) missing record \(recordId)"
        case let .conversationRecordMismatch(id, recordId):
            "migrated conversation \(id) record content mismatch for \(recordId)"
        case let .conversationAttachmentMissing(id, fileName):
            "migrated conversation \(id) missing attachment \(fileName)"
        case let .conversationAttachmentBytesMismatch(id, fileName):
            "migrated conversation \(id) attachment bytes mismatch for \(fileName)"
        }
    }
}

// MARK: - Read-Only Legacy Conversation Summary

/// Lightweight conversation header read strictly read-only from `Objects.db` for newest-to-oldest ordering.
public struct LegacyConversationSummary: Hashable, Sendable {
    public var objectId: String
    public var title: String
    public var creation: Date
    public var modified: Date
    public var removed: Bool

    public init(objectId: String, title: String = "", creation: Date, modified: Date, removed: Bool) {
        self.objectId = objectId
        self.title = title
        self.creation = creation
        self.modified = modified
        self.removed = removed
    }
}

// MARK: - Deterministic In-Memory ID Repair

enum DeterministicLegacyID {
    /// Derives a deterministic RFC 4122 UUID string from `seed` so dirty legacy rows with empty or invalid `objectId`
    /// repair identically across devices and crash-restarts without ever mutating `Objects.db`.
    static func uuidString(seed: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        let uuid = uuid_t(
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15],
        )
        return UUID(uuid: uuid).uuidString
    }

    static func repairedCloudModelId(_ row: LegacyCloudModelRow) -> String {
        if SmallFileKind.isValidObjectId(row.objectId) { return row.objectId }
        let seed = "cloudmodel|\(row.deviceId)|\(ConversationTimestamp.milliseconds(of: row.creation))|\(row.model_identifier)|\(row.endpoint)|\(row.name)"
        return uuidString(seed: seed)
    }

    static func repairedMCPServerId(_ row: LegacyMCPServerRow) -> String {
        if SmallFileKind.isValidObjectId(row.objectId) { return row.objectId }
        let seed = "mcp|\(row.deviceId)|\(ConversationTimestamp.milliseconds(of: row.creation))|\(row.endpoint)|\(row.name)"
        return uuidString(seed: seed)
    }

    static func repairedChatTemplateUUID(_ row: LegacyChatTemplateRow) -> UUID {
        if let uuid = UUID(uuidString: row.objectId) { return uuid }
        let seed = "template|\(row.objectId)|\(row.deviceId)|\(ConversationTimestamp.milliseconds(of: row.creation))|\(row.name)"
        return UUID(uuidString: uuidString(seed: seed)) ?? UUID()
    }
}

// MARK: - Read-Only Legacy Snapshot Overlay (Objects.db + LegacyPullDelta)

/// Merges read-only `Objects.db` rows with an optional `LegacyPullDelta` pulled from CloudKit in memory,
/// leaving `Documents/Objects.db` byte-for-byte untouched.
public final class LegacyMigrationSource: @unchecked Sendable {
    private let reader: any LegacyDatabaseReading
    private let delta: LegacyPullDelta
    private let localModels: [String: String]

    private let remoteConversationsByLowerId: [String: LegacyConversationRow]
    private let remoteMessagesByConvLowerId: [String: [LegacyMessageRow]]
    private let remoteAttachmentsByMessageLowerId: [String: [LegacyAttachmentRow]]
    private let deletedConversationsLowerIds: Set<String>
    private let deletedMessagesLowerIds: Set<String>
    private let deletedAttachmentsLowerIds: Set<String>
    private let deletedModelsLowerIds: Set<String>
    private let deletedMCPLowerIds: Set<String>
    private let deletedTemplatesLowerIds: Set<String>
    private let deletedOriginalIdsByTableAndLowerId: [String: [String: String]]
    private let touchedConversationLowerIds: Set<String>
    private let touchedModelLowerIds: Set<String>
    private let touchedMCPLowerIds: Set<String>
    private let touchedTemplateLowerIds: Set<String>

    public init(reader: any LegacyDatabaseReading, delta: LegacyPullDelta = LegacyPullDelta(), localModels: [String: String] = [:]) {
        self.reader = reader
        self.delta = delta
        self.localModels = localModels

        var convMap: [String: LegacyConversationRow] = [:]
        for conv in delta.conversations {
            let key = conv.objectId.lowercased()
            if let existing = convMap[key], existing.modified > conv.modified { continue }
            convMap[key] = conv
        }
        remoteConversationsByLowerId = convMap

        var msgByConv: [String: [LegacyMessageRow]] = [:]
        for pulled in delta.messages {
            msgByConv[pulled.conversationId.lowercased(), default: []].append(pulled.row)
        }
        remoteMessagesByConvLowerId = msgByConv

        var attByMsg: [String: [LegacyAttachmentRow]] = [:]
        for att in delta.attachments {
            attByMsg[att.messageId.lowercased(), default: []].append(att)
        }
        remoteAttachmentsByMessageLowerId = attByMsg

        var delConv: Set<String> = []
        var delMsg: Set<String> = []
        var delAtt: Set<String> = []
        var delModel: Set<String> = []
        var delMCP: Set<String> = []
        var delTpl: Set<String> = []
        var origByTable: [String: [String: String]] = [:]

        for key in delta.deletedRecordKeys {
            let lower = key.objectId.lowercased()
            origByTable[key.tableName, default: [:]][lower] = key.objectId
            switch key.tableName {
            case Conversation.tableName: delConv.insert(lower)
            case Message.tableName: delMsg.insert(lower)
            case Attachment.tableName: delAtt.insert(lower)
            case CloudModel.tableName: delModel.insert(lower)
            case ModelContextServer.tableName: delMCP.insert(lower)
            case ChatTemplateRecord.tableName: delTpl.insert(lower)
            default: break
            }
        }
        deletedConversationsLowerIds = delConv
        deletedMessagesLowerIds = delMsg
        deletedAttachmentsLowerIds = delAtt
        deletedModelsLowerIds = delModel
        deletedMCPLowerIds = delMCP
        deletedTemplatesLowerIds = delTpl
        deletedOriginalIdsByTableAndLowerId = origByTable

        // Track every item touched by `delta` (including older messages/attachments/deletions) so a prior offline
        // `completedConversations[id] = doneMs` never skips merging them (Ato 5824 H3).
        var touchedModels = delModel
        for row in delta.cloudModels {
            touchedModels.insert(DeterministicLegacyID.repairedCloudModelId(row).lowercased())
        }
        touchedModelLowerIds = touchedModels

        var touchedMCP = delMCP
        for row in delta.mcpServers {
            touchedMCP.insert(DeterministicLegacyID.repairedMCPServerId(row).lowercased())
        }
        touchedMCPLowerIds = touchedMCP

        var touchedTemplates = delTpl
        for row in delta.chatTemplates {
            touchedTemplates.insert(row.objectId.lowercased())
            touchedTemplates.insert(DeterministicLegacyID.repairedChatTemplateUUID(row).uuidString.lowercased())
        }
        touchedTemplateLowerIds = touchedTemplates

        var touchedConvs = delConv
        touchedConvs.formUnion(convMap.keys)
        touchedConvs.formUnion(msgByConv.keys)
        var touchedMsgLowerIds = delMsg
        for att in delta.attachments {
            touchedMsgLowerIds.insert(att.messageId.lowercased())
        }
        if !delAtt.isEmpty {
            touchedMsgLowerIds.formUnion(reader.legacyMessageLowerIds(forAttachmentLowerIds: delAtt))
            for att in delta.attachments where delAtt.contains(att.objectId.lowercased()) {
                touchedMsgLowerIds.insert(att.messageId.lowercased())
            }
        }
        if !touchedMsgLowerIds.isEmpty {
            for pulled in delta.messages where touchedMsgLowerIds.contains(pulled.row.objectId.lowercased()) {
                touchedConvs.insert(pulled.conversationId.lowercased())
            }
            touchedConvs.formUnion(reader.legacyConversationLowerIds(forMessageLowerIds: touchedMsgLowerIds))
        }
        touchedConversationLowerIds = touchedConvs
    }

    public func isCloudModelTouchedByPull(_ id: String) -> Bool {
        touchedModelLowerIds.contains(id.lowercased())
    }

    public func isMCPServerTouchedByPull(_ id: String) -> Bool {
        touchedMCPLowerIds.contains(id.lowercased())
    }

    public func isChatTemplateTouchedByPull(_ id: String) -> Bool {
        touchedTemplateLowerIds.contains(id.lowercased())
    }

    public func isConversationTouchedByPull(_ id: String) -> Bool {
        touchedConversationLowerIds.contains(id.lowercased())
    }

    /// Failure keys in `state` of items the pulled delta adds, changes, or deletes, and that failed or are not downloaded.
    func keysTouchedByPull(leftIn state: MigrationState) -> Set<String> {
        let touched: [(MigrationItemKind, Set<String>)] = [
            (.conversation, touchedConversationLowerIds), (.model, touchedModelLowerIds), (.mcp, touchedMCPLowerIds), (.template, touchedTemplateLowerIds),
        ]
        let keys = Set(touched.flatMap { kind, ids in ids.map { MigrationState.failureKey(kind: kind, id: $0) } })
        return keys.filter { state.failedItems[$0] != nil || state.itemsNotDownloaded?.contains($0) == true }
    }

    /// Number of conversations the pulled delta adds, changes, or deletes.
    public var touchedConversationCount: Int {
        touchedConversationLowerIds.count
    }

    public func mergedCloudModels() throws -> [LegacyCloudModelRow] {
        var byLowerId: [String: LegacyCloudModelRow] = [:]
        for var row in try reader.legacyAllCloudModels() {
            row.objectId = DeterministicLegacyID.repairedCloudModelId(row)
            let key = row.objectId.lowercased()
            byLowerId[key] = row
        }
        for var remote in delta.cloudModels {
            remote.objectId = DeterministicLegacyID.repairedCloudModelId(remote)
            let key = remote.objectId.lowercased()
            if let existing = byLowerId[key], existing.modifiedMs > remote.modifiedMs { continue }
            byLowerId[key] = remote
        }
        for lower in deletedModelsLowerIds {
            if var existing = byLowerId[lower] {
                existing.removed = true
                existing.modified = Date(millisecondsSince1970: max(existing.modifiedMs + 1, 1))
                byLowerId[lower] = existing
            } else if let original = deletedOriginalIdsByTableAndLowerId[CloudModel.tableName]?[lower] {
                byLowerId[lower] = LegacyCloudModelRow(
                    objectId: original,
                    creation: Date(timeIntervalSince1970: 0),
                    modified: Date(millisecondsSince1970: 1),
                    removed: true,
                )
            }
        }
        return byLowerId.values.sorted { $0.objectId.lowercased() < $1.objectId.lowercased() }
    }

    public func mergedMCPServers() throws -> [LegacyMCPServerRow] {
        var byLowerId: [String: LegacyMCPServerRow] = [:]
        for var row in try reader.legacyAllMCPServers() {
            row.objectId = DeterministicLegacyID.repairedMCPServerId(row)
            let key = row.objectId.lowercased()
            byLowerId[key] = row
        }
        for var remote in delta.mcpServers {
            remote.objectId = DeterministicLegacyID.repairedMCPServerId(remote)
            let key = remote.objectId.lowercased()
            if let existing = byLowerId[key], existing.modifiedMs > remote.modifiedMs { continue }
            byLowerId[key] = remote
        }
        for lower in deletedMCPLowerIds {
            if var existing = byLowerId[lower] {
                existing.removed = true
                existing.modified = Date(millisecondsSince1970: max(existing.modifiedMs + 1, 1))
                byLowerId[lower] = existing
            } else if let original = deletedOriginalIdsByTableAndLowerId[ModelContextServer.tableName]?[lower] {
                byLowerId[lower] = LegacyMCPServerRow(
                    objectId: original,
                    removed: true,
                    creation: Date(timeIntervalSince1970: 0),
                    modified: Date(millisecondsSince1970: 1),
                )
            }
        }
        return byLowerId.values.sorted { $0.objectId.lowercased() < $1.objectId.lowercased() }
    }

    public func mergedChatTemplates() throws -> [LegacyChatTemplateRow] {
        var byLowerId: [String: LegacyChatTemplateRow] = [:]
        for var row in try reader.legacyAllChatTemplates() {
            let repairedUUID = DeterministicLegacyID.repairedChatTemplateUUID(row)
            row.objectId = repairedUUID.uuidString
            let key = row.objectId.lowercased()
            byLowerId[key] = row
        }
        for var remote in delta.chatTemplates {
            let repairedUUID = DeterministicLegacyID.repairedChatTemplateUUID(remote)
            remote.objectId = repairedUUID.uuidString
            let key = remote.objectId.lowercased()
            if let existing = byLowerId[key], existing.modifiedMs > remote.modifiedMs { continue }
            byLowerId[key] = remote
        }
        for lower in deletedTemplatesLowerIds {
            if var existing = byLowerId[lower] {
                existing.removed = true
                existing.modified = Date(millisecondsSince1970: max(existing.modifiedMs + 1, 1))
                byLowerId[lower] = existing
            } else if let original = deletedOriginalIdsByTableAndLowerId[ChatTemplateRecord.tableName]?[lower] {
                let uuid = UUID(uuidString: original)
                    ?? DeterministicLegacyID.repairedChatTemplateUUID(LegacyChatTemplateRow(objectId: original))
                byLowerId[lower] = LegacyChatTemplateRow(
                    objectId: uuid.uuidString,
                    creation: Date(timeIntervalSince1970: 0),
                    modified: Date(millisecondsSince1970: 1),
                    removed: true,
                )
            }
        }
        return byLowerId.values.sorted { $0.objectId.lowercased() < $1.objectId.lowercased() }
    }

    /// The lowercased ids of the conversations in `Objects.db` that were not deleted in 5.x.
    func deviceConversationIds() throws -> Set<String> {
        try Set(reader.legacyAllConversationSummaries().filter { !$0.removed && !$0.objectId.isEmpty }.map { $0.objectId.lowercased() })
    }

    /// Conversation summaries ordered newest-to-oldest (`creation` descending, then `objectId` ascending).
    public func orderedConversationSummaries() throws -> [LegacyConversationSummary] {
        var byLowerId: [String: LegacyConversationSummary] = [:]
        for summary in try reader.legacyAllConversationSummaries() {
            guard !summary.objectId.isEmpty else { continue }
            byLowerId[summary.objectId.lowercased()] = summary
        }
        for (lower, remote) in remoteConversationsByLowerId {
            if let existing = byLowerId[lower], existing.modified > remote.modified { continue }
            byLowerId[lower] = LegacyConversationSummary(
                objectId: remote.objectId,
                title: remote.title,
                creation: remote.creation,
                modified: remote.modified,
                removed: remote.removed,
            )
        }
        for lower in deletedConversationsLowerIds {
            if var existing = byLowerId[lower] {
                existing.removed = true
                existing.modified = Date(millisecondsSince1970: max(ConversationTimestamp.milliseconds(of: existing.modified) + 1, 1))
                byLowerId[lower] = existing
            } else if let original = deletedOriginalIdsByTableAndLowerId[Conversation.tableName]?[lower] {
                byLowerId[lower] = LegacyConversationSummary(
                    objectId: original,
                    title: "",
                    creation: Date(timeIntervalSince1970: 0),
                    modified: Date(millisecondsSince1970: 1),
                    removed: true,
                )
            }
        }
        return byLowerId.values.sorted { lhs, rhs in
            if lhs.creation != rhs.creation { return lhs.creation > rhs.creation }
            return lhs.objectId.lowercased() < rhs.objectId.lowercased()
        }
    }

    /// Reads one conversation snapshot strictly read-only from `Objects.db` and overlays any pulled CloudKit delta.
    /// `onlyDates`: as `legacyConversationDates`, for `wentOn`.
    public func conversationSnapshot(for conversationId: String, onlyDates: Bool = false) throws -> LegacyConversationSnapshot? {
        let lower = conversationId.lowercased()
        let localSnapshot = try onlyDates
            ? reader.legacyConversationDates(identifier: conversationId) : reader.legacyConversationSnapshot(identifier: conversationId)
        let remoteConv = remoteConversationsByLowerId[lower]
        let isRemotelyDeleted = deletedConversationsLowerIds.contains(lower)

        var mergedConv: LegacyConversationRow
        if let local = localSnapshot?.conversation, let remote = remoteConv {
            mergedConv = remote.modified > local.modified ? remote : local
        } else if let local = localSnapshot?.conversation {
            mergedConv = local
        } else if let remote = remoteConv {
            mergedConv = remote
        } else if isRemotelyDeleted {
            let originalId = deletedOriginalIdsByTableAndLowerId[Conversation.tableName]?[lower] ?? conversationId
            mergedConv = LegacyConversationRow(
                objectId: originalId,
                title: "",
                creation: Date(timeIntervalSince1970: 0),
                removed: true,
                modified: Date(millisecondsSince1970: 1),
            )
        } else {
            return nil
        }

        // Merge messages by lowercased objectId (higher modified wins; remote deletion sets removed = true).
        var messagesByLowerId: [String: LegacyMessageRow] = [:]
        for message in localSnapshot?.messages ?? [] {
            messagesByLowerId[message.objectId.lowercased()] = message
        }
        for remote in remoteMessagesByConvLowerId[lower] ?? [] {
            let msgKey = remote.objectId.lowercased()
            if let existing = messagesByLowerId[msgKey], existing.modified > remote.modified { continue }
            messagesByLowerId[msgKey] = remote
        }
        for msgKey in Array(messagesByLowerId.keys) where deletedMessagesLowerIds.contains(msgKey) {
            if var existing = messagesByLowerId[msgKey] {
                existing.removed = true
                let nextMs = max(ConversationTimestamp.milliseconds(of: existing.modified) + 1, 1)
                existing.modified = Date(millisecondsSince1970: nextMs)
                messagesByLowerId[msgKey] = existing
            }
        }
        let mergedMessages = Array(messagesByLowerId.values)

        // Merge attachments for all merged messages.
        var attachmentsByLowerId: [String: LegacyAttachmentRow] = [:]
        for att in localSnapshot?.attachments ?? [] {
            attachmentsByLowerId[att.objectId.lowercased()] = att
        }
        let messageLowerIds = Set(messagesByLowerId.keys)
        for msgKey in messageLowerIds where !onlyDates {
            for remote in remoteAttachmentsByMessageLowerId[msgKey] ?? [] {
                let attKey = remote.objectId.lowercased()
                if let existing = attachmentsByLowerId[attKey], existing.modified > remote.modified { continue }
                attachmentsByLowerId[attKey] = try delta.complete(remote)
            }
        }
        for attKey in Array(attachmentsByLowerId.keys) where deletedAttachmentsLowerIds.contains(attKey) {
            if var existing = attachmentsByLowerId[attKey] {
                existing.removed = true
                let nextMs = max(ConversationTimestamp.milliseconds(of: existing.modified) + 1, 1)
                existing.modified = Date(millisecondsSince1970: nextMs)
                attachmentsByLowerId[attKey] = existing
            }
        }
        let mergedAttachments = Array(attachmentsByLowerId.values)

        if isRemotelyDeleted {
            var maxMs = ConversationTimestamp.milliseconds(of: mergedConv.modified)
            for msg in mergedMessages {
                maxMs = max(maxMs, ConversationTimestamp.milliseconds(of: msg.modified))
            }
            for att in mergedAttachments {
                maxMs = max(maxMs, ConversationTimestamp.milliseconds(of: att.modified))
            }
            mergedConv.removed = true
            // This becomes the time of the marker: right after the newest row known here, for want of the time of the delete.
            mergedConv.modified = Date(millisecondsSince1970: max(maxMs + 1, 1))
        }

        return LegacyConversationSnapshot(
            conversation: mergedConv,
            messages: mergedMessages,
            attachments: mergedAttachments,
        )
    }

    /// Computes max source modification timestamp across conversation, all messages, and all attachments.
    public static func maxModifiedMs(of snapshot: LegacyConversationSnapshot) -> Int64 {
        var maxMs = ConversationTimestamp.milliseconds(of: snapshot.conversation.modified)
        for msg in snapshot.messages {
            maxMs = max(maxMs, ConversationTimestamp.milliseconds(of: msg.modified))
        }
        for att in snapshot.attachments {
            maxMs = max(maxMs, ConversationTimestamp.milliseconds(of: att.modified))
        }
        return maxMs
    }

    /// September 2001: no conversation was deleted before. A device without any rows of a conversation that the old iCloud history says
    /// was deleted writes a marker with a time right after 1970 (`conversationSnapshot`), for want of any other.
    static let earliestDeleteMs: Int64 = 1_000_000_000_000

    /// Whether the person went on in 5.x with a conversation after it was deleted at `deletedAt`: a message was made since. When one
    /// was changed does not say so: 5.x writes to messages by itself, for example when it opens a chat with a tool call that was
    /// interrupted. Rows as of `comparedMs` were looked at before. A message from later than now, or than the last write to the old
    /// database, has the date of a wrong clock, and does not bring the conversation back once that day has come. A marker from before
    /// `earliestDeleteMs` does not say when the conversation was deleted.
    func wentOn(_ snapshot: LegacyConversationSnapshot, after deletedAt: Int64, comparedMs: Int64?) -> Bool {
        guard deletedAt >= Self.earliestDeleteMs, deletedAt != .max, !snapshot.conversation.removed else { return false }
        let nowMs = ConversationTimestamp.milliseconds(of: Date())
        let latestMs = self.latestMs(of: snapshot.conversation.objectId)
        let seenMs = comparedMs.flatMap { $0 <= nowMs ? $0 : nil } ?? .min
        return snapshot.messages.contains { message in
            let madeMs = ConversationTimestamp.milliseconds(of: message.creation)
            return !message.removed && madeMs > deletedAt && madeMs <= latestMs && ConversationTimestamp.milliseconds(of: message.modified) > seenMs
        }
    }

    /// Now, or the last write to the old database when the conversation is only from there.
    private func latestMs(of conversationId: String) -> Int64 {
        let nowMs = ConversationTimestamp.milliseconds(of: Date())
        guard !isConversationTouchedByPull(conversationId), let written = OldDatabaseFingerprint(databaseAt: reader.databaseLocation)?.writtenMs
        else { return nowMs }
        return min(nowMs, written)
    }

    /// When 5.x deleted the conversation with this row: it sets `modified` then. Nil when that is not known, as when only the old
    /// iCloud history says so, and for the date of a wrong clock, as in `wentOn`.
    func deletedMs(_ id: String, isRemoved: Bool, modified: Date) -> Int64? {
        let ms = ConversationTimestamp.milliseconds(of: modified)
        guard isRemoved, !deletedConversationsLowerIds.contains(id.lowercased()), ms >= Self.earliestDeleteMs, ms <= latestMs(of: id) else { return nil }
        return ms
    }

    public func modelLookup() throws -> LegacyConversationConverter.ModelLookup {
        let baseLookup = try reader.legacyModelLookup(localModels: localModels)
        var remoteTable: [String: LegacyModelInfo] = [:]
        var remoteLowerTable: [String: LegacyModelInfo] = [:]
        for row in delta.cloudModels {
            let id = DeterministicLegacyID.repairedCloudModelId(row)
            let host = URL(string: row.endpoint)?.host ?? ""
            let api = row.response_format == .responses ? "openai-responses" : "openai-completions"
            let info = LegacyModelInfo(model: row.model_identifier, provider: host, api: api)
            remoteTable[id] = info
            remoteLowerTable[id.lowercased()] = info
        }
        return { id in
            remoteTable[id] ?? remoteLowerTable[id.lowercased()] ?? baseLookup(id)
        }
    }
}

// MARK: - Migration Orchestrator

/// Full FlowDown 5.x -> 6.0 data-area migration orchestrator (step 3, commit 7; mapping sections 1, 2.1-2.7, 2.13, 5, 8;
/// Ato review question 1 item 3 & question 4 items 1-5; Ato 5817 reminders 1-5).
///
/// - Strictly read-only on `Documents/Objects.db`: NEVER writes a single byte to `Objects.db` or `UploadQueue`.
/// - Phase 1 (small files: `Models/`, `MCP/`, `Templates/` + `SecretStore` + `LocalSecretFailures`) runs BEFORE Phase 2
///   and fires `onPhase1Completed` before Phase 2 starts.
/// - Phase 2 migrates conversations newest-to-oldest off-main on each conversation's serial `DataAreaQueue.conversation(id)`.
/// - Checks cancellation, `currentAreaIdentity() != startedAreaIdentity`, and `area.access.isReadOnly` on EVERY item.
/// - Verifies every written small file, Keychain secret (when no `LocalSecretFailures` entry), deletion marker, and
///   conversation package (header, record count, text/content, and exact attachment bytes) BEFORE recording completion
///   in `Local/migration.json`.
/// - Caps automatic retries at `maxAutoRetryAttempts` (3) across launches; manual retry passes `includeExhaustedRetries: true`.
public final class DataAreaMigrationOrchestrator: @unchecked Sendable {
    public static let defaultMaxAutoRetryAttempts = 3

    public struct Configuration: Sendable {
        /// Inactivity timeout for the read-only legacy CloudKit pull: the pull gives up only after this many seconds
        /// without progress from iCloud (see `LegacyPullTimeoutPolicy`), never in the middle of a large transfer.
        public var legacyPullTimeout: TimeInterval
        public var flushItemThreshold: Int
        public var flushInterval: TimeInterval
        public var maxAutoRetryAttempts: Int
        public var includeExhaustedRetries: Bool
        public var forceLegacyCloudPull: Bool
        /// Skip CloudKit pull completely (used by fast local Phase 1 before revealing conversation list).
        public var skipLegacyCloudPull: Bool
        /// Skip re-running Phase 1 small files when Phase 1 already ran in the same launch and the CloudKit pull
        /// brought no small-file changes (prevents burning 2 automatic retry attempts in a single launch; Ato 5824 M1).
        public var skipSmallFilesWhenNoPullChanges: Bool
        /// Makes conversations again that were moved before and whose packages are gone since, without a deletion marker. Only
        /// for a migration the person asked for: they may have deleted them in Files.
        public var restoresLostConversations: Bool
        /// Of those only what failed: the others were looked for already, and what is gone now was deleted since.
        public var restoresOnlyFailed: Bool
        /// Ends the run when the pull is deferred: an earlier one did everything else.
        public var endsWhenPullIsDeferred: Bool
        /// Goes only through the conversations the pull adds or changes: an earlier run went through all of this device. Has
        /// no effect when that is not so, or when the old database was written to since.
        public var onlyPulledConversations: Bool
        /// The failures (`MigrationState.failureKey`) of that earlier run: what fails again is still the same attempt.
        public var failuresBefore: Set<String>
        /// Fills conversations again that were moved before and whose packages are here but cannot be read. For the run before
        /// the old data is deleted. One that is gone stays gone.
        public var repairsDamagedConversations: Bool
        /// `LegacyPullRequest.countsIncompleteAttempt`.
        public var countsIncompletePullAttempt: Bool
        /// `LegacyPullRequest.erasedAccounts`.
        public var erasedPullAccounts: Set<String> = []

        public init(
            legacyPullTimeout: TimeInterval = 60,
            flushItemThreshold: Int = 20,
            flushInterval: TimeInterval = 2.0,
            maxAutoRetryAttempts: Int = DataAreaMigrationOrchestrator.defaultMaxAutoRetryAttempts,
            includeExhaustedRetries: Bool = false,
            forceLegacyCloudPull: Bool = false,
            skipLegacyCloudPull: Bool = false,
            skipSmallFilesWhenNoPullChanges: Bool = false,
            restoresLostConversations: Bool = false,
            restoresOnlyFailed: Bool = false,
            endsWhenPullIsDeferred: Bool = false,
            onlyPulledConversations: Bool = false,
            failuresBefore: Set<String> = [],
            repairsDamagedConversations: Bool = false,
            countsIncompletePullAttempt: Bool = true,
        ) {
            self.legacyPullTimeout = legacyPullTimeout
            self.flushItemThreshold = flushItemThreshold
            self.flushInterval = flushInterval
            self.maxAutoRetryAttempts = maxAutoRetryAttempts
            self.includeExhaustedRetries = includeExhaustedRetries
            self.forceLegacyCloudPull = forceLegacyCloudPull
            self.skipLegacyCloudPull = skipLegacyCloudPull
            self.skipSmallFilesWhenNoPullChanges = skipSmallFilesWhenNoPullChanges
            self.restoresLostConversations = restoresLostConversations
            self.restoresOnlyFailed = restoresOnlyFailed
            self.endsWhenPullIsDeferred = endsWhenPullIsDeferred
            self.onlyPulledConversations = onlyPulledConversations
            self.failuresBefore = failuresBefore
            self.repairsDamagedConversations = repairsDamagedConversations
            self.countsIncompletePullAttempt = countsIncompletePullAttempt
        }

        fileprivate func restores(_ lowerId: String, state: MigrationState) -> Bool {
            restoresLostConversations
                && (!restoresOnlyFailed || state.failedItems[MigrationState.failureKey(kind: .conversation, id: lowerId)] != nil)
        }
    }

    public let legacyReader: any LegacyDatabaseReading
    public let area: any DataArea
    public let migrationStateURL: URL
    public let secretStore: SecretStore
    public let localModels: [String: String]
    public let cloudPuller: (any LegacyCloudKitPulling)?
    public let reconciler: ConversationIndexReconciler?
    public let currentAreaIdentity: @Sendable () -> String
    public let onPhase1Completed: (@Sendable (MigrationState) async -> Void)?
    public let onProgress: (@Sendable (MigrationProgress) -> Void)?
    public let onConversationMigrated: (@Sendable (String, URL?) -> Void)?
    /// Called once per run when the legacy CloudKit pull ends, BEFORE conversations are migrated, so the UI can keep
    /// the conversation step pending until the pull is over (models/templates/tools -> legacy iCloud -> conversations).
    public let onLegacyPullEnded: (@Sendable (LegacyPullEndOutcome) -> Void)?
    /// Called once a run with `restoresLostConversations` went through all of them and could tell which are gone.
    public let onLookedForLostConversations: (@Sendable () async -> Void)?
    /// Called before the next conversation, with the time the last one took. Not after one there was nothing to do for.
    public let betweenConversations: (@Sendable (Duration) async -> Void)?
    /// Injectable fault hook invoked before item `index` (0-based across models, MCP, templates, conversations).
    /// Throwing simulates a process crash/abort: checkpoint flushes immediately without marking the item failed, and the error rethrows.
    public let beforeItem: (@Sendable (MigrationItemKey, Int) throws -> Void)?
    /// Optional injectable item-level error hook (simulates a corrupt/unreadable single item that increments `failedItems` without aborting the loop).
    public let itemFailureHook: (@Sendable (MigrationItemKey) throws -> Void)?
    /// The short ids of the packages that only iCloud has, with nothing of them on the disk; nil when that is not known.
    private let shortIdsNotDownloaded: @Sendable () -> Set<String>?

    public init(
        legacyReader: any LegacyDatabaseReading,
        area: any DataArea,
        migrationStateURL: URL? = nil,
        secretStore: SecretStore = .shared,
        localModels: [String: String] = [:],
        cloudPuller: (any LegacyCloudKitPulling)? = nil,
        reconciler: ConversationIndexReconciler? = nil,
        currentAreaIdentity: (@Sendable () -> String)? = nil,
        onPhase1Completed: (@Sendable (MigrationState) async -> Void)? = nil,
        onProgress: (@Sendable (MigrationProgress) -> Void)? = nil,
        onConversationMigrated: (@Sendable (String, URL?) -> Void)? = nil,
        onLegacyPullEnded: (@Sendable (LegacyPullEndOutcome) -> Void)? = nil,
        onLookedForLostConversations: (@Sendable () async -> Void)? = nil,
        betweenConversations: (@Sendable (Duration) async -> Void)? = nil,
        beforeItem: (@Sendable (MigrationItemKey, Int) throws -> Void)? = nil,
        itemFailureHook: (@Sendable (MigrationItemKey) throws -> Void)? = nil,
        shortIdsNotDownloaded: @escaping @Sendable () -> Set<String>? = { [] },
    ) {
        self.shortIdsNotDownloaded = shortIdsNotDownloaded
        self.legacyReader = legacyReader
        self.area = area
        self.migrationStateURL = migrationStateURL ?? MigrationStateStore.fileURL(for: area)
        self.secretStore = secretStore
        self.localModels = localModels
        self.cloudPuller = cloudPuller
        self.reconciler = reconciler
        let defaultIdentity = area.identity
        self.currentAreaIdentity = currentAreaIdentity ?? { defaultIdentity }
        self.onPhase1Completed = onPhase1Completed
        self.onProgress = onProgress
        self.onConversationMigrated = onConversationMigrated
        self.onLegacyPullEnded = onLegacyPullEnded
        self.onLookedForLostConversations = onLookedForLostConversations
        self.betweenConversations = betweenConversations
        self.beforeItem = beforeItem
        self.itemFailureHook = itemFailureHook
    }

    // MARK: Full Run (CloudKit Pull + Phase 1 Small Files + Phase 2 Conversations)

    @discardableResult
    public func run(configuration: Configuration = .init()) async throws -> MigrationRunResult {
        try await execute(configuration: configuration, runPhase2: true)
    }

    /// Runs Phase 1 (local small files only, no CloudKit wait) so models, MCP servers, templates, and Keychain secrets
    /// are ready BEFORE revealing the conversation list (Ato question 4 item 1).
    @discardableResult
    public func runPhase1SmallFilesOnly(configuration: Configuration = .init()) async throws -> MigrationRunResult {
        var phase1Config = configuration
        phase1Config.skipLegacyCloudPull = true
        return try await execute(configuration: phase1Config, runPhase2: false)
    }

    private func execute(configuration: Configuration, runPhase2: Bool) async throws -> MigrationRunResult {
        let startedAreaIdentity = area.identity
        var result = MigrationRunResult()
        var state = MigrationStateStore.read(from: migrationStateURL)
        let writer = MigrationCheckpointWriter(
            url: migrationStateURL,
            itemThreshold: configuration.flushItemThreshold,
            flushInterval: configuration.flushInterval,
        )

        func checkStopReason() -> MigrationStopReason? {
            if Task.isCancelled { return .cancelled }
            if currentAreaIdentity() != startedAreaIdentity { return .rootChanged }
            if area.access.isReadOnly { return .readOnly }
            return nil
        }

        if let reason = checkStopReason() {
            result.stoppedEarly = true
            result.stoppedReason = reason
            result.state = state
            onProgress?(MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: state.failedItems.count))
            return result
        }

        state.prepareForAreaIdentity(startedAreaIdentity)
        let fingerprint = OldDatabaseFingerprint(databaseAt: legacyReader.databaseLocation)

        // Step 1: Optional read-only CloudKit pull (never writes to Objects.db, never uploads, never mutates SyncEngine state).
        let stageFolder = LegacyPullStage.folder(besideStateFile: migrationStateURL)
        var pulledDelta = LegacyPullDelta()
        var cloudPullCompletedThisRun = false
        var legacyPullMerged = false
        if !configuration.skipLegacyCloudPull, let cloudPuller {
            // Once the history was read and merged, only the person reruns the pull (`forceLegacyCloudPull`), even when
            // such a rerun was deferred. The same goes for a pull held up only by items without automatic retries left.
            // A pull that already staged batches and still has retriable (or cleared) blocked items continues from the
            // stage so those items can finish merging without re-reading iCloud.
            let hasBlockedItems = state.legacyPullBlockedItems?.isEmpty == false
            let waitsForPerson = !configuration.includeExhaustedRetries
                && state.isLegacyPullWaitingForPerson(maxAutoRetryAttempts: configuration.maxAutoRetryAttempts)
            let retriesBlockedItems = hasBlockedItems && !waitsForPerson
            if configuration.forceLegacyCloudPull || retriesBlockedItems || (!state.legacyPullCompletedOnce && !waitsForPerson) {
                // The pull ends for the UI as soon as nothing is read from iCloud any more: decoding and merging what it
                // brought report as the step that follows.
                let nextPhase: MigrationProgress.Phase =
                    configuration.skipSmallFilesWhenNoPullChanges && state.smallFilesCompleted ? .conversations : .smallFiles
                let failedCount = state.failedItems.count
                let onProgress = self.onProgress
                let recordsRead = OSAllocatedUnfairLock(initialState: 0)
                let onFetching: @Sendable (Bool) -> Void = { fetching in
                    onProgress?(MigrationProgress(
                        phase: fetching ? .pullingLegacyCloud : nextPhase,
                        completed: fetching ? recordsRead.withLock { $0 > 0 ? $0 : LegacyPullStage.savedRecords(at: stageFolder) } : 0,
                        failedCount: failedCount,
                    ))
                }
                // Recorded before reading so that a pull killed half-way is due on the next launch.
                if !state.legacyPullCompletedOnce {
                    state.pendingLegacyCloudPull = true
                    _ = try? writer.flushNow(state: state)
                }
                var request = LegacyPullRequest(
                    sinceChangeToken: configuration.forceLegacyCloudPull ? nil : state.legacyPullChangeToken,
                    force: configuration.forceLegacyCloudPull,
                    timeout: configuration.legacyPullTimeout,
                    stageFolder: stageFolder,
                    completedAccounts: retriesBlockedItems ? [] : state.completedLegacyPullAccounts,
                    onFetching: onFetching,
                    onRecordsRead: { count in
                        recordsRead.withLock { $0 = count }
                        onFetching(true)
                    },
                    countsIncompleteAttempt: configuration.countsIncompletePullAttempt,
                )
                request.erasedAccounts = configuration.erasedPullAccounts
                let pullResult = await cloudPuller.pull(request)
                // Also when nothing was read: a rerun shows the pull as running from the moment it is tapped.
                onFetching(false)
                if let reason = checkStopReason() {
                    result.stoppedEarly = true
                    result.stoppedReason = reason
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    onProgress?(MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: state.failedItems.count))
                    return result
                }
                switch pullResult {
                case let .completed(delta):
                    pulledDelta = delta
                    cloudPullCompletedThisRun = true
                    result.legacyPullCompleted = true
                    result.legacyPullHadSmallFileChanges = delta.hasSmallFileChanges
                case let .alreadyCompleted(account):
                    let atMs = state.legacyPullCompletions?["account:\(account)"] ?? ConversationTimestamp.milliseconds(of: Date())
                    state.completeLegacyPull(account: account, atMs: atMs)
                    Logger.syncEngine.infoFile(state.legacyPullSkippedLogLine)
                    state = (try? writer.flushNow(state: state)) ?? state
                case .skipped:
                    state.pendingLegacyCloudPull = false
                case .deferred:
                    Logger.database.infoFile("[Migration] legacy CloudKit pull deferred; continuing with local Objects.db")
                    state.pendingLegacyCloudPull = true
                    result.legacyPullDeferred = true
                    _ = try? writer.flushNow(state: state)
                }
            } else if waitsForPerson {
                Logger.syncEngine.infoFile(
                    "[MigrationPull] skipped: \(state.legacyPullBlockedItems?.count ?? 0) pulled item(s) failed every automatic retry; saved batches are kept for Try Again or Migrate Data",
                )
            } else if state.legacyPullCompletedOnce {
                Logger.syncEngine.infoFile(state.legacyPullSkippedLogLine)
            }
        }

        let source = LegacyMigrationSource(reader: legacyReader, delta: pulledDelta, localModels: localModels)
        if result.legacyPullCompleted {
            Logger.database.infoFile(
                "[Migration] legacy CloudKit pull finished: \(source.touchedConversationCount) conversation(s) added, changed, or deleted; migrating them now",
            )
            onLegacyPullEnded?(.completed(touchedConversations: source.touchedConversationCount))
        } else if result.legacyPullDeferred {
            onLegacyPullEnded?(.deferred)
        } else if !configuration.skipLegacyCloudPull, cloudPuller != nil {
            onLegacyPullEnded?(.skipped)
        }
        if result.legacyPullDeferred, configuration.endsWhenPullIsDeferred {
            result.state = state
            return result
        }

        // Step 2 (Phase 1): Small files FIRST (`Models/`, `MCP/`, `Templates/` + `SecretStore` + `LocalSecretFailures`).
        var itemIndex = 0
        let readBefore = fingerprint == nil ? nil : oldDatabaseRecord()
        legacyReader.expectHiddenDamage(readBefore?.hiddenDamage)
        // The first query reads the whole database file, which is for nothing when nothing in it is new. Only a run that found
        // nothing in the old iCloud history either, and that the person did not ask for.
        let mayLeaveUnread = fingerprint != nil && pulledDelta.isEmpty && !configuration.forceLegacyCloudPull
            && !configuration.includeExhaustedRetries && !state.hasDeviceItemsNotDownloaded
        let leavesSmallFilesUnread = mayLeaveUnread && state.smallFilesCompleted && readBefore?.readSmallFiles == fingerprint
            && !state.hasRetriableSmallFileFailures(maxAutoRetryAttempts: configuration.maxAutoRetryAttempts)
            && LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty
        let onlyPulled = configuration.onlyPulledConversations && state.conversationsCompleted && readBefore?.readConversations == fingerprint
        let leavesConversationsUnread = onlyPulled && pulledDelta.isEmpty
            || mayLeaveUnread && state.conversationsCompleted && readBefore?.readConversations == fingerprint
            && !state.failedItems.values.contains { $0.kind == .conversation && $0.attempts < configuration.maxAutoRetryAttempts }
        let shouldRunSmallFiles = !leavesSmallFilesUnread
            && (!(configuration.skipSmallFilesWhenNoPullChanges && !result.legacyPullHadSmallFileChanges && state.smallFilesCompleted)
                || readBefore?.readSmallFiles != fingerprint)
        if shouldRunSmallFiles {
            let cloudModels = try source.mergedCloudModels()
            let mcpServers = try source.mergedMCPServers()
            let chatTemplates = try source.mergedChatTemplates()
            let totalSmallFiles = cloudModels.count + mcpServers.count + chatTemplates.count
            var smallCompletedProgress = 0

            onProgress?(MigrationProgress(phase: .smallFiles, completed: 0, total: totalSmallFiles, failedCount: state.failedItems.count))

            for row in cloudModels {
                if let reason = checkStopReason() {
                    result.stoppedEarly = true
                    result.stoppedReason = reason
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    onProgress?(MigrationProgress(phase: .stopped, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
                    return result
                }
                let key = MigrationItemKey(kind: .model, id: row.objectId)
                do {
                    try beforeItem?(key, itemIndex)
                } catch {
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    throw error
                }
                itemIndex += 1

                let outcome = try await migrateCloudModel(
                    row,
                    touchedByPull: source.isCloudModelTouchedByPull(row.objectId),
                    state: &state,
                    writer: writer,
                    configuration: configuration,
                    startedAreaIdentity: startedAreaIdentity,
                )
                state.note(isNotDownloaded: outcome.isNotDownloaded, for: key)
                switch outcome {
                case .migrated: result.smallFilesMigrated += 1
                case .skipped: result.smallFilesSkipped += 1
                case .deferredNotDownloaded: result.smallFilesDeferredNotDownloaded += 1
                case .failed: result.smallFilesFailed += 1
                case .unreadable, .notReadNow: break
                case let .stopped(reason):
                    result.stoppedEarly = true
                    result.stoppedReason = reason
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    onProgress?(MigrationProgress(phase: .stopped, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
                    return result
                }
                smallCompletedProgress += 1
                onProgress?(MigrationProgress(phase: .smallFiles, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
            }

            for row in mcpServers {
                if let reason = checkStopReason() {
                    result.stoppedEarly = true
                    result.stoppedReason = reason
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    onProgress?(MigrationProgress(phase: .stopped, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
                    return result
                }
                let key = MigrationItemKey(kind: .mcp, id: row.objectId)
                do {
                    try beforeItem?(key, itemIndex)
                } catch {
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    throw error
                }
                itemIndex += 1

                let outcome = try await migrateMCPServer(
                    row,
                    touchedByPull: source.isMCPServerTouchedByPull(row.objectId),
                    state: &state,
                    writer: writer,
                    configuration: configuration,
                    startedAreaIdentity: startedAreaIdentity,
                )
                state.note(isNotDownloaded: outcome.isNotDownloaded, for: key)
                switch outcome {
                case .migrated: result.smallFilesMigrated += 1
                case .skipped: result.smallFilesSkipped += 1
                case .deferredNotDownloaded: result.smallFilesDeferredNotDownloaded += 1
                case .failed: result.smallFilesFailed += 1
                case .unreadable, .notReadNow: break
                case let .stopped(reason):
                    result.stoppedEarly = true
                    result.stoppedReason = reason
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    onProgress?(MigrationProgress(phase: .stopped, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
                    return result
                }
                smallCompletedProgress += 1
                onProgress?(MigrationProgress(phase: .smallFiles, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
            }

            for row in chatTemplates {
                if let reason = checkStopReason() {
                    result.stoppedEarly = true
                    result.stoppedReason = reason
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    onProgress?(MigrationProgress(phase: .stopped, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
                    return result
                }
                let key = MigrationItemKey(kind: .template, id: row.objectId)
                do {
                    try beforeItem?(key, itemIndex)
                } catch {
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    throw error
                }
                itemIndex += 1

                let outcome = try await migrateChatTemplate(
                    row,
                    touchedByPull: source.isChatTemplateTouchedByPull(row.objectId),
                    state: &state,
                    writer: writer,
                    configuration: configuration,
                    startedAreaIdentity: startedAreaIdentity,
                )
                state.note(isNotDownloaded: outcome.isNotDownloaded, for: key)
                switch outcome {
                case .migrated: result.smallFilesMigrated += 1
                case .skipped: result.smallFilesSkipped += 1
                case .deferredNotDownloaded: result.smallFilesDeferredNotDownloaded += 1
                case .failed: result.smallFilesFailed += 1
                case .unreadable, .notReadNow: break
                case let .stopped(reason):
                    result.stoppedEarly = true
                    result.stoppedReason = reason
                    result.state = (try? writer.flushNow(state: state)) ?? state
                    onProgress?(MigrationProgress(phase: .stopped, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
                    return result
                }
                smallCompletedProgress += 1
                onProgress?(MigrationProgress(phase: .smallFiles, completed: smallCompletedProgress, total: totalSmallFiles, failedCount: state.failedItems.count))
            }

            state.forgetNotDownloaded(
                besides: cloudModels.map { .init(kind: .model, id: $0.objectId) } + mcpServers.map { .init(kind: .mcp, id: $0.objectId) }
                    + chatTemplates.map { .init(kind: .template, id: $0.objectId) },
                of: [.model, .mcp, .template],
            )
            if result.smallFilesDeferredNotDownloaded == 0 {
                state.smallFilesCompleted = true
            }
            state = try writer.flushNow(state: state)
            if result.smallFilesDeferredNotDownloaded == 0 {
                noteOldDatabase(fingerprint) { $0.readSmallFiles = fingerprint }
            }
            await onPhase1Completed?(state)
        }

        guard runPhase2 else {
            result.state = state
            return result
        }

        // Step 3 (Phase 2): Conversations newest-to-oldest in background, off main thread.
        if state.hasDeletionsToCompare(inArea: startedAreaIdentity), legacyReader.hasLegacyDatabase {
            state = try writer.flushNow(state: state)
            do {
                let movedCount = try await compareDeletions()
                result.conversationsMigrated += movedCount
                // Their markers go with this, and the numbers below look at those.
                if movedCount > 0 { await reconciler?.drain() }
            } catch {
                Logger.database.errorFile("[Migration] deleted conversations cannot be compared with the old database now: \(error.logCode)")
            }
            state = MigrationStateStore.read(from: migrationStateURL)
            if let reason = checkStopReason() {
                result.stoppedEarly = true
                result.stoppedReason = reason
                result.state = state
                onProgress?(MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: state.failedItems.count))
                return result
            }
        }
        let everySummary: [LegacyConversationSummary] = try leavesConversationsUnread ? [] : source.orderedConversationSummaries()
        let summaries = onlyPulled ? everySummary.filter { source.isConversationTouchedByPull($0.objectId) } : everySummary
        let deviceIds = try leavesConversationsUnread ? [] : source.deviceConversationIds()
        var damage = try leavesConversationsUnread ? nil : legacyReader.legacyDamage()
        // What could not be read now, for example on a locked device: it is neither moved nor failed.
        var notReadNow: Error?
        let modelLookup: LegacyConversationConverter.ModelLookup = try leavesConversationsUnread ? { _ in nil } : source.modelLookup()
        // Listed once for the run: the packages it writes itself are at their computed paths.
        let packages = FDConvStore.PackageListing(root: area.conversationsURL)
        // Those with a deletion marker are gone through like the others, but nothing of them is moved: they do not count. But for
        // those 5.x went on with since.
        let (wentOn, comparedMs, laterDeletes, unreadableMarkers) = compareWithMarkers(summaries, source: source, state: state) { checkStopReason() != nil }
        let deleted = Set(comparedMs.keys)
        // The earlier run for this device could not tell what is gone: this one cannot either, and what it reads is kept.
        let onlyInICloud = !configuration.restoresLostConversations ? [] : onlyPulled ? nil : shortIdsNotDownloaded()
        // Nor do those deleted in 5.x, which only leave a marker, nor in a run for what was pulled those it has nothing for: they
        // are gone through again only while something waits for a download, or to retry what failed.
        let countsOnlyPulled = configuration.onlyPulledConversations || cloudPullCompletedThisRun && state.hasGoneThroughDevice
        let uncounted = deleted.union(everySummary.filter {
            $0.removed || countsOnlyPulled && !source.isConversationTouchedByPull($0.objectId)
        }.map { $0.objectId.lowercased() })
        let totalConversations = summaries.count { !uncounted.contains($0.objectId.lowercased()) }
        var processedConversations = 0
        var written = LegacyWrittenConversations(stageFolder: cloudPullCompletedThisRun ? stageFolder : nil)
        defer { written.save() }
        // An interrupted run goes on where it was.
        var alreadyWritten = summaries.filter { summary in
            let lower = summary.objectId.lowercased()
            return state.completedConversations[lower] != nil && !uncounted.contains(lower) && !wentOn.contains(lower)
                && state.conversationsToReadAgain?.contains(lower) != true
                && (!source.isConversationTouchedByPull(summary.objectId) || written.contains(lower))
                && !(configuration.restores(lower, state: state) && isGone(lower, packages: packages, onlyInICloud: onlyInICloud))
        }.count

        if totalConversations > 0 {
            onProgress?(MigrationProgress(
                phase: .conversations,
                completed: alreadyWritten,
                total: totalConversations,
                failedCount: state.failedItems.count,
            ))
        }

        var left = summaries[...]
        var isHiddenDamageNew = false
        // The check does not see everything, for example an index that does not fit its table: until that is found, messages can be
        // missing without an error. What was moved before is read once more, and when this run is stopped the next one goes on with that.
        func lookForHiddenDamage(_ state: inout MigrationState) throws {
            guard !leavesConversationsUnread, let fingerprint, readBefore?.hiddenDamage != fingerprint, !isHiddenDamageNew,
                  legacyReader.hasHiddenDamage else { return }
            isHiddenDamageNew = true
            damage = try legacyReader.legacyDamage()
            // With those that were opened meanwhile, and moved for that.
            state = try writer.flushNow(state: state)
            let again = Set(state.completedConversations.keys).subtracting(deleted), listed = Set(left.map { $0.objectId.lowercased() })
            state.conversationsToReadAgain = again
            state = try writer.flushNow(state: state)
            noteOldDatabase(fingerprint) { ($0.hiddenDamage, $0.readConversations, $0.moved) = (fingerprint, nil, nil) }
            let passed = everySummary.filter { again.contains($0.objectId.lowercased()) && !listed.contains($0.objectId.lowercased()) }
            left += passed
            alreadyWritten = 0
            processedConversations -= passed.count { !uncounted.contains($0.objectId.lowercased()) }
            Logger.database.errorFile("[Migration] the old database is damaged where the check sees nothing: reading \(again.count) conversation(s) once more")
        }
        try lookForHiddenDamage(&state)

        var lastTook: Duration?
        let times = MigrationTimes(isAfterPull: cloudPullCompletedThisRun)
        defer { times.ended() }
        while let summary = left.popFirst() {
            if let took = lastTook {
                lastTook = nil
                let start = ContinuousClock.now
                await betweenConversations?(took)
                times.add(.pause, start.duration(to: .now))
            }
            if let reason = checkStopReason() {
                result.stoppedEarly = true
                result.stoppedReason = reason
                result.state = (try? writer.flushNow(state: state)) ?? state
                onProgress?(MigrationProgress(
                    phase: .stopped,
                    completed: max(processedConversations, alreadyWritten),
                    total: totalConversations,
                    failedCount: state.failedItems.count,
                ))
                return result
            }

            let key = MigrationItemKey(kind: .conversation, id: summary.objectId)
            do {
                try beforeItem?(key, itemIndex)
            } catch {
                result.state = (try? writer.flushNow(state: state)) ?? state
                throw error
            }
            itemIndex += 1

            let lower = summary.objectId.lowercased()
            if deleted.contains(lower) {
                if let deletedMs = laterDeletes[lower] {
                    do {
                        try await moveMarker(of: lower, to: deletedMs)
                    } catch is CancellationError {
                        // The next turn stops the run, or the next run does this.
                        continue
                    } catch {
                        recordFailure(
                            kind: .conversation, id: summary.objectId, title: summary.title, error: error,
                            isOnlyInHistory: false, state: &state, writer: writer, configuration: configuration,
                        )
                        result.conversationsFailed += 1
                        continue
                    }
                }
                // Nothing of it is moved: it is done, also when its old record cannot be read.
                let failKey = MigrationState.failureKey(kind: .conversation, id: lower)
                let modifiedMs = max(ConversationTimestamp.milliseconds(of: summary.modified), comparedMs[lower] ?? .min)
                if state.completedConversations[lower].map({ $0 < modifiedMs }) ?? true || state.failedItems[failKey] != nil {
                    state.completedConversations[lower] = max(state.completedConversations[lower] ?? .min, modifiedMs)
                    state.failedItems.removeValue(forKey: failKey)
                    try writer.markItemChanged(touchedFailureKey: failKey, state: state)
                }
                state.note(isNotDownloaded: false, for: key)
                continue
            }

            let started = ContinuousClock.now
            let isReadAgain = state.conversationsToReadAgain?.contains(lower) == true
            let outcome = try await MigrationTimes.$current.withValue(times) {
                try await migrateConversation(
                    summary: summary,
                    source: source,
                    modelLookup: modelLookup,
                    state: &state,
                    writer: writer,
                    configuration: configuration,
                    startedAreaIdentity: startedAreaIdentity,
                    packages: packages,
                    onlyInICloud: onlyInICloud,
                    isDatabaseDamaged: damage != nil,
                    // As in `countConversations`: one that should be deleted is on neither side.
                    isOnlyInHistory: deviceIds.contains(lower) ? false : summary.removed ? nil : true,
                    wasWrittenFromPull: written.contains(lower),
                    wentOn: wentOn.contains(lower),
                    unreadablePackage: &result.unreadablePackage,
                    damagedConversations: &result.damagedConversations,
                )
            }
            state.note(isNotDownloaded: outcome.isNotDownloaded, for: key)
            switch outcome {
            case .migrated, .skipped, .unreadable: if isReadAgain { state.conversationsToReadAgain?.remove(lower) }
            case .deferredNotDownloaded, .failed, .notReadNow, .stopped: break
            }
            try lookForHiddenDamage(&state)
            switch outcome {
            case .migrated:
                written.insert(lower)
                if !isReadAgain { result.conversationsMigrated += 1 }
                lastTook = started.duration(to: .now)
            case .skipped:
                result.conversationsSkipped += 1
            case .deferredNotDownloaded:
                result.conversationsDeferredNotDownloaded += 1
            case .failed:
                result.conversationsFailed += 1
                lastTook = started.duration(to: .now)
            case .unreadable:
                result.conversationsSkipped += 1
                damage?.unreadableIds.insert(lower)
            case let .notReadNow(error):
                notReadNow = notReadNow ?? error
                continue
            case let .stopped(reason):
                result.stoppedEarly = true
                result.stoppedReason = reason
                result.state = (try? writer.flushNow(state: state)) ?? state
                onProgress?(MigrationProgress(
                    phase: .stopped,
                    completed: max(processedConversations, alreadyWritten),
                    total: totalConversations,
                    failedCount: state.failedItems.count,
                ))
                return result
            }
            times.conversationEnded(isSkipped: lastTook == nil)

            guard !uncounted.contains(summary.objectId.lowercased()) else { continue }
            processedConversations += 1
            onProgress?(MigrationProgress(
                phase: .conversations,
                completed: max(processedConversations, alreadyWritten),
                total: totalConversations,
                failedCount: state.failedItems.count,
            ))
        }

        if let notReadNow {
            // The others are there. The next run reads what is left.
            result.state = (try? writer.flushNow(state: state)) ?? state
            throw notReadNow
        }
        if !leavesConversationsUnread, !onlyPulled || isHiddenDamageNew {
            // Left over are those that could not be written, or are not downloaded: they are tried again.
            let again = state.conversationsToReadAgain?.filter { id in
                let key = MigrationState.failureKey(kind: .conversation, id: id)
                return state.failedItems[key] != nil || state.itemsNotDownloaded?.contains(key) == true
            }
            state.conversationsToReadAgain = again?.isEmpty == false ? again : nil
            state.oldDatabaseDamage = damage
            for id in damage?.unreadableIds ?? [] {
                let failKey = MigrationState.failureKey(kind: .conversation, id: id)
                if state.failedItems.removeValue(forKey: failKey) != nil { try writer.markItemChanged(touchedFailureKey: failKey, state: state) }
            }
        }
        state.oldDatabaseDamage?.unreadableIds.subtract(state.completedConversations.keys)
        if !leavesConversationsUnread, !onlyPulled {
            state.forgetNotDownloaded(besides: everySummary.map { .init(kind: .conversation, id: $0.objectId) }, of: [.conversation])
            let waiting = state.itemsNotDownloaded ?? []
            let left = (state.deletionsToCompare?[startedAreaIdentity] ?? Set(state.completedConversations.keys))
                .filter { waiting.contains(MigrationState.failureKey(kind: .conversation, id: $0)) }
            state.deletionsToCompare = (state.deletionsToCompare ?? [:]).merging([startedAreaIdentity: left]) { $1 }
        }
        if !leavesConversationsUnread {
            countConversations(everySummary, besides: wentOn, onThisDevice: deviceIds, withHistory: cloudPullCompletedThisRun, in: &state, writer: writer)
        } else if cloudPullCompletedThisRun, state.addedConversationCount == nil {
            (state.addedConversationCount, state.addedConversationTotal) = (0, 0)
        }
        // Before `migration.json` says that everything is merged: closed in between, the next run finds both or goes on.
        if configuration.restoresLostConversations, !configuration.restoresOnlyFailed, onlyInICloud != nil {
            if !cloudPullCompletedThisRun {
                state = try forgetGone(besides: summaries, packages: packages, onlyInICloud: onlyInICloud, state: state, writer: writer)
            }
            await onLookedForLostConversations?()
        }
        if result.conversationsDeferredNotDownloaded == 0 {
            state.conversationsCompleted = true
            // Items that failed or are still in iCloud need the pulled records again: the pull then stays open and its
            // saved batches stay on disk, however often the item failed.
            // They stay, too, while nobody knows which conversations are gone: some are nowhere else.
            if cloudPullCompletedThisRun, result.smallFilesDeferredNotDownloaded == 0, onlyInICloud != nil {
                if source.keysTouchedByPull(leftIn: state).isEmpty {
                    if let token = pulledDelta.nextChangeToken {
                        state.legacyPullChangeToken = token
                    }
                    state.completeLegacyPull(
                        account: pulledDelta.account,
                        atMs: ConversationTimestamp.milliseconds(of: Date()),
                        skippedRecords: pulledDelta.skippedRecordCount,
                    )
                    legacyPullMerged = true
                }
            }
        }
        if cloudPullCompletedThisRun, !legacyPullMerged {
            // Packages still in iCloud arrive by themselves, and have no attempts to use up: the next launch merges again. What
            // failed stays noted besides them, or its older version would count as all there is.
            let blocked = source.keysTouchedByPull(leftIn: state)
            // Empty, not nil, when it has nothing for what waits.
            state.legacyPullBlockedItems = blocked.isEmpty && state.itemsNotDownloaded == nil ? nil : blocked
        }
        state = try writer.flushNow(state: state)
        if !leavesConversationsUnread, !onlyPulled, !unreadableMarkers.isEmpty {
            // Not in the checkpoint: that only takes away from the list.
            state = try MigrationStateStore.update(at: migrationStateURL) { saved in
                guard saved.matchesAreaIdentity(startedAreaIdentity) else { return }
                saved.deletionsToCompare = (saved.deletionsToCompare ?? [:]).merging([startedAreaIdentity: unreadableMarkers]) { $0.union($1) }
            }
        }
        if legacyPullMerged {
            LegacyPullStage.discard(stageFolder)
        }
        result.state = state
        if !leavesConversationsUnread, result.conversationsDeferredNotDownloaded == 0 {
            let isMoved = state.oldDatabaseDamage == nil && state.failedItems.isEmpty && result.conversationsFailed == 0 && result.smallFilesFailed == 0
                && LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty
            noteOldDatabase(fingerprint) { record in
                record.readConversations = fingerprint
                record.moved = isMoved && record.readSmallFiles == fingerprint ? fingerprint : nil
            }
        }
        onProgress?(MigrationProgress(
            phase: .completed,
            completed: totalConversations,
            total: totalConversations,
            failedCount: state.failedItems.count,
        ))
        return result
    }

    /// What earlier runs saw of the old database; nil when nothing is known, and everything is gone through again.
    private func oldDatabaseRecord() -> OldDatabaseRecord? {
        (try? OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(besideStateFile: migrationStateURL))) ?? nil
    }

    /// Saves what this run saw of the database that had `fingerprint` when the run began, unless it was written to since.
    private func noteOldDatabase(_ fingerprint: OldDatabaseFingerprint?, _ mutate: (inout OldDatabaseRecord) -> Void) {
        guard let fingerprint, OldDatabaseFingerprint(databaseAt: legacyReader.databaseLocation) == fingerprint else { return }
        do {
            try OldDatabaseRecordStore.update(at: OldDatabaseRecordStore.fileURL(besideStateFile: migrationStateURL), mutate)
        } catch {
            // The next launch goes through it again.
            Logger.database.errorFile("[Migration] cannot record that the old database was read: \(error.logCode)")
        }
    }

    // MARK: On-Demand Single-Conversation Migration (Mid-Migration Open / Send / Edit)

    /// Migrates one conversation on-demand asynchronously on `DataAreaQueue.conversation(id)`.
    @discardableResult
    public func migrateSingleConversation(
        id: String,
        delta: LegacyPullDelta = LegacyPullDelta(),
    ) async throws -> SingleConversationMigrationOutcome {
        let lower = id.lowercased()
        let area = self.area
        let readerBox = MigrationReaderBox(legacyReader)
        let stateURL = self.migrationStateURL
        let localModels = self.localModels
        let reconciler = self.reconciler
        let onMigrated = self.onConversationMigrated
        let currentIdentity = self.currentAreaIdentity
        let startedIdentity = area.identity
        let itemFailureHook = self.itemFailureHook
        return try await DataAreaQueue.conversation(lower).perform {
            guard currentIdentity() == startedIdentity else {
                throw CancellationError()
            }
            return try Self.migrateSingleConversationOnQueue(
                id: id,
                area: area,
                legacyReader: readerBox.reader,
                migrationStateURL: stateURL,
                localModels: localModels,
                delta: delta,
                reconciler: reconciler,
                onConversationMigrated: onMigrated,
                itemFailureHook: itemFailureHook,
            )
        }
    }

    /// Synchronous single-conversation migration for callers ALREADY running on `DataAreaQueue.conversation(id)`
    /// (such as `FDConvSession.openOnQueue` and `FDConvStore.describe`). Verifies the written package before recording
    /// completion in `Local/migration.json`. Never modifies `Objects.db`.
    @discardableResult
    public static func migrateSingleConversationOnQueue(
        id: String,
        area: any DataArea,
        legacyReader: any LegacyDatabaseReading,
        migrationStateURL: URL? = nil,
        localModels: [String: String] = [:],
        delta: LegacyPullDelta = LegacyPullDelta(),
        reconciler: ConversationIndexReconciler? = nil,
        onConversationMigrated: (@Sendable (String, URL?) -> Void)? = nil,
        itemFailureHook: (@Sendable (MigrationItemKey) throws -> Void)? = nil,
    ) throws -> SingleConversationMigrationOutcome {
        guard !area.access.isReadOnly else { return .readOnly }
        let stateURL = migrationStateURL ?? MigrationStateStore.fileURL(for: area)
        // It can be opened before the migration goes on, which would tell the reader, too.
        legacyReader.expectHiddenDamage(((try? OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(besideStateFile: stateURL))) ?? nil)?.hiddenDamage)
        let source = LegacyMigrationSource(reader: legacyReader, delta: delta, localModels: localModels)
        let lower = id.lowercased()
        let failKey = MigrationState.failureKey(kind: .conversation, id: id)

        do {
            try itemFailureHook?(MigrationItemKey(kind: .conversation, id: id))
            let markerURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: lower)
            guard let snapshot = try source.conversationSnapshot(for: id) else {
                // One that came from the old iCloud history: its package is gone since, and must not be made again empty.
                if Self.hasLostPackage(lowerId: lower, maxModifiedMs: .min, state: MigrationStateStore.read(from: stateURL), area: area),
                   ConversationDeletion.marker(at: markerURL) == nil,
                   Self.existingPackageURL(conversationLowerId: lower, root: area.conversationsURL) == nil
                {
                    throw FDConvStore.StoreError.missingPackage(lower)
                }
                return .notFoundInLegacyDB
            }
            let maxModifiedMs = LegacyMigrationSource.maxModifiedMs(of: snapshot)

            func staysDeleted() throws -> SingleConversationMigrationOutcome {
                try MigrationStateStore.update(at: stateURL) { state in
                    if state.targetAreaIdentity == nil { state.targetAreaIdentity = area.identity }
                    if state.targetAreaIdentity == area.identity {
                        state.completedConversations[lower] = max(state.completedConversations[lower] ?? .min, maxModifiedMs)
                        state.failedItems.removeValue(forKey: failKey)
                    }
                }
                return .deleted
            }

            // When it was deleted, for one 5.x went on with since.
            var deletedAtMs: Int64?
            switch ConversationDeletion.marker(at: markerURL) {
            case .notDownloaded:
                return .notDownloaded
            case let .deletedAt(deletedAt)?:
                let state = MigrationStateStore.read(from: stateURL)
                guard source.wentOn(snapshot, after: deletedAt, comparedMs: state.matchesAreaIdentity(area.identity) ? state.comparedMs(lower) : nil) else {
                    let conversation = snapshot.conversation
                    try moveMarker(at: markerURL, to: source.deletedMs(id, isRemoved: conversation.removed, modified: conversation.modified))
                    return try staysDeleted()
                }
                deletedAtMs = deletedAt
            case nil:
                break
            }

            if snapshot.conversation.removed {
                let deletedAt = max(ConversationTimestamp.milliseconds(of: snapshot.conversation.modified), 1)
                var packageURL = ConversationPackage.packageURL(
                    root: area.conversationsURL,
                    conversationId: lower,
                    creationMilliseconds: ConversationTimestamp.milliseconds(of: snapshot.conversation.creation),
                )
                if FDConvStore.packageStatus(of: packageURL) == .missing,
                   let existing = Self.existingPackageURL(conversationLowerId: lower, root: area.conversationsURL)
                {
                    packageURL = existing
                }
                let isRemoved = try writeAndVerifyRemovedConversation(
                    lowerId: lower,
                    deletedAt: deletedAt,
                    markerURL: markerURL,
                    packageURL: packageURL,
                )
                try MigrationStateStore.update(at: stateURL) { state in
                    if state.targetAreaIdentity == nil { state.targetAreaIdentity = area.identity }
                    if state.targetAreaIdentity == area.identity {
                        state.completedConversations[lower] = max(state.completedConversations[lower] ?? .min, maxModifiedMs)
                        state.failedItems.removeValue(forKey: failKey)
                    }
                }
                guard isRemoved else { return .migrated(packageURL: packageURL) }
                reconciler?.removeOptimistic(id: lower, recordDeletedMarker: true)
                onConversationMigrated?(snapshot.conversation.objectId, nil)
                return .deleted
            }

            let modelLookup = try source.modelLookup()
            let converted = try LegacyConversationConverter.convert(snapshot, models: modelLookup)
            if let deletedAtMs, !Self.hasMessages(after: deletedAtMs, in: converted) { return try staysDeleted() }
            var packageURL = area.conversationsURL.appendingPathComponent(converted.relativePath, isDirectory: true)
            var status = FDConvStore.packageStatus(of: packageURL)
            if status == .missing {
                if let existing = Self.existingPackageURL(conversationLowerId: lower, root: area.conversationsURL) {
                    packageURL = existing
                    status = FDConvStore.packageStatus(of: existing)
                } else if deletedAtMs == nil,
                          Self.hasLostPackage(lowerId: lower, maxModifiedMs: maxModifiedMs, state: MigrationStateStore.read(from: stateURL), area: area)
                {
                    // Converted before, and its package is gone since: someone removed it, it is not made again.
                    throw FDConvStore.StoreError.missingPackage(lower)
                }
            }
            if status == .notDownloaded {
                try? area.startDownloading(packageURL)
                return .notDownloaded
            }
            let existedBefore = (status == .downloaded)
            try writeAndVerifyConversation(
                converted: converted,
                packageURL: packageURL,
                area: area,
                existedBefore: existedBefore,
            )
            try MigrationStateStore.update(at: stateURL) { state in
                if state.targetAreaIdentity == nil { state.targetAreaIdentity = area.identity }
                if state.targetAreaIdentity == area.identity {
                    state.completedConversations[lower] = max(state.completedConversations[lower] ?? .min, maxModifiedMs)
                    state.failedItems.removeValue(forKey: failKey)
                }
            }
            reconciler?.reconcilePackage(at: packageURL)
            onConversationMigrated?(snapshot.conversation.objectId, packageURL)
            return .migrated(packageURL: packageURL)
        } catch let error as FDConvStore.StoreError where error == .missingPackage(lower) {
            throw error
        } catch let error as LegacySQLiteError where error.isTemporary {
            throw error
        } catch {
            let nowMs = ConversationTimestamp.milliseconds(of: Date())
            let fallbackTitle = (try? legacyReader.legacyAllConversationSummaries()
                .first(where: { $0.objectId.lowercased() == lower })?.title) ?? ""
            _ = try? MigrationStateStore.update(at: stateURL) { state in
                if state.targetAreaIdentity == nil { state.targetAreaIdentity = area.identity }
                if state.targetAreaIdentity == area.identity {
                    let previousAttempts = state.failedItems[failKey]?.attempts ?? 0
                    state.failedItems[failKey] = MigrationFailureRecord(
                        kind: .conversation,
                        id: id,
                        title: fallbackTitle,
                        attempts: previousAttempts + 1,
                        lastError: error.localizedDescription,
                        lastAttemptMs: nowMs,
                        // Read from the database of this device.
                        isOnlyInLegacyHistory: state.failedItems[failKey]?.isOnlyInLegacyHistory ?? false,
                    )
                }
            }
            throw error
        }
    }

    // MARK: Phase 1 Helpers (Small Files + Keychain + Verification)

    private enum ItemOutcome {
        case migrated
        case skipped
        case deferredNotDownloaded
        case failed
        /// Lost in a damaged database.
        case unreadable
        /// The old database cannot be read now (`LegacySQLiteError.isTemporary`).
        case notReadNow(Error)
        case stopped(MigrationStopReason)

        /// Nil when it was not looked at.
        var isNotDownloaded: Bool? {
            switch self {
            case .deferredNotDownloaded: true
            case .migrated, .skipped, .failed, .unreadable: false
            case .notReadNow, .stopped: nil
            }
        }
    }

    private func migrateCloudModel(
        _ row: LegacyCloudModelRow,
        touchedByPull: Bool,
        state: inout MigrationState,
        writer: MigrationCheckpointWriter,
        configuration: Configuration,
        startedAreaIdentity: String,
    ) async throws -> ItemOutcome {
        let compKey = MigrationState.smallFileKey(kind: .model, id: row.objectId)
        let failKey = MigrationState.failureKey(kind: .model, id: row.objectId)
        if !configuration.includeExhaustedRetries,
           let existingFail = state.failedItems[failKey],
           existingFail.attempts >= configuration.maxAutoRetryAttempts
        {
            return .skipped
        }

        let failureFile = LocalSecretFailures.fileURL(for: area)
        let expectsSecret = !row.removed && CloudModel.expectsSecret(token: row.token, headers: row.headers)
        let needsKeychainRetry = expectsSecret && LocalSecretFailures.hasFailure(kind: .model, id: row.objectId, in: failureFile)

        if !touchedByPull, let doneMs = state.completedSmallFiles[compKey], doneMs >= row.modifiedMs, !needsKeychainRetry {
            return .skipped
        }

        let area = self.area
        let secretStore = self.secretStore
        let currentIdentity = self.currentAreaIdentity
        let itemFailureHook = self.itemFailureHook
        let isMoved = state.completedSmallFiles[compKey] != nil || !legacyReader.hasLegacyDatabase

        do {
            let queueOutcome: ItemOutcome = try await DataAreaQueue.smallFiles(.model).perform {
                if currentIdentity() != startedAreaIdentity { return .stopped(.rootChanged) }
                if area.access.isReadOnly { return .stopped(.readOnly) }

                try itemFailureHook?(MigrationItemKey(kind: .model, id: row.objectId))

                let markerURL = SmallFileKind.model.markerURL(in: area, id: row.objectId)
                if SmallFileStore.hasDeletionMarker(id: row.objectId, kind: .model, in: area) {
                    try? LocalSecretFailures.clearFailure(kind: .model, id: row.objectId, in: failureFile)
                    return .migrated
                }

                if row.removed {
                    try DataAreaFiles.writeSmallFile(Data(), to: markerURL)
                    // Remove any downloaded small file migrated earlier (e.g. before a late CloudKit deletion pull).
                    let fileURL = SmallFileKind.model.fileURL(in: area, id: row.objectId)
                    if area.status(of: fileURL) == .downloaded {
                        try? DataAreaFiles.remove(fileURL)
                    }
                    // With sync off the marker stays here: the entry in iCloud Keychain may be in use on other devices.
                    if area.kind == .local {
                        try? secretStore.deleteLocalFallbackModelSecret(for: row.objectId)
                    } else {
                        try? secretStore.deleteModelSecret(for: row.objectId)
                    }
                    try? LocalSecretFailures.clearFailure(kind: .model, id: row.objectId, in: failureFile)
                    guard area.status(of: markerURL) != .missing else {
                        throw MigrationVerificationError.deletionMarkerMissing(markerURL.lastPathComponent)
                    }
                    return .migrated
                }

                let targetURL = SmallFileKind.model.fileURL(in: area, id: row.objectId)
                if area.status(of: targetURL) == .notDownloaded {
                    try? area.startDownloading(targetURL)
                    return .deferredNotDownloaded
                }

                // Resolve conflicts & check whether a strictly newer 6.0 `.fdmodel` already exists BEFORE touching
                // Keychain so older 5.x keys never clobber newer 6.0 iCloud Keychain secrets (Ato 5824 H2). Clear any
                // stale local failure entry so future launches do not re-run an empty Phase 1 check (Ato 5827).
                if let newer = Self.strictlyNewerSmallFile(CloudModelFile.self, than: row.modifiedMs, at: targetURL, in: area) {
                    Self.noteKept(.model, id: row.objectId, in: failureFile) { try Self.keepOwnSecret(of: row, for: newer, in: secretStore) }
                    return .migrated
                }

                let sanitized = CloudModelSecretSanitizer.sanitize(Self.file(of: row), existingSecret: nil, isInAppEdit: true)
                let effectiveExpectsSecret = sanitized.file.hasSecret == true || expectsSecret

                // Write Keychain secret when the model carries real credentials (token, custom headers, URL secrets, or
                // bodyFields secrets). Keyless legacy models get `hasSecret = false` and NEVER trigger missing-key warnings.
                var secretPayload: ModelSecret? = effectiveExpectsSecret ? sanitized.secret : nil
                var keychainWriteFailed = false
                let existing = Self.smallFile(CloudModelFile.self, at: targetURL)
                if let secret = secretPayload, let shared = secretStore.readModelSecret(for: row.objectId), shared.expectsSecret,
                   !shared.hasSameKeys(as: secret) || existing.map({ $0.effectiveModifiedMs >= row.modifiedMs }) ?? true
                {
                    // Another device saved it, maybe later than this row: changing the row did not have to be about the key. It stays,
                    // and a device that uses it already goes on with it. One that is only now updated goes on with its own.
                    let usesShared = existing.map { (isMoved || $0.effectiveModifiedMs == row.modifiedMs) && secretStore.ownModelSecret(inUseFor: $0) == nil } ?? false
                    Self.noteKept(.model, id: row.objectId, in: failureFile) {
                        if !usesShared { _ = try secretStore.keepModelSecretBesideAnother(of: Self.file(of: row)) }
                    }
                    secretPayload = secretStore.readModelSecret(for: sanitized.file)
                } else if secretPayload != nil, !isMoved, existing?.hasSecret == true, secretStore.readModelSecret(for: row.objectId) == nil,
                          (try? secretStore.keepModelSecretOnThisDevice(of: Self.file(of: row))) == true
                {
                    // The other device's is still on its way, and may be newer.
                    try? LocalSecretFailures.clearFailure(kind: .model, id: row.objectId, in: failureFile)
                    secretPayload = secretStore.readModelSecret(for: sanitized.file)
                } else if let secretPayload {
                    do {
                        try secretStore.writeModelSecret(secretPayload, for: row.objectId)
                        try? LocalSecretFailures.clearFailure(kind: .model, id: row.objectId, in: failureFile)
                    } catch {
                        keychainWriteFailed = true
                        Logger.database.errorFile("[Migration] Keychain write failed for model \(row.objectId); keeping .fdmodel and recording local failure: \(error.logCode)")
                        try? LocalSecretFailures.recordFailure(kind: .model, id: row.objectId, in: failureFile)
                    }
                } else {
                    try? LocalSecretFailures.clearFailure(kind: .model, id: row.objectId, in: failureFile)
                }

                var file = sanitized.file
                file.hasSecret = effectiveExpectsSecret

                let existingWasNewer = try Self.writeSmallFileRespectingNewer(file, to: targetURL, in: area)
                try Self.verifyCloudModel(
                    expected: file,
                    expectedSecret: secretPayload,
                    secretFailed: keychainWriteFailed,
                    at: targetURL,
                    secretStore: secretStore,
                    existingWasNewer: existingWasNewer,
                )
                return .migrated
            }
            switch queueOutcome {
            case .migrated:
                state.completedSmallFiles[compKey] = max(state.completedSmallFiles[compKey] ?? .min, row.modifiedMs)
                state.failedItems.removeValue(forKey: failKey)
                try writer.markItemChanged(touchedFailureKey: failKey, state: state)
                return .migrated
            case .deferredNotDownloaded, .stopped, .skipped, .failed, .unreadable, .notReadNow:
                return queueOutcome
            }
        } catch {
            recordFailure(
                kind: .model,
                id: row.objectId,
                title: row.name.isEmpty ? row.model_identifier : row.name,
                error: error,
                state: &state,
                writer: writer,
                configuration: configuration,
            )
            return .failed
        }
    }

    private func migrateMCPServer(
        _ row: LegacyMCPServerRow,
        touchedByPull: Bool,
        state: inout MigrationState,
        writer: MigrationCheckpointWriter,
        configuration: Configuration,
        startedAreaIdentity: String,
    ) async throws -> ItemOutcome {
        let compKey = MigrationState.smallFileKey(kind: .mcp, id: row.objectId)
        let failKey = MigrationState.failureKey(kind: .mcp, id: row.objectId)
        if !configuration.includeExhaustedRetries,
           let existingFail = state.failedItems[failKey],
           existingFail.attempts >= configuration.maxAutoRetryAttempts
        {
            return .skipped
        }

        let failureFile = LocalSecretFailures.fileURL(for: area)
        let expectsSecret = !row.removed && ModelContextServer.expectsSecret(header: row.header)
        let needsKeychainRetry = expectsSecret && LocalSecretFailures.hasFailure(kind: .mcp, id: row.objectId, in: failureFile)

        if !touchedByPull, let doneMs = state.completedSmallFiles[compKey], doneMs >= row.modifiedMs, !needsKeychainRetry {
            return .skipped
        }

        let area = self.area
        let secretStore = self.secretStore
        let currentIdentity = self.currentAreaIdentity
        let itemFailureHook = self.itemFailureHook
        let isMoved = state.completedSmallFiles[compKey] != nil || !legacyReader.hasLegacyDatabase

        do {
            let queueOutcome: ItemOutcome = try await DataAreaQueue.smallFiles(.mcp).perform {
                if currentIdentity() != startedAreaIdentity { return .stopped(.rootChanged) }
                if area.access.isReadOnly { return .stopped(.readOnly) }

                try itemFailureHook?(MigrationItemKey(kind: .mcp, id: row.objectId))

                let markerURL = SmallFileKind.mcp.markerURL(in: area, id: row.objectId)
                if SmallFileStore.hasDeletionMarker(id: row.objectId, kind: .mcp, in: area) {
                    try? LocalSecretFailures.clearFailure(kind: .mcp, id: row.objectId, in: failureFile)
                    return .migrated
                }

                if row.removed {
                    try DataAreaFiles.writeSmallFile(Data(), to: markerURL)
                    let fileURL = SmallFileKind.mcp.fileURL(in: area, id: row.objectId)
                    if area.status(of: fileURL) == .downloaded {
                        try? DataAreaFiles.remove(fileURL)
                    }
                    // With sync off the marker stays here: the entry in iCloud Keychain may be in use on other devices.
                    if area.kind == .local {
                        try? secretStore.deleteLocalFallbackMCPHeader(for: row.objectId)
                    } else {
                        try? secretStore.deleteMCPHeader(for: row.objectId)
                    }
                    try? LocalSecretFailures.clearFailure(kind: .mcp, id: row.objectId, in: failureFile)
                    guard area.status(of: markerURL) != .missing else {
                        throw MigrationVerificationError.deletionMarkerMissing(markerURL.lastPathComponent)
                    }
                    return .migrated
                }

                let targetURL = SmallFileKind.mcp.fileURL(in: area, id: row.objectId)
                if area.status(of: targetURL) == .notDownloaded {
                    try? area.startDownloading(targetURL)
                    return .deferredNotDownloaded
                }

                // Resolve conflicts & check whether a strictly newer 6.0 `.fdmcp` already exists BEFORE touching
                // Keychain (Ato 5824 H2). Clear any stale local failure entry so future launches do not re-run an
                // empty Phase 1 check (Ato 5827).
                if let newer = Self.strictlyNewerSmallFile(MCPServerFile.self, than: row.modifiedMs, at: targetURL, in: area) {
                    Self.noteKept(.mcp, id: row.objectId, in: failureFile) { try Self.keepOwnHeader(of: row, for: newer, in: secretStore) }
                    return .migrated
                }

                var headerPayload: String? = expectsSecret ? row.header : nil
                var keychainWriteFailed = false
                let existing = Self.smallFile(MCPServerFile.self, at: targetURL)
                if headerPayload != nil, secretStore.readMCPHeader(for: row.objectId) != nil {
                    // As for a model.
                    let usesShared = existing.map { (isMoved || $0.effectiveModifiedMs == row.modifiedMs) && secretStore.ownMCPSecret(inUseFor: $0) == nil } ?? false
                    Self.noteKept(.mcp, id: row.objectId, in: failureFile) {
                        if !usesShared { _ = try secretStore.keepMCPHeaderBesideAnother(of: Self.file(of: row)) }
                    }
                    headerPayload = secretStore.readMCPHeader(for: Self.file(of: row))
                } else if headerPayload != nil, !isMoved, existing?.hasSecret == true,
                          (try? secretStore.keepMCPHeaderOnThisDevice(of: Self.file(of: row))) == true
                {
                    try? LocalSecretFailures.clearFailure(kind: .mcp, id: row.objectId, in: failureFile)
                    headerPayload = secretStore.readMCPHeader(for: Self.file(of: row))
                } else if let headerPayload {
                    do {
                        try secretStore.writeMCPHeader(headerPayload, for: row.objectId)
                        try? LocalSecretFailures.clearFailure(kind: .mcp, id: row.objectId, in: failureFile)
                    } catch {
                        keychainWriteFailed = true
                        Logger.database.errorFile("[Migration] Keychain write failed for MCP server \(row.objectId); keeping .fdmcp and recording local failure: \(error.logCode)")
                        try? LocalSecretFailures.recordFailure(kind: .mcp, id: row.objectId, in: failureFile)
                    }
                } else {
                    try? LocalSecretFailures.clearFailure(kind: .mcp, id: row.objectId, in: failureFile)
                }

                var file = Self.file(of: row)
                file.header = ""

                let existingWasNewer = try Self.writeSmallFileRespectingNewer(file, to: targetURL, in: area)
                try Self.verifyMCPServer(
                    expected: file,
                    expectedHeader: headerPayload,
                    secretFailed: keychainWriteFailed,
                    at: targetURL,
                    secretStore: secretStore,
                    existingWasNewer: existingWasNewer,
                )
                return .migrated
            }
            switch queueOutcome {
            case .migrated:
                state.completedSmallFiles[compKey] = max(state.completedSmallFiles[compKey] ?? .min, row.modifiedMs)
                state.failedItems.removeValue(forKey: failKey)
                try writer.markItemChanged(touchedFailureKey: failKey, state: state)
                return .migrated
            case .deferredNotDownloaded, .stopped, .skipped, .failed, .unreadable, .notReadNow:
                return queueOutcome
            }
        } catch {
            recordFailure(
                kind: .mcp,
                id: row.objectId,
                title: row.name.isEmpty ? row.endpoint : row.name,
                error: error,
                state: &state,
                writer: writer,
                configuration: configuration,
            )
            return .failed
        }
    }

    private func migrateChatTemplate(
        _ row: LegacyChatTemplateRow,
        touchedByPull: Bool,
        state: inout MigrationState,
        writer: MigrationCheckpointWriter,
        configuration: Configuration,
        startedAreaIdentity: String,
    ) async throws -> ItemOutcome {
        let compKey = MigrationState.smallFileKey(kind: .template, id: row.objectId)
        let failKey = MigrationState.failureKey(kind: .template, id: row.objectId)
        if !configuration.includeExhaustedRetries,
           let existingFail = state.failedItems[failKey],
           existingFail.attempts >= configuration.maxAutoRetryAttempts
        {
            return .skipped
        }
        if !touchedByPull, let doneMs = state.completedSmallFiles[compKey], doneMs >= row.modifiedMs {
            return .skipped
        }

        let area = self.area
        let currentIdentity = self.currentAreaIdentity
        let itemFailureHook = self.itemFailureHook

        do {
            let queueOutcome: ItemOutcome = try await DataAreaQueue.smallFiles(.template).perform {
                if currentIdentity() != startedAreaIdentity { return .stopped(.rootChanged) }
                if area.access.isReadOnly { return .stopped(.readOnly) }

                try itemFailureHook?(MigrationItemKey(kind: .template, id: row.objectId))

                let markerURL = SmallFileKind.template.markerURL(in: area, id: row.objectId)
                if SmallFileStore.hasDeletionMarker(id: row.objectId, kind: .template, in: area) {
                    return .migrated
                }

                if row.removed {
                    try DataAreaFiles.writeSmallFile(Data(), to: markerURL)
                    let fileURL = SmallFileKind.template.fileURL(in: area, id: row.objectId)
                    if area.status(of: fileURL) == .downloaded {
                        try? DataAreaFiles.remove(fileURL)
                    }
                    guard area.status(of: markerURL) != .missing else {
                        throw MigrationVerificationError.deletionMarkerMissing(markerURL.lastPathComponent)
                    }
                    return .migrated
                }

                let uuid = DeterministicLegacyID.repairedChatTemplateUUID(row)
                let targetURL = SmallFileKind.template.fileURL(in: area, id: uuid.uuidString)
                if area.status(of: targetURL) == .notDownloaded {
                    try? area.startDownloading(targetURL)
                    return .deferredNotDownloaded
                }

                let file = ChatTemplateFile(
                    id: uuid,
                    name: row.name,
                    avatar: row.avatar,
                    prompt: row.prompt,
                    inheritApplicationPrompt: row.inheritApplicationPrompt,
                    deviceId: row.deviceId,
                    sortIndex: Int(row.sortIndex.rounded()),
                    creation: row.creation,
                    modified: row.modified,
                    modifiedMs: row.modifiedMs,
                )

                let existingWasNewer = try Self.writeSmallFileRespectingNewer(file, to: targetURL, in: area)
                try Self.verifyChatTemplate(
                    expected: file,
                    at: targetURL,
                    existingWasNewer: existingWasNewer,
                )
                return .migrated
            }
            switch queueOutcome {
            case .migrated:
                state.completedSmallFiles[compKey] = max(state.completedSmallFiles[compKey] ?? .min, row.modifiedMs)
                state.failedItems.removeValue(forKey: failKey)
                try writer.markItemChanged(touchedFailureKey: failKey, state: state)
                return .migrated
            case .deferredNotDownloaded, .stopped, .skipped, .failed, .unreadable, .notReadNow:
                return queueOutcome
            }
        } catch {
            recordFailure(
                kind: .template,
                id: row.objectId,
                title: row.name,
                error: error,
                state: &state,
                writer: writer,
                configuration: configuration,
            )
            return .failed
        }
    }

    // MARK: Keys Of This Device

    /// The version of the model in the old database, with its secrets.
    private static func file(of row: LegacyCloudModelRow) -> CloudModelFile {
        CloudModelFile(
            objectId: row.objectId,
            deviceId: row.deviceId,
            model_identifier: row.model_identifier,
            model_list_endpoint: row.model_list_endpoint,
            creation: row.creation,
            modified: row.modified,
            removed: false,
            endpoint: row.endpoint,
            token: row.token,
            headers: row.headers,
            bodyFields: row.bodyFields,
            capabilities: row.capabilities,
            context: row.context,
            temperature_preference: .inherit,
            response_format: row.response_format,
            comment: row.comment,
            name: row.name,
            modifiedMs: row.modifiedMs,
            hasSecret: nil,
        )
    }

    private static func file(of row: LegacyMCPServerRow) -> MCPServerFile {
        MCPServerFile(
            objectId: row.objectId,
            deviceId: row.deviceId,
            name: row.name,
            comment: row.comment,
            type: row.type,
            endpoint: row.endpoint,
            header: row.header,
            timeout: row.timeout,
            isEnabled: row.isEnabled,
            toolsEnabled: row.toolsEnabled,
            resourcesEnabled: row.resourcesEnabled,
            templateEnabled: row.templateEnabled,
            lastConnected: nil,
            connectionStatus: .disconnected,
            capabilities: row.capabilities,
            removed: false,
            creation: row.creation,
            modified: row.modified,
            modifiedMs: row.modifiedMs,
            hasSecret: ModelContextServer.expectsSecret(header: row.header),
        )
    }

    /// `file` of another device is newer than the row and has a key, but none came with it: iCloud Keychain may be off on one of
    /// them. This device goes on with its own, and the other one is used as soon as it is there. Not for another server: the key
    /// is not for that one. True when the key was put here.
    @discardableResult
    private static func keepOwnSecret(of row: LegacyCloudModelRow, for file: CloudModelFile, in store: SecretStore) throws -> Bool {
        guard file.hasSecret == true, !row.removed, isSameServer(row.endpoint, file.endpoint), store.readModelSecret(for: file) == nil else { return false }
        return try store.keepModelSecretOnThisDevice(of: Self.file(of: row))
    }

    @discardableResult
    private static func keepOwnHeader(of row: LegacyMCPServerRow, for file: MCPServerFile, in store: SecretStore) throws -> Bool {
        guard file.hasSecret == true, !row.removed, isSameServer(row.endpoint, file.endpoint), store.readMCPHeader(for: file) == nil else { return false }
        return try store.keepMCPHeaderOnThisDevice(of: Self.file(of: row))
    }

    private static func isSameServer(_ one: String, _ other: String) -> Bool {
        guard let origin = CloudModelSecretSanitizer.normalizedEndpointOrigin(of: one) else { return false }
        return origin == CloudModelSecretSanitizer.normalizedEndpointOrigin(of: other)
    }

    /// One that cannot be kept now is tried again at the next launch.
    private static func noteKept(_ kind: LocalSecretFailure.Kind, id: String, in failureFile: URL, _ keep: () throws -> Void) {
        do {
            try keep()
            try? LocalSecretFailures.clearFailure(kind: kind, id: id, in: failureFile)
        } catch {
            Logger.database.errorFile("[Migration] cannot keep the key of this device for \(kind.rawValue) \(id): \(error.logCode)")
            try? LocalSecretFailures.recordFailure(kind: kind, id: id, in: failureFile)
        }
    }

    /// 6.0.1 did not keep the key of this device when the file of another device was newer and no key came with it. What the old
    /// database still has is put back, once, but never in the place of a key that is there: that one works. True when one is back.
    public func putBackLostSecrets() async -> Bool {
        let area = area, secretStore = secretStore, currentIdentity = currentAreaIdentity
        let before = MigrationStateStore.read(from: migrationStateURL)
        guard legacyReader.hasLegacyDatabase, !area.access.isReadOnly, before.matchesAreaIdentity(area.identity),
              before.smallFilesCompleted, before.lookedForLostSecrets != true
        else { return false }
        var isBack = false
        do {
            let models = try legacyReader.legacyAllCloudModels(), servers = try legacyReader.legacyAllMCPServers()
            for row in models {
                isBack = try await DataAreaQueue.smallFiles(.model).perform {
                    // As it is now: it may have been changed or deleted meanwhile.
                    guard currentIdentity() == area.identity, let file = SmallFileStore.loadOne(CloudModelFile.self, id: row.objectId, in: area) else { return false }
                    return try Self.keepOwnSecret(of: row, for: file, in: secretStore)
                } || isBack
            }
            for row in servers {
                isBack = try await DataAreaQueue.smallFiles(.mcp).perform {
                    guard currentIdentity() == area.identity, let file = SmallFileStore.loadOne(MCPServerFile.self, id: row.objectId, in: area) else { return false }
                    return try Self.keepOwnHeader(of: row, for: file, in: secretStore)
                } || isBack
            }
            // What is not downloaded is looked at once it is.
            let files = models.map { SmallFileKind.model.fileURL(in: area, id: $0.objectId) } + servers.map { SmallFileKind.mcp.fileURL(in: area, id: $0.objectId) }
            if files.contains(where: { area.status(of: $0) == .notDownloaded }) { return isBack }
        } catch {
            Logger.database.errorFile("[Migration] cannot look for lost keys: \(error.logCode)")
            // One that can never be read is not opened at every launch.
            guard let error = error as? LegacySQLiteError, !error.isTemporary else { return isBack }
        }
        _ = try? MigrationStateStore.update(at: migrationStateURL) { if $0.matchesAreaIdentity(area.identity) { $0.lookedForLostSecrets = true } }
        return isBack
    }

    // MARK: Phase 2 Helper (Conversation + Verification)

    private func migrateConversation(
        summary: LegacyConversationSummary,
        source: LegacyMigrationSource,
        modelLookup: @escaping LegacyConversationConverter.ModelLookup,
        state: inout MigrationState,
        writer: MigrationCheckpointWriter,
        configuration: Configuration,
        startedAreaIdentity: String,
        packages: FDConvStore.PackageListing,
        onlyInICloud: Set<String>?,
        isDatabaseDamaged: Bool,
        isOnlyInHistory: Bool?,
        wasWrittenFromPull: Bool,
        wentOn: Bool,
        unreadablePackage: inout String?,
        damagedConversations: inout Int,
    ) async throws -> ItemOutcome {
        let lower = summary.objectId.lowercased()
        let failKey = MigrationState.failureKey(kind: .conversation, id: summary.objectId)

        // What is damaged stays so: to try it again changes nothing, and it does not count as failed.
        let isLost = isDatabaseDamaged && !source.isConversationTouchedByPull(summary.objectId)
        if !configuration.includeExhaustedRetries, !isLost,
           let existingFail = state.failedItems[failKey],
           existingFail.attempts >= configuration.maxAutoRetryAttempts
        {
            return .skipped
        }

        func noteLost(_ error: Error) throws -> ItemOutcome {
            Logger.database.errorFile("[Migration] conversation \(lower) cannot be read in a damaged database: \(error.logCode)")
            if state.failedItems.removeValue(forKey: failKey) != nil { try writer.markItemChanged(touchedFailureKey: failKey, state: state) }
            return .unreadable
        }

        let snapshot: LegacyConversationSnapshot
        do {
            try itemFailureHook?(MigrationItemKey(kind: .conversation, id: summary.objectId))
            let loaded = try MigrationTimes.time(.read) {
                try autoreleasepool { try source.conversationSnapshot(for: summary.objectId) }
            }
            guard let loaded else { return .skipped }
            snapshot = loaded
        } catch let error as LegacySQLiteError where error.isTemporary {
            Logger.database.errorFile("[Migration] conversation \(lower) cannot be read now: \(error.logCode)")
            return .notReadNow(error)
        } catch where isLost {
            return try noteLost(error)
        } catch {
            recordFailure(
                kind: .conversation,
                id: summary.objectId,
                title: summary.title,
                error: error,
                isOnlyInHistory: isOnlyInHistory,
                state: &state,
                writer: writer,
                configuration: configuration,
            )
            return .failed
        }

        let touchedByPull = source.isConversationTouchedByPull(summary.objectId) && !wasWrittenFromPull
        let maxModifiedMs = LegacyMigrationSource.maxModifiedMs(of: snapshot)
        let wasMovedWhole = state.completedConversations[lower].map { $0 >= maxModifiedMs } ?? false
        let isReadAgain = state.conversationsToReadAgain?.contains(lower) == true && !snapshot.conversation.removed
        var damagedPackage: URL?
        if configuration.repairsDamagedConversations, !snapshot.conversation.removed {
            switch damage(to: lower, packages: packages) {
            case .none: break
            case let .package(url): damagedPackage = url
            case let .unknownPackage(url):
                guard wasMovedWhole else { break }
                unreadablePackage = nameInFiles(of: url)
                Logger.database.errorFile("[Migration] a package that cannot be read may be the one of conversation \(lower)")
                return .failed
            }
        }
        if !touchedByPull, wasMovedWhole, damagedPackage == nil, !wentOn, !isReadAgain {
            guard configuration.restores(lower, state: state), !snapshot.conversation.removed,
                  isGone(lower, packages: packages, onlyInICloud: onlyInICloud)
            else {
                // It only could not be read in between. What failed with changes from the old iCloud history still needs those,
                // and what could not be brought back is still only in the old data.
                if state.failedItems[failKey] != nil, state.legacyPullBlockedItems?.contains(failKey) != true,
                   snapshot.conversation.removed || !isOnlyInOldData(lower, packages: packages, onlyInICloud: onlyInICloud)
                {
                    state.failedItems.removeValue(forKey: failKey)
                    try writer.markItemChanged(touchedFailureKey: failKey, state: state)
                }
                return .skipped
            }
        }

        let area = self.area
        let reconciler = self.reconciler
        let onMigrated = self.onConversationMigrated
        let currentIdentity = self.currentAreaIdentity

        // Convert before entering the queue? No, do conversion inside the queue (or right here off-main)
        // and write/verify strictly inside `DataAreaQueue.conversation(lower)` so concurrent user opens/edits/deletes serialize!
        let convertedResult: Result<ConvertedConversation?, Error> = if snapshot.conversation.removed {
            .success(nil)
        } else {
            Result {
                try MigrationTimes.time(.convert) { try autoreleasepool { try LegacyConversationConverter.convert(snapshot, models: modelLookup) } }
            }
        }

        let converted: ConvertedConversation?
        switch convertedResult {
        case let .success(value):
            converted = value
        case let .failure(error) where isLost:
            return try noteLost(error)
        case let .failure(error):
            recordFailure(
                kind: .conversation,
                id: summary.objectId,
                title: snapshot.conversation.title,
                error: error,
                isOnlyInHistory: isOnlyInHistory,
                state: &state,
                writer: writer,
                configuration: configuration,
            )
            return .failed
        }

        let convModifiedMs = ConversationTimestamp.milliseconds(of: snapshot.conversation.modified)
        let convCreationMs = ConversationTimestamp.milliseconds(of: snapshot.conversation.creation)
        let originalId = snapshot.conversation.objectId
        // A conversation migrated by an earlier run (for example from local `Objects.db` before the legacy CloudKit pull
        // finished) must be updated in place, never written a second time under another package path.
        // One found by its id is updated where it is, too: another device converted it and the user renamed it.
        let wasMigratedBefore = state.completedConversations[lower] != nil
        let hasLostPackage = Self.hasLostPackage(lowerId: lower, maxModifiedMs: maxModifiedMs, state: state, area: area)
        let restoresLostPackage = hasLostPackage && configuration.restores(lower, state: state)
            && isGone(lower, packages: packages, onlyInICloud: onlyInICloud)
        let comparedMs = state.comparedMs(lower)
        let deletedMs = source.deletedMs(lower, isRemoved: snapshot.conversation.removed, modified: snapshot.conversation.modified)

        do {
            let queueOutcome: ItemOutcome = try await DataAreaQueue.conversation(lower).perform { [damagedPackage] in
                if currentIdentity() != startedAreaIdentity { return .stopped(.rootChanged) }
                if area.access.isReadOnly { return .stopped(.readOnly) }

                let markerURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: lower)
                switch ConversationDeletion.marker(at: markerURL) {
                case .notDownloaded:
                    return .deferredNotDownloaded
                case let .deletedAt(deletedAt)?:
                    // Late migration never resurrects a deleted conversation (table 2.13 & 5), unless 5.x went on with it after the
                    // delete. The marker stays: the records written after it bring the conversation back, on every device.
                    guard wentOn, let converted, source.wentOn(snapshot, after: deletedAt, comparedMs: comparedMs),
                          Self.hasMessages(after: deletedAt, in: converted)
                    else {
                        try Self.moveMarker(at: markerURL, to: deletedMs)
                        return .migrated
                    }
                case nil:
                    break
                }

                guard let converted else {
                    // Conversation is removed (`removed == true`): write `Deleted/<id>` marker only (and remove any
                    // earlier offline-migrated legacy package that has no post-delete 6.0 records).
                    let deletedAt = max(convModifiedMs, 1)
                    var packageURL = ConversationPackage.packageURL(
                        root: area.conversationsURL,
                        conversationId: lower,
                        creationMilliseconds: convCreationMs,
                    )
                    if FDConvStore.packageStatus(of: packageURL) == .missing,
                       let existing = wasMigratedBefore
                       ? Self.existingPackageURL(conversationLowerId: lower, root: area.conversationsURL) : packages.package(of: lower)
                    {
                        packageURL = existing
                    }
                    let isRemoved = try Self.writeAndVerifyRemovedConversation(
                        lowerId: lower,
                        deletedAt: deletedAt,
                        markerURL: markerURL,
                        packageURL: packageURL,
                    )
                    guard isRemoved else { return .migrated }
                    reconciler?.removeOptimistic(id: lower, recordDeletedMarker: true)
                    onMigrated?(originalId, nil)
                    return .migrated
                }

                var packageURL = damagedPackage ?? area.conversationsURL.appendingPathComponent(converted.relativePath, isDirectory: true)
                var status = FDConvStore.packageStatus(of: packageURL)
                if status == .missing, damagedPackage == nil,
                   let existing = wasMigratedBefore
                   ? Self.existingPackageURL(conversationLowerId: lower, root: area.conversationsURL) : packages.package(of: lower)
                {
                    packageURL = existing
                    status = FDConvStore.packageStatus(of: existing)
                }
                if status == .missing, hasLostPackage, damagedPackage == nil, !wentOn {
                    // Converted before from these same rows, and its package is gone since: it is only made again when the
                    // person asked for it.
                    guard restoresLostPackage else { return .skipped }
                }
                if status == .notDownloaded {
                    try? area.startDownloading(packageURL)
                    return .deferredNotDownloaded
                }
                let existedBefore = (status == .downloaded) || damagedPackage != nil
                try Self.writeAndVerifyConversation(
                    converted: converted,
                    packageURL: packageURL,
                    area: area,
                    existedBefore: existedBefore,
                )
                reconciler?.reconcilePackage(at: packageURL)
                onMigrated?(originalId, packageURL)
                return .migrated
            }

            switch queueOutcome {
            case .migrated:
                state.completedConversations[lower] = max(state.completedConversations[lower] ?? .min, maxModifiedMs)
                state.failedItems.removeValue(forKey: failKey)
                try MigrationTimes.time(.save) { try writer.markItemChanged(touchedFailureKey: failKey, state: state) }
                return .migrated
            case .deferredNotDownloaded, .stopped, .skipped, .failed, .unreadable, .notReadNow:
                return queueOutcome
            }
        } catch {
            if damagedPackage != nil, wasMovedWhole {
                // Nothing of it is still to be moved, so there is nothing for "Try Again" to do.
                Logger.database.errorFile("[Migration] cannot fill damaged conversation \(lower) again: \(error.logCode)")
                damagedConversations += 1
                return .failed
            }
            recordFailure(
                kind: .conversation,
                id: summary.objectId,
                title: snapshot.conversation.title,
                error: error,
                isOnlyInHistory: isOnlyInHistory,
                state: &state,
                writer: writer,
                configuration: configuration,
            )
            return .failed
        }
    }

    private enum Damage {
        case none
        case package(URL)
        /// There is a package that cannot be read, and it may be this conversation's.
        case unknownPackage(URL)
    }

    /// Whether the package of a conversation is here and cannot be read. Not when it is gone, or only not downloaded.
    private func damage(to lowerId: String, packages: FDConvStore.PackageListing) -> Damage {
        guard !packages.hasReadablePackage(of: lowerId), packages.package(of: lowerId) == nil else { return .none }
        if let package = packages.damagedPackage(of: lowerId) { return .package(package) }
        let renamed = packages.damagedRenamed()
        guard !renamed.isEmpty, shortIdsNotDownloaded()?.contains(ConversationPackage.shortId(lowerId)) != true else { return .none }
        // A name the user gave does not say whose package it is, but the index may know it from before.
        var unknown: URL?
        for package in renamed {
            let path = FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL)
            guard let row = path.flatMap({ (try? reconciler?.index.entry(packagePath: $0)) ?? nil }), row.problem == nil, !row.isPlaceholderId else {
                unknown = unknown ?? package
                continue
            }
            if row.id == lowerId { return .package(package) }
        }
        return unknown.map(Damage.unknownPackage) ?? .none
    }

    /// What a package that cannot be read is called in Files. The iCloud Drive folder shows its name. Data on this device is only
    /// in FlowDown's own location there, which shows the title while the file still has one (`MappedFileProviderStore`).
    private func nameInFiles(of package: URL) -> String {
        guard area.kind == .local,
              let data = try? DataAreaFiles.read(ConversationPackage.jsonlURL(package: package)),
              let title = ConversationInfo(contents: .parse(data)).title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty
        else { return package.lastPathComponent }
        return title.replacingOccurrences(of: "[/:]", with: "-", options: .regularExpression) + "." + package.pathExtension
    }

    /// Whether a conversation that was moved before has no package any more, as far as this device can tell: not when only
    /// iCloud has it (`onlyInICloud`, nil when that is not known), nor when one that is not downloaded may be it.
    private func isGone(_ lowerId: String, packages: FDConvStore.PackageListing, onlyInICloud: Set<String>?) -> Bool {
        guard let onlyInICloud, !onlyInICloud.contains(ConversationPackage.shortId(lowerId)), packages.package(of: lowerId) == nil else { return false }
        let candidates = packages.notDownloadedCandidates(for: lowerId)
        // Once they are here their contents say whose they are.
        candidates.forEach { try? area.startDownloading($0) }
        return candidates.isEmpty
    }

    /// What came of the old conversations, for the migration page: those of this device and, once its history was read, what
    /// the old iCloud adds to them. One that is not downloaded is there, too.
    private func countConversations(
        _ summaries: [LegacyConversationSummary],
        besides wentOn: Set<String>,
        onThisDevice deviceIds: Set<String>,
        withHistory: Bool,
        in state: inout MigrationState,
        writer: MigrationCheckpointWriter,
    ) {
        // The index takes the marker of one that is back away, which may take a moment.
        let back = wentOn.subtracting(FDConvStore.idsWithoutPackage(wentOn, root: area.conversationsURL) ?? [])
        let marked = Set(markedAsDeleted(summaries).times.keys).subtracting(back)
        // One the history says was deleted elsewhere stays when it went on in this version.
        let kept = Set(summaries.filter { !$0.removed || deviceIds.contains($0.objectId.lowercased()) }.map { $0.objectId.lowercased() })
            .subtracting(marked)
        let notDownloaded = shortIdsNotDownloaded() ?? []
        let missing = (FDConvStore.idsWithoutPackage(kept, root: area.conversationsURL) ?? kept.filter { state.completedConversations[$0] == nil })
            .filter { !notDownloaded.contains(ConversationPackage.shortId($0)) }
        let there = kept.subtracting(missing)
        state.deviceConversationCount = there.intersection(deviceIds).count
        state.deletedConversationCount = marked.intersection(deviceIds).count
        if withHistory { state.addedConversationCount = there.subtracting(deviceIds).count }

        let failed = summaries.map { $0.objectId.lowercased() }.filter { id in
            state.failedItems[MigrationState.failureKey(kind: .conversation, id: id)] != nil
        }
        for id in failed {
            let key = MigrationState.failureKey(kind: .conversation, id: id)
            // One that should be deleted is in neither number.
            state.failedItems[key]?.isOnlyInLegacyHistory = kept.contains(id) ? !deviceIds.contains(id) : nil
            writer.recordFailureKey(key)
        }
        let wanted = there.union(kept.intersection(failed))
        state.deviceConversationTotal = wanted.intersection(deviceIds).count
        if withHistory { state.addedConversationTotal = wanted.subtracting(deviceIds).count }
    }

    /// Whether a conversation that was moved before is nowhere in this version, and was not deleted in it.
    private func isOnlyInOldData(_ lowerId: String, packages: FDConvStore.PackageListing, onlyInICloud: Set<String>?) -> Bool {
        onlyInICloud?.contains(ConversationPackage.shortId(lowerId)) != true
            && packages.package(of: lowerId) == nil
            && packages.notDownloadedCandidates(for: lowerId).isEmpty
            && ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: lowerId)) == nil
    }

    /// What is gone and not in the old database (`summaries`) can only come from the old iCloud history, which was not read. It
    /// no longer counts as moved: whoever reads the history moves it again. What is deleted from now on stays deleted.
    private func forgetGone(
        besides summaries: [LegacyConversationSummary],
        packages: FDConvStore.PackageListing,
        onlyInICloud: Set<String>?,
        state: MigrationState,
        writer: MigrationCheckpointWriter,
    ) throws -> MigrationState {
        let inDatabase = Set(summaries.map { $0.objectId.lowercased() })
        let gone = state.completedConversations.keys.filter {
            !inDatabase.contains($0) && isOnlyInOldData($0, packages: packages, onlyInICloud: onlyInICloud)
        }
        guard !gone.isEmpty else { return state }
        Logger.database.infoFile("[Migration] \(gone.count) conversation(s) are gone and not in the old database; the old iCloud history may bring them back")
        // A checkpoint only adds to what is saved.
        try writer.flushNow(state: state)
        return try MigrationStateStore.update(at: migrationStateURL) { saved in
            guard saved.targetAreaIdentity == state.targetAreaIdentity else { return }
            for id in gone { saved.completedConversations[id] = nil }
        }
    }

    /// When those of `summaries` were deleted that have a deletion marker on this device, by lowercased id. A marker that cannot be read
    /// now says no time (`unreadable`).
    private func markedAsDeleted(_ summaries: [LegacyConversationSummary]) -> (times: [String: Int64], unreadable: Set<String>) {
        guard !summaries.isEmpty else { return ([:], []) }
        let markers = Dictionary(area.deletionMarkers().map { ($0.name.lowercased(), $0.url) }) { first, _ in first }
        var times: [String: Int64] = [:], unreadable: Set<String> = []
        for id in summaries.map({ $0.objectId.lowercased() }) {
            guard let url = markers[id] else { continue }
            switch ConversationDeletion.readMarker(at: url) {
            case let .deletedAt(ms): times[id] = ms
            case .unreadable:
                times[id] = .max
                unreadable.insert(id)
            case .none, .notDownloaded: break
            }
        }
        return (times, unreadable)
    }

    /// Which of the conversations with a deletion marker 5.x went on with since, or may have as they cannot be read now. The others
    /// stay deleted, with how new their rows are, as far as they can be read, and with when 5.x deleted them, for those it deleted after
    /// the time in the marker. The run ends before its first conversation when it is to stop. `unreadableMarkers` are to be compared again.
    private func compareWithMarkers(
        _ summaries: [LegacyConversationSummary], source: LegacyMigrationSource, state: MigrationState, isStopped: () -> Bool,
    ) -> (wentOn: Set<String>, deleted: [String: Int64], laterDeletes: [String: Int64], unreadableMarkers: Set<String>) {
        let (marked, unreadableMarkers) = markedAsDeleted(summaries)
        var wentOn: Set<String> = [], deleted: [String: Int64] = [:], laterDeletes: [String: Int64] = [:]
        for summary in summaries {
            let lower = summary.objectId.lowercased()
            guard let deletedAt = marked[lower] else { continue }
            deleted[lower] = .min
            if let ms = source.deletedMs(lower, isRemoved: summary.removed, modified: summary.modified), ms > deletedAt { laterDeletes[lower] = ms }
            guard !summary.removed, deletedAt >= LegacyMigrationSource.earliestDeleteMs, deletedAt != .max, !isStopped() else { continue }
            do {
                guard let snapshot = try autoreleasepool(invoking: { try source.conversationSnapshot(for: summary.objectId, onlyDates: true) }) else { continue }
                if source.wentOn(snapshot, after: deletedAt, comparedMs: state.comparedMs(lower)) {
                    wentOn.insert(lower)
                    deleted[lower] = nil
                } else {
                    deleted[lower] = LegacyMigrationSource.maxModifiedMs(of: snapshot)
                }
            } catch let error as LegacySQLiteError where error.isTemporary {
                wentOn.insert(lower)
                deleted[lower] = nil
            } catch {
                Logger.database.errorFile("[Migration] deleted conversation \(lower) cannot be read: \(error.logCode)")
            }
        }
        return (wentOn, deleted, laterDeletes, unreadableMarkers)
    }

    /// Moves the marker of a conversation that 5.x deleted, too, to the time of that delete when it was later. Else what 5.x wrote
    /// between the two deletes, and other devices still find in the old iCloud history, brings the conversation back there. A marker that
    /// is not downloaded, or cannot be read now, may say a later time: it stays.
    private static func moveMarker(at url: URL, to deletedMs: Int64?) throws {
        guard let deletedMs, case let .deletedAt(ms) = ConversationDeletion.readMarker(at: url), ms < deletedMs else { return }
        try ConversationDeletion.writeMarker(at: url, deletedAt: deletedMs)
    }

    /// The same for callers that are not on the queue of the conversation.
    private func moveMarker(of lowerId: String, to deletedMs: Int64) async throws {
        let area = area, startedIdentity = area.identity, currentIdentity = currentAreaIdentity
        try await DataAreaQueue.conversation(lowerId).perform {
            guard currentIdentity() == startedIdentity else { throw CancellationError() }
            try Self.moveMarker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: lowerId), to: deletedMs)
        }
    }

    /// Those of `ids` that were deleted, and that 5.x went on with since: nothing in this version has what was written then.
    public static func wentOnSinceDeleted(_ ids: Set<String>, reader: any LegacyDatabaseReading, area: any DataArea) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let source = LegacyMigrationSource(reader: reader)
        let state = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
        return try ids.filter { id in
            guard case let .deletedAt(deletedAt)? = ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)),
                  deletedAt >= LegacyMigrationSource.earliestDeleteMs, deletedAt != .max
            else { return false }
            do {
                guard let snapshot = try autoreleasepool(invoking: { try source.conversationSnapshot(for: id, onlyDates: true) }) else { return false }
                return source.wentOn(snapshot, after: deletedAt, comparedMs: state.matchesAreaIdentity(area.identity) ? state.comparedMs(id.lowercased()) : nil)
            } catch let error as LegacySQLiteError where error.isTemporary {
                throw error
            } catch {
                // One that cannot be read does not hide how many others there are.
                Logger.database.errorFile("[Migration] deleted conversation \(id) cannot be read: \(error.logCode)")
                return false
            }
        }
    }

    // MARK: Deleted Here, Went On in 5.x

    /// Looks once at the conversations with a deletion marker that an earlier version counted as moved (`deletionsToCompare`), and
    /// moves those 5.x went on with after the delete. Reads only these. Returns how many came back. What it could not decide, for
    /// example without a download, or when a marker or the old database cannot be read now, stays for the next time. What is damaged in the
    /// old database stays so, and is not looked at again.
    public func compareDeletions() async throws -> Int {
        let area = self.area, stateURL = migrationStateURL
        let state = MigrationStateStore.read(from: stateURL)
        guard !area.access.isReadOnly, legacyReader.hasLegacyDatabase, state.hasDeletionsToCompare(inArea: area.identity) else { return 0 }
        let source = LegacyMigrationSource(reader: legacyReader, localModels: localModels)
        let markers: Set<String>
        do {
            markers = try Set(DataAreaItems.contents(of: area.deletedURL).map { $0.name.lowercased() })
        } catch CocoaError.fileReadNoSuchFile {
            markers = []
        }
        var left = (state.deletionsToCompare?[area.identity] ?? Set(state.completedConversations.keys)).intersection(markers)
        var comparedMs: [String: Int64] = [:]
        var movedCount = 0

        func save() throws {
            try MigrationStateStore.update(at: stateURL) { [left, comparedMs, movedCount] saved in
                guard saved.matchesAreaIdentity(area.identity) else { return }
                // Only these rows were compared. What the old iCloud history has besides them is once it is read again.
                for (id, ms) in comparedMs where saved.completedConversations[id] != nil { saved.completedConversations[id] = ms }
                saved.deletionsToCompare = (saved.deletionsToCompare ?? [:]).merging([area.identity: left]) { $1 }
                guard movedCount > 0 else { return }
                saved.deviceConversationCount = saved.deviceConversationCount.map { $0 + movedCount }
                saved.deviceConversationTotal = saved.deviceConversationTotal.map { $0 + movedCount }
                saved.deletedConversationCount = saved.deletedConversationCount.map { max($0 - movedCount, 0) }
            }
        }

        do {
            for id in left.sorted() {
                guard !Task.isCancelled, currentAreaIdentity() == area.identity else { throw CancellationError() }
                switch ConversationDeletion.readMarker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)) {
                case .notDownloaded, .unreadable:
                    continue
                case .none, .deletedAt(.max):
                    break
                case let .deletedAt(deletedAt):
                    let snapshot: LegacyConversationSnapshot?
                    do {
                        snapshot = try autoreleasepool { try source.conversationSnapshot(for: id, onlyDates: true) }
                    } catch let error as LegacySQLiteError where error.isTemporary {
                        throw error
                    } catch {
                        Logger.database.errorFile("[Migration] deleted conversation \(id) cannot be read: \(error.logCode)")
                        break
                    }
                    guard let snapshot, source.wentOn(snapshot, after: deletedAt, comparedMs: nil) else {
                        let row = snapshot?.conversation
                        if let row, let deletedMs = source.deletedMs(id, isRemoved: row.removed, modified: row.modified), deletedMs > deletedAt {
                            do {
                                try await moveMarker(of: id, to: deletedMs)
                            } catch let error as CancellationError {
                                throw error
                            } catch {
                                Logger.database.errorFile("[Migration] the marker of deleted conversation \(id) cannot be written: \(error.logCode)")
                                continue
                            }
                        }
                        comparedMs[id] = snapshot.map(LegacyMigrationSource.maxModifiedMs) ?? 0
                        break
                    }
                    do {
                        switch try await migrateSingleConversation(id: id) {
                        case .migrated:
                            movedCount += 1
                            Logger.database.infoFile("[Migration] conversation \(id) went on after its delete, moved now")
                        case .notDownloaded: continue
                        case .deleted, .notFoundInLegacyDB, .readOnly: break
                        }
                    } catch let error as LegacySQLiteError where error.isTemporary {
                        throw error
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // It is among those that failed now, and is tried again with them.
                        Logger.database.errorFile("[Migration] conversation \(id) went on after its delete and cannot be moved: \(error.logCode)")
                    }
                }
                left.remove(id)
            }
        } catch {
            try? save()
            throw error
        }
        try save()
        return movedCount
    }

    /// Whether a converted conversation has something for `ConversationDeletion.hasRecords(after:in:)` besides the records the
    /// conversion dates itself, right after the last message. Else its package would be removed again.
    private static func hasMessages(after deletedAt: Int64, in converted: ConvertedConversation) -> Bool {
        var contents = ConversationFileContents.parse(converted.jsonl)
        let made = Set([".select", ".title", ".meta"].map { converted.conversationId.lowercased() + $0 })
        contents.lines.removeAll { $0.id.map(made.contains) ?? false }
        return ConversationDeletion.hasRecords(after: deletedAt, in: contents)
    }

    // MARK: Write & Post-Write Verification Helpers

    /// Finds the package already holding conversation `conversationLowerId` under `root`, whatever creation time its
    /// path was named after (package names end in `-<first 8 of the id>`; the header confirms the id when downloaded).
    static func existingPackageURL(conversationLowerId: String, root: URL) -> URL? {
        let lower = conversationLowerId.lowercased()
        let suffix = "-" + ConversationPackage.shortId(lower)
        for item in FDConvStore.packageItems(root: root)
            where item.url.deletingPathExtension().lastPathComponent.hasSuffix(suffix)
        {
            if item.status == .notDownloaded { return item.url }
            if FDConvStore.conversationId(ofPackage: item.url) == lower { return item.url }
        }
        // One the user renamed.
        return FDConvStore.existingPackage(conversationId: lower, root: root)
    }

    /// Whether an earlier run here converted the conversation, from rows no older than these: when it has no package
    /// anywhere now, the package was removed since.
    private static func hasLostPackage(lowerId: String, maxModifiedMs: Int64, state: MigrationState, area: any DataArea) -> Bool {
        guard state.matchesAreaIdentity(area.identity), let doneMs = state.completedConversations[lowerId] else { return false }
        return doneMs >= maxModifiedMs
    }

    /// Resolves any conflict versions at `targetURL` and returns an existing downloaded small file with a strictly newer
    /// `effectiveModifiedMs` than `modifiedMs` (Ato 5824 H2).
    private static func strictlyNewerSmallFile<T: SmallFilePayload>(
        _: T.Type,
        than modifiedMs: Int64,
        at targetURL: URL,
        in area: any DataArea,
    ) -> T? {
        guard area.status(of: targetURL) == .downloaded else { return nil }
        if !area.conflictVersions(of: targetURL).isEmpty {
            _ = try? SmallFileStore.resolveConflicts(at: targetURL, as: T.self, in: area)
        }
        guard let existingData = try? DataAreaFiles.readIfPresent(targetURL),
              let existing = try? T.decode(from: existingData)
        else { return nil }
        return existing.effectiveModifiedMs > modifiedMs ? existing : nil
    }

    /// The file at `targetURL`; nil when there is none that can be read.
    private static func smallFile<T: SmallFilePayload>(_: T.Type, at targetURL: URL) -> T? {
        (try? DataAreaFiles.readIfPresent(targetURL)).flatMap { try? T.decode(from: $0) }
    }

    /// Writes `payload` to `targetURL` unless an existing downloaded file has a strictly newer `effectiveModifiedMs`
    /// (preserving newer 6.0 edits made on another device). Returns `true` if a strictly newer file was preserved.
    private static func writeSmallFileRespectingNewer<T: SmallFilePayload>(
        _ payload: T,
        to targetURL: URL,
        in area: any DataArea,
    ) throws -> Bool {
        let encoded = try payload.encode()
        if area.status(of: targetURL) == .downloaded {
            if !area.conflictVersions(of: targetURL).isEmpty {
                _ = try? SmallFileStore.resolveConflicts(at: targetURL, as: T.self, in: area)
            }
            if let existingData = try? DataAreaFiles.readIfPresent(targetURL),
               let existing = try? T.decode(from: existingData)
            {
                if existing.effectiveModifiedMs > payload.effectiveModifiedMs {
                    return true
                }
                if existing.effectiveModifiedMs == payload.effectiveModifiedMs, existingData == encoded {
                    return false
                }
            }
        }
        try DataAreaFiles.writeSmallFile(encoded, to: targetURL)
        return false
    }

    private static func datesMatchAtPlistResolution(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (a?, b?): abs(a.timeIntervalSince(b)) < 1.0
        default: false
        }
    }

    private static func verifyCloudModel(
        expected: CloudModelFile,
        expectedSecret: ModelSecret?,
        secretFailed: Bool,
        at url: URL,
        secretStore: SecretStore,
        existingWasNewer: Bool,
    ) throws {
        guard let data = try DataAreaFiles.readIfPresent(url) else {
            throw MigrationVerificationError.fileMissing(url.lastPathComponent)
        }
        let actual: CloudModelFile
        do {
            actual = try CloudModelFile.decode(from: data)
        } catch {
            throw MigrationVerificationError.smallFileDecodeFailed(kind: .model, id: expected.objectId)
        }
        if existingWasNewer {
            guard actual.objectId.lowercased() == expected.objectId.lowercased(),
                  actual.effectiveModifiedMs >= expected.effectiveModifiedMs
            else {
                throw MigrationVerificationError.smallFileFieldMismatch(kind: .model, id: expected.objectId, field: "modifiedMs")
            }
            return
        }
        func requireField(_ ok: Bool, _ name: String) throws {
            guard ok else { throw MigrationVerificationError.smallFileFieldMismatch(kind: .model, id: expected.objectId, field: name) }
        }
        try requireField(actual.objectId == expected.objectId, "objectId")
        try requireField(actual.deviceId == expected.deviceId, "deviceId")
        try requireField(actual.model_identifier == expected.model_identifier, "model_identifier")
        try requireField(actual.model_list_endpoint == expected.model_list_endpoint, "model_list_endpoint")
        try requireField(datesMatchAtPlistResolution(actual.creation, expected.creation), "creation")
        try requireField(datesMatchAtPlistResolution(actual.modified, expected.modified), "modified")
        try requireField(actual.removed == false, "removed")
        try requireField(actual.endpoint == expected.endpoint, "endpoint")
        try requireField(actual.token.isEmpty, "token")
        try requireField(actual.headers.isEmpty, "headers")
        try requireField(actual.bodyFields == expected.bodyFields, "bodyFields")
        try requireField(actual.capabilities == expected.capabilities, "capabilities")
        try requireField(actual.context == expected.context, "context")
        try requireField(actual.response_format == expected.response_format, "response_format")
        try requireField(actual.comment == expected.comment, "comment")
        try requireField(actual.name == expected.name, "name")
        try requireField(actual.modifiedMs == expected.modifiedMs, "modifiedMs")
        try requireField(actual.hasSecret == expected.hasSecret, "hasSecret")

        if let expectedSecret, !secretFailed {
            guard secretStore.readModelSecret(for: expected) == expectedSecret else {
                throw MigrationVerificationError.keychainSecretMismatch(kind: .model, id: expected.objectId)
            }
        }
    }

    private static func verifyMCPServer(
        expected: MCPServerFile,
        expectedHeader: String?,
        secretFailed: Bool,
        at url: URL,
        secretStore: SecretStore,
        existingWasNewer: Bool,
    ) throws {
        guard let data = try DataAreaFiles.readIfPresent(url) else {
            throw MigrationVerificationError.fileMissing(url.lastPathComponent)
        }
        let actual: MCPServerFile
        do {
            actual = try MCPServerFile.decode(from: data)
        } catch {
            throw MigrationVerificationError.smallFileDecodeFailed(kind: .mcp, id: expected.objectId)
        }
        if existingWasNewer {
            guard actual.objectId.lowercased() == expected.objectId.lowercased(),
                  actual.effectiveModifiedMs >= expected.effectiveModifiedMs
            else {
                throw MigrationVerificationError.smallFileFieldMismatch(kind: .mcp, id: expected.objectId, field: "modifiedMs")
            }
            return
        }
        func requireField(_ ok: Bool, _ name: String) throws {
            guard ok else { throw MigrationVerificationError.smallFileFieldMismatch(kind: .mcp, id: expected.objectId, field: name) }
        }
        try requireField(actual.objectId == expected.objectId, "objectId")
        try requireField(actual.deviceId == expected.deviceId, "deviceId")
        try requireField(actual.name == expected.name, "name")
        try requireField(actual.comment == expected.comment, "comment")
        try requireField(actual.type == expected.type, "type")
        try requireField(actual.endpoint == expected.endpoint, "endpoint")
        try requireField(actual.header.isEmpty, "header")
        try requireField(actual.timeout == expected.timeout, "timeout")
        try requireField(actual.isEnabled == expected.isEnabled, "isEnabled")
        try requireField(actual.toolsEnabled == expected.toolsEnabled, "toolsEnabled")
        try requireField(actual.resourcesEnabled == expected.resourcesEnabled, "resourcesEnabled")
        try requireField(actual.templateEnabled == expected.templateEnabled, "templateEnabled")
        try requireField(actual.lastConnected == nil, "lastConnected")
        try requireField(actual.connectionStatus == .disconnected, "connectionStatus")
        try requireField(actual.capabilities == expected.capabilities, "capabilities")
        try requireField(actual.removed == false, "removed")
        try requireField(datesMatchAtPlistResolution(actual.creation, expected.creation), "creation")
        try requireField(datesMatchAtPlistResolution(actual.modified, expected.modified), "modified")
        try requireField(actual.modifiedMs == expected.modifiedMs, "modifiedMs")
        try requireField(actual.hasSecret == expected.hasSecret, "hasSecret")

        if let expectedHeader, !secretFailed {
            guard secretStore.readMCPHeader(for: expected) == expectedHeader else {
                throw MigrationVerificationError.keychainSecretMismatch(kind: .mcp, id: expected.objectId)
            }
        }
    }

    private static func verifyChatTemplate(
        expected: ChatTemplateFile,
        at url: URL,
        existingWasNewer: Bool,
    ) throws {
        guard let data = try DataAreaFiles.readIfPresent(url) else {
            throw MigrationVerificationError.fileMissing(url.lastPathComponent)
        }
        let actual: ChatTemplateFile
        do {
            actual = try ChatTemplateFile.decode(from: data)
        } catch {
            throw MigrationVerificationError.smallFileDecodeFailed(kind: .template, id: expected.fileObjectId)
        }
        if existingWasNewer {
            guard actual.id == expected.id, actual.effectiveModifiedMs >= expected.effectiveModifiedMs else {
                throw MigrationVerificationError.smallFileFieldMismatch(kind: .template, id: expected.fileObjectId, field: "modifiedMs")
            }
            return
        }
        func requireField(_ ok: Bool, _ name: String) throws {
            guard ok else { throw MigrationVerificationError.smallFileFieldMismatch(kind: .template, id: expected.fileObjectId, field: name) }
        }
        try requireField(actual.id == expected.id, "id")
        try requireField(actual.name == expected.name, "name")
        try requireField(actual.avatar == expected.avatar, "avatar")
        try requireField(actual.prompt == expected.prompt, "prompt")
        try requireField(actual.inheritApplicationPrompt == expected.inheritApplicationPrompt, "inheritApplicationPrompt")
        try requireField(actual.deviceId == expected.deviceId, "deviceId")
        try requireField(actual.sortIndex == expected.sortIndex, "sortIndex")
        try requireField(datesMatchAtPlistResolution(actual.creation, expected.creation), "creation")
        try requireField(datesMatchAtPlistResolution(actual.modified, expected.modified), "modified")
        try requireField(actual.modifiedMs == expected.modifiedMs, "modifiedMs")
    }

    /// False when the conversation stays: it went on in 6.0 after it was deleted.
    private static func writeAndVerifyRemovedConversation(
        lowerId: String,
        deletedAt: Int64,
        markerURL: URL,
        packageURL: URL,
    ) throws -> Bool {
        var deletedAt = deletedAt
        // If an earlier offline migration created a package and a later CloudKit pull brought a deletion for it,
        // remove the package unless a device already wrote newer post-delete 6.0 records into it (table 2.13).
        if FDConvStore.packageStatus(of: packageURL) == .downloaded {
            if let data = try? DataAreaFiles.read(ConversationPackage.jsonlURL(package: packageURL)) {
                let contents = ConversationFileContents.parse(data)
                // The conversion dates its own records right after the last message: later than the delete, although nobody
                // went on. The marker covers them too, for the devices that still have the package.
                let made = Set([".select", ".title", ".meta"].map { lowerId + $0 })
                for line in contents.lines where line.id.map(made.contains) ?? false {
                    deletedAt = max(deletedAt, line.timestampMilliseconds ?? deletedAt)
                }
                if ConversationDeletion.hasRecords(after: deletedAt, in: contents) {
                    return false
                }
            }
            try ConversationDeletion.writeMarker(at: markerURL, deletedAt: deletedAt)
            try DataAreaFiles.remove(packageURL)
        } else {
            try ConversationDeletion.writeMarker(at: markerURL, deletedAt: deletedAt)
        }
        guard case .deletedAt? = ConversationDeletion.marker(at: markerURL) else {
            throw MigrationVerificationError.deletionMarkerMissing(markerURL.lastPathComponent)
        }
        return true
    }

    static func writeAndVerifyConversation(
        converted: ConvertedConversation,
        packageURL: URL,
        area: any DataArea,
        existedBefore: Bool,
    ) throws {
        try MigrationTimes.time(.write) {
            if existedBefore {
                _ = try? ConversationConflicts.resolve(package: packageURL, versions: area.versions)
            }
            try DataAreaFiles.writing(packageURL) { actual in
                if existedBefore { try ConversationPackage.keepDamagedFiles(of: actual, attachments: converted.attachments) }
                try ConversationPackage.write(jsonl: converted.jsonl, attachments: converted.attachments, to: actual)
            }
        }
        do {
            try MigrationTimes.time(.check) {
                try verifyConversationPackage(expected: converted, at: packageURL, mergedWithExisting: existedBefore)
            }
        } catch {
            // If we just created a brand-new package and read-back verification failed, remove the broken partial
            // package so a later retry starts cleanly (never remove a pre-existing package!).
            if !existedBefore, FDConvStore.packageStatus(of: packageURL) == .downloaded {
                try? DataAreaFiles.remove(packageURL)
            }
            throw error
        }
    }

    /// Reads back the written `.fdconv` package via `NSFileCoordinator` and verifies header session id, record count,
    /// record content/text, and exact byte equality of every attachment file (table 5).
    public static func verifyConversationPackage(
        expected: ConvertedConversation,
        at packageURL: URL,
        mergedWithExisting: Bool,
    ) throws {
        let readBack = try DataAreaFiles.reading(packageURL) { actual in
            try ConversationPackage.read(package: actual)
        }
        let expectedContents = ConversationFileContents.parse(expected.jsonl)
        let actualContents = ConversationFileContents.parse(readBack.jsonl)
        let convId = expected.conversationId.lowercased()

        guard let actualHeaderId = actualContents.header?.id?.lowercased(), actualHeaderId == convId else {
            throw MigrationVerificationError.conversationHeaderMismatch(
                id: convId,
                expected: convId,
                actual: actualContents.header?.id,
            )
        }

        if mergedWithExisting {
            guard actualContents.lines.count >= expectedContents.lines.count else {
                throw MigrationVerificationError.conversationRecordCountMismatch(
                    id: convId,
                    expected: expectedContents.lines.count,
                    actual: actualContents.lines.count,
                )
            }
        } else {
            guard actualContents.lines.count == expectedContents.lines.count else {
                throw MigrationVerificationError.conversationRecordCountMismatch(
                    id: convId,
                    expected: expectedContents.lines.count,
                    actual: actualContents.lines.count,
                )
            }
        }

        var actualById: [String: ConversationLine] = [:]
        for line in actualContents.lines {
            if let id = line.id {
                actualById[id] = line
            }
        }

        for expectedLine in expectedContents.lines {
            guard let recordId = expectedLine.id else { continue }
            guard let actualLine = actualById[recordId] else {
                throw MigrationVerificationError.conversationRecordMissing(id: convId, recordId: recordId)
            }
            if !mergedWithExisting {
                guard actualLine.json == expectedLine.json else {
                    throw MigrationVerificationError.conversationRecordMismatch(id: convId, recordId: recordId)
                }
            } else {
                // In a merged package, an existing 6.0 record may legitimately have a newer revision or erasure.
                if actualLine.json != expectedLine.json {
                    let actualRev = actualLine.rev ?? .min
                    let expectedRev = expectedLine.rev ?? .min
                    let superseded = actualLine.isErased || actualRev >= expectedRev
                    guard superseded else {
                        throw MigrationVerificationError.conversationRecordMismatch(id: convId, recordId: recordId)
                    }
                }
            }
        }

        // Their messages were deleted in 6.0 long ago.
        let expired = AttachmentCleanup.expired(in: actualContents, of: packageURL)
        for (name, expectedBytes) in expected.attachments where !(mergedWithExisting && expired.contains(name)) {
            guard let actualBytes = readBack.attachments[name] else {
                throw MigrationVerificationError.conversationAttachmentMissing(id: convId, fileName: name)
            }
            guard actualBytes == expectedBytes else {
                throw MigrationVerificationError.conversationAttachmentBytesMismatch(id: convId, fileName: name)
            }
        }
    }

    private func recordFailure(
        kind: MigrationItemKind,
        id: String,
        title: String,
        error: Error,
        isOnlyInHistory: Bool? = nil,
        state: inout MigrationState,
        writer: MigrationCheckpointWriter,
        configuration: Configuration,
    ) {
        let failKey = MigrationState.failureKey(kind: kind, id: id)
        let attempts = (state.failedItems[failKey]?.attempts ?? 0) + (configuration.failuresBefore.contains(failKey) ? 0 : 1)
        let nowMs = ConversationTimestamp.milliseconds(of: Date())
        state.failedItems[failKey] = MigrationFailureRecord(
            kind: kind,
            id: id,
            title: title,
            attempts: attempts,
            lastError: error.localizedDescription,
            lastAttemptMs: nowMs,
            isOnlyInLegacyHistory: isOnlyInHistory ?? state.failedItems[failKey]?.isOnlyInLegacyHistory,
        )
        writer.recordFailureKey(failKey)
        Logger.database.errorFile("[Migration] failed \(kind.rawValue) \(id) (attempt \(attempts)): \(error.logCode)")
        _ = try? writer.flushNow(state: state)
    }
}

private final class MigrationReaderBox: @unchecked Sendable {
    let reader: any LegacyDatabaseReading
    init(_ reader: any LegacyDatabaseReading) { self.reader = reader }
}
