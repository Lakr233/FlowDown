import Foundation

// MARK: - Legacy Rows

/// A value copy of one `Conversation` row.
public struct LegacyConversationRow: Hashable, Sendable {
    public var objectId: String
    public var title: String
    public var creation: Date
    public var icon: Data
    public var isFavorite: Bool
    public var shouldAutoRename: Bool
    public var removed: Bool
    public var modified: Date

    public init(objectId: String, title: String = "", creation: Date, icon: Data = Data(), isFavorite: Bool = false, shouldAutoRename: Bool = true, removed: Bool = false, modified: Date) {
        self.objectId = objectId
        self.title = title
        self.creation = creation
        self.icon = icon
        self.isFavorite = isFavorite
        self.shouldAutoRename = shouldAutoRename
        self.removed = removed
        self.modified = modified
    }
}

/// A value copy of one `Message` row, removed rows included.
public struct LegacyMessageRow: Hashable, Sendable {
    public var objectId: String
    public var creation: Date
    public var modified: Date
    /// `Message.Role` raw value.
    public var role: String
    public var thinkingDuration: Double
    public var reasoningContent: String
    public var isThinkingFold: Bool
    public var document: String
    public var webSearchStatus: Message.WebSearchStatus
    public var toolStatus: Message.ToolStatus
    public var removed: Bool
    public var metadata: Data?

    public init(
        objectId: String, creation: Date, modified: Date, role: String, thinkingDuration: Double = 0, reasoningContent: String = "",
        isThinkingFold: Bool = false, document: String = "", webSearchStatus: Message.WebSearchStatus = .init(),
        toolStatus: Message.ToolStatus = .init(), removed: Bool = false, metadata: Data? = nil,
    ) {
        self.objectId = objectId
        self.creation = creation
        self.modified = modified
        self.role = role
        self.thinkingDuration = thinkingDuration
        self.reasoningContent = reasoningContent
        self.isThinkingFold = isThinkingFold
        self.document = document
        self.webSearchStatus = webSearchStatus
        self.toolStatus = toolStatus
        self.removed = removed
        self.metadata = metadata
    }
}

/// A value copy of one `Attachment` row. `data`, `deviceId` are not migrated.
public struct LegacyAttachmentRow: Hashable, Sendable {
    public var objectId: String
    public var messageId: String
    public var type: String
    public var name: String
    public var storageSuffix: String
    public var previewImageData: Data
    public var imageRepresentation: Data
    public var representedDocument: String
    public var removed: Bool
    public var creation: Date
    public var modified: Date
    /// The row's SQLite `rowid`: the order the rows went into this device's database. `attachment(for:)` orders a
    /// message's attachments by `creation` only, so rows with the same time come out in this order today, and the file
    /// keeps it (Ato 5332). Rows that synced in another order have other rowids on another device, as they show today.
    public var rowId: Int64

    public init(
        objectId: String, messageId: String, type: String, name: String = "", storageSuffix: String = "", previewImageData: Data = Data(),
        imageRepresentation: Data = Data(), representedDocument: String = "", removed: Bool = false, creation: Date, modified: Date, rowId: Int64 = 0,
    ) {
        self.objectId = objectId
        self.messageId = messageId
        self.type = type
        self.name = name
        self.storageSuffix = storageSuffix
        self.previewImageData = previewImageData
        self.imageRepresentation = imageRepresentation
        self.representedDocument = representedDocument
        self.removed = removed
        self.creation = creation
        self.modified = modified
        self.rowId = rowId
    }
}

public struct LegacyConversationSnapshot: Sendable {
    public var conversation: LegacyConversationRow
    /// Every message row of the conversation, removed rows included, in any order.
    public var messages: [LegacyMessageRow]
    /// Every attachment row of those messages, removed rows included.
    public var attachments: [LegacyAttachmentRow]

    public init(conversation: LegacyConversationRow, messages: [LegacyMessageRow], attachments: [LegacyAttachmentRow]) {
        self.conversation = conversation
        self.messages = messages
        self.attachments = attachments
    }
}

/// What a model id resolves to on this device. Only names and hosts, never credentials.
public struct LegacyModelInfo: Hashable, Sendable {
    /// pi `model`: the model name.
    public var model: String
    /// pi `provider`: the endpoint host, or `local` for on-device models.
    public var provider: String
    /// pi `api`: `openai-completions`, `openai-responses`, or empty for local models.
    public var api: String

    public init(model: String, provider: String, api: String) {
        self.model = model
        self.provider = provider
        self.api = api
    }

    public static let localProvider = "local"
}

public struct ConvertedConversation: Sendable {
    public let conversationId: String
    public let creationMilliseconds: Int64
    /// `yyyy-MM/yyyy-MM-dd/HH-mm-ss-<id8>.fdconv`.
    public let relativePath: String
    /// Empty when the conversation was removed: no package, only the `Deleted/<id>` marker.
    public let jsonl: Data
    /// `<sha256>.<ext>` → bytes.
    public let attachments: [String: Data]
    public let isDeleted: Bool

    public func write(toRoot root: URL) throws {
        if isDeleted {
            let marker = ConversationPackage.deletedMarkerURL(root: root, conversationId: conversationId)
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: marker, options: .atomic)
            return
        }
        try ConversationPackage.write(jsonl: jsonl, attachments: attachments, to: root.appendingPathComponent(relativePath, isDirectory: true))
    }
}

// MARK: - Domain Model Adapters & Snapshot Errors

public extension LegacyConversationRow {
    init(_ conversation: Conversation) {
        self.init(
            objectId: conversation.objectId, title: conversation.title, creation: conversation.creation, icon: conversation.icon,
            isFavorite: conversation.isFavorite, shouldAutoRename: conversation.shouldAutoRename, removed: conversation.removed,
            modified: conversation.modified,
        )
    }
}

public extension LegacyMessageRow {
    init(_ message: Message) {
        self.init(
            objectId: message.objectId, creation: message.creation, modified: message.modified, role: message.role.rawValue,
            thinkingDuration: message.thinkingDuration, reasoningContent: message.reasoningContent, isThinkingFold: message.isThinkingFold,
            document: message.document, webSearchStatus: message.webSearchStatus, toolStatus: message.toolStatus, removed: message.removed,
            metadata: message.metadata,
        )
    }
}

public extension LegacyAttachmentRow {
    /// `rowId`: the row's SQLite rowid, which `Attachment` does not carry (it orders attachments with the same time).
    init(_ attachment: Attachment, rowId: Int64) {
        self.init(
            objectId: attachment.objectId, messageId: attachment.messageId, type: attachment.type, name: attachment.name,
            storageSuffix: attachment.storageSuffix, previewImageData: attachment.previewImageData,
            imageRepresentation: attachment.imageRepresentation, representedDocument: attachment.representedDocument,
            removed: attachment.removed, creation: attachment.creation, modified: attachment.modified, rowId: rowId,
        )
    }
}

/// A legacy row the snapshot cannot read completely. The snapshot throws instead of leaving the row (or the field) out:
/// a conversation converted from partial rows would still be a valid file, and the missing messages would be lost.
public enum LegacySnapshotError: Error, Equatable, CustomStringConvertible {
    case unreadableDate(table: String, objectId: String, column: String)
    case undecodableColumn(table: String, objectId: String, column: String)

    public var description: String {
        switch self {
        case let .unreadableDate(table, objectId, column): "\(table) \(objectId): \(column) is not a date"
        case let .undecodableColumn(table, objectId, column): "\(table) \(objectId): \(column) does not decode"
        }
    }
}

// MARK: - Converter

/// Converts one legacy conversation (5.x SQLite rows) into `.fdconv` package bytes, as mapping v2 sections 2–5 and 7-2 say.
/// The output depends only on the rows: the same rows give the same bytes on every device.
public enum LegacyConversationConverter {
    public typealias ModelLookup = (String) -> LegacyModelInfo?

    enum Key {
        static let promptTimestamp = "prompt_timestamp"
        static let previousVersions = "previous_versions"
        static let versionCreatedAt = "version_created_at"
        static let modelId = "model_id"
        static let toolRequest = "tool_request"
        static let toolCallGroup = "tool_call_group"
        static let toolCallIndex = "tool_call_index"
        static let toolExtraFields = "tool_extra_fields"
        static let modelOutput = "model_output"
        static let placeholderDocument = "placeholder_document"
        static let attachmentHolder = "attachment_holder"
    }

    enum Role {
        static let user = "user"
        static let userAttachmentHint = "userAttachmentHint"
        static let assistant = "assistant"
        static let system = "system"
        static let hint = "hint"
        static let webSearch = "webSearch"
        static let toolHint = "toolHint"
    }

    /// Texts the app uses today (`ModelToolOutput.emptyModelText`, the web search replay, the interrupted call).
    public enum LegacyText {
        public static let emptyToolOutput = "Tool executed successfully with no output"
        public static let emptySearchOutput = "Search completed with no results"
        public static let interruptedToolCall = "Tool call was interrupted."
        public static let errorPrefix = "```error\n"
        public static let legacyErrorPrefix = "```\n"
    }

    static let toolStateRunning = 0
    static let toolStateFailed = 2

    /// Localized 5.x auto-generated placeholder texts written onto generated-image holder rows and image-only
    /// assistant replies across all FlowDown localizations (plus `zh-Hant` defensively).
    static let singleGeneratedImagePlaceholders: Set<String> = [
        "Received an image",
        "收到一张图片",
        "收到一張圖片",
        "画像を受信しました",
        "이미지를 받았습니다",
        "Ein Bild erhalten",
        "Une image reçue",
        "Se recibió una imagen",
    ]

    private static let pluralGeneratedImagePlaceholderPatterns: [NSRegularExpression] = [
        #"^Received \d+ images\.$"#,
        #"^收到 \d+ 张图像。$"#,
        #"^收到 \d+ 張圖像。$"#,
        #"^\d+ 枚の画像を受信しました。$"#,
        #"^이미지 \d+개를 받았습니다\.$"#,
        #"^\d+ Bilder empfangen\.$"#,
        #"^\d+ images reçues\.$"#,
        #"^Se recibieron \d+ imágenes\.$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    public static func isGeneratedImagePlaceholder(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if singleGeneratedImagePlaceholders.contains(trimmed) { return true }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return pluralGeneratedImagePlaceholderPatterns.contains { $0.firstMatch(in: trimmed, range: range) != nil }
    }

    // MARK: Row Analysis

    struct ToolRequestValue {
        let id: String
        let name: String
        let args: String
    }

    struct PreviousVersion {
        let id: String
        let document: String
        let reasoningContent: String
        let thinkingDuration: Double
        let createdAt: Double
    }

    final class RowInfo {
        let row: LegacyMessageRow
        let recordId: String
        let ms: Int64
        let modifiedMs: Int64
        let metadata: [String: ConversationJSON]?
        /// The group from the row's own metadata, or (removed tool rows with cleared metadata) by position.
        var group: String?
        var groupByPosition = false

        init(_ row: LegacyMessageRow) {
            self.row = row
            recordId = row.objectId.lowercased()
            ms = ConversationTimestamp.milliseconds(of: row.creation)
            modifiedMs = ConversationTimestamp.milliseconds(of: row.modified)
            metadata = row.metadata.flatMap { try? ConversationJSON.parse($0) }?.objectValue
            group = metadata?[Key.toolCallGroup]?.stringValue.flatMap(LegacyConversationConverter.nilIfEmpty)
        }

        var role: String { row.role }
        var removed: Bool { row.removed }
        func string(_ key: String) -> String? { metadata?[key]?.stringValue }

        var isHolder: Bool {
            switch metadata?[Key.attachmentHolder] {
            case .bool(true), .int(1): true
            default: false
            }
        }

        /// `decodeToolRequestFromToolMessage`: `{id, name, args}`, all strings.
        var toolRequest: ToolRequestValue? {
            guard let object = metadata?[Key.toolRequest]?.objectValue,
                  let id = object["id"]?.stringValue, let name = object["name"]?.stringValue, let args = object["args"]?.stringValue
            else { return nil }
            return ToolRequestValue(id: id, name: name, args: args)
        }

        var toolCallIndex: Int64 { metadata?[Key.toolCallIndex]?.int64Value ?? Int64(Int.max) }

        var isPlaceholder: Bool { string(Key.placeholderDocument) == row.document }

        /// `previousVersions(of:)`: all or nothing, as `JSONDecoder` decodes `[AssistantReplyVersion]`.
        var previousVersions: [PreviousVersion] {
            guard role == Role.assistant, let items = metadata?[Key.previousVersions]?.arrayValue else { return [] }
            var result: [PreviousVersion] = []
            for item in items {
                guard let id = item["id"]?.stringValue, let document = item["document"]?.stringValue,
                      let reasoning = item["reasoningContent"]?.stringValue, let duration = item["thinkingDuration"]?.doubleValue,
                      let createdAt = item["createdAt"]?.doubleValue
                else { return [] }
                result.append(PreviousVersion(id: id, document: document, reasoningContent: reasoning, thinkingDuration: duration, createdAt: createdAt))
            }
            return result
        }
    }

    /// `String.nilIfEmpty` in the app: trimmed, nil when nothing is left.
    static func nilIfEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `ReplyErrorDocument.description(in:isStreaming: false)`.
    public static func errorDescription(in document: String) -> String? {
        let trimmed = document.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: Substring
        if trimmed.hasPrefix(LegacyText.errorPrefix) { body = trimmed.dropFirst(LegacyText.errorPrefix.count) }
        else if trimmed.hasPrefix(LegacyText.legacyErrorPrefix) { body = trimmed.dropFirst(LegacyText.legacyErrorPrefix.count) }
        else { return nil }
        return body.contains("```") ? nil : nilIfEmpty(String(body))
    }

    static func thinkingMilliseconds(_ seconds: Double) -> Int64? {
        guard ConversationTimestamp.isPossible(seconds), seconds != 0 else { return nil }
        return Int64((seconds * 1000).rounded())
    }

    /// Assigns removed tool rows whose metadata was cleared to the group they sit in (Ato 5186 point 2): after that
    /// group's first row and before the first later row of another turn or group (a user row that is not one of the
    /// group's holders, or an assistant row outside the group). Removed user rows cannot be told apart (holder or
    /// not) and are ignored. A removed tool row outside every group stays a legacy row without a group.
    static func assignGroupsByPosition(_ rows: [RowInfo]) {
        var open: String?
        for info in rows {
            if let group = info.group, !info.groupByPosition {
                open = group
                continue
            }
            switch info.role {
            case Role.user:
                if !info.removed, !info.isHolder { open = nil }
            case Role.assistant:
                open = nil
            case Role.toolHint where info.removed && info.metadata == nil:
                if let open {
                    info.group = open
                    info.groupByPosition = true
                }
            default:
                break
            }
        }
    }

    // MARK: Convert

    public static func convert(_ snapshot: LegacyConversationSnapshot, models: @escaping ModelLookup) throws -> ConvertedConversation {
        try convert(snapshot, models: models, encode: ConversationLine.init(encoding:))
    }

    /// `encode` writes every record's line (tests make one record fail to check that the whole conversation does).
    static func convert(_ snapshot: LegacyConversationSnapshot, models: @escaping ModelLookup, encode: @escaping (ConversationEntry) throws -> ConversationLine) throws -> ConvertedConversation {
        let conversation = snapshot.conversation
        let conversationId = conversation.objectId.lowercased()
        let creationMs = ConversationTimestamp.milliseconds(of: conversation.creation)
        let relativePath = ConversationPackage.relativePath(conversationId: conversationId, creationMilliseconds: creationMs)
        if conversation.removed {
            return ConvertedConversation(conversationId: conversationId, creationMilliseconds: creationMs, relativePath: relativePath, jsonl: Data(), attachments: [:], isDeleted: true)
        }
        var builder = Builder(conversationId: conversationId, models: models, encode: encode)
        try builder.build(snapshot)
        let header = PISessionHeader(id: conversationId, timestamp: ConversationTimestamp.string(milliseconds: creationMs))
        let contents = try ConversationFileContents(header: ConversationLine(encoding: header), lines: ConversationMerge.ordered(builder.lines))
        return ConvertedConversation(
            conversationId: conversationId, creationMilliseconds: creationMs, relativePath: relativePath,
            jsonl: contents.serialized(), attachments: builder.files, isDeleted: false,
        )
    }

    struct Builder {
        let conversationId: String
        let models: ModelLookup
        let encode: (ConversationEntry) throws -> ConversationLine
        var lines: [ConversationLine] = []
        var files: [String: Data] = [:]
        var usedIds: Set<String> = []
        /// Last record of the chain: (id, timestamp ms).
        var chainEnd: (id: String, ms: Int64)?
        var recordTimes: [String: Int64] = [:]
        /// Records that hold a group's calls in a place the converter guessed, by how sure the guess is. A synthesized
        /// `<group>.call`, the stand-in for a reply this device does not have, sits where the reply would be: it maps to
        /// its own `fd.pts` (see `parentTime`). A deleted reply taken for the group's owner by position (its metadata
        /// cleared) may be a turn too early: in `guessedOwners`.
        var standIns: [String: Int64?] = [:]
        var guessedOwners: Set<String> = []

        init(conversationId: String, models: @escaping ModelLookup, encode: @escaping (ConversationEntry) throws -> ConversationLine) {
            self.conversationId = conversationId
            self.models = models
            self.encode = encode
        }

        /// `fd.pts` of a record hung on `parent`: the parent's time, except under a record that holds a group's calls in a
        /// guessed place. The group's first row then ranks below the version of a device that has the reply (whose
        /// `fd.pts` is the reply's time), so when the rows are otherwise the same the results hang under the real reply:
        /// - under a stand-in `<group>.call` it gets the stand-in's own `fd.pts` (the time of the record before it);
        /// - under a guessed owner it gets none, so it also ranks below a stand-in, which sits at least as far down.
        /// The stand-in and the guessed owner keep their calls (and their own `fd.pts`): whichever version of the group's
        /// rows wins, the record they hang under holds their calls. One left with no results is a hollow assistant,
        /// neither shown nor sent (`ConversationTree.isCallOnly`).
        func parentTime(_ parent: (id: String, ms: Int64)?) -> Int64? {
            guard let parent, !guessedOwners.contains(parent.id) else { return nil }
            if let place = standIns[parent.id] { return place }
            return parent.ms
        }

        struct Group {
            var owner: RowInfo?
            /// A removed assistant row of the group, used when no live row owns it: it is erased with the group's calls
            /// kept, as deleting an assistant does, so the results hang under the same record on every device.
            var removedOwner: RowInfo?
            var calls: [RowInfo] = []
            var toolRows: [RowInfo] = []
            var earliest: RowInfo?
        }

        mutating func build(_ snapshot: LegacyConversationSnapshot) throws {
            let rows = snapshot.messages.map(RowInfo.init).sorted { lhs, rhs in
                lhs.row.creation != rhs.row.creation ? lhs.row.creation < rhs.row.creation : lhs.recordId.utf8.lexicographicallyPrecedes(rhs.recordId.utf8)
            }
            assignGroupsByPosition(rows)

            var attachmentsByMessage: [String: [LegacyAttachmentRow]] = [:]
            for attachment in snapshot.attachments { attachmentsByMessage[attachment.messageId, default: []].append(attachment) }

            func orderedActiveAttachments(for messageId: String) -> [LegacyAttachmentRow] {
                (attachmentsByMessage[messageId] ?? []).filter { !$0.removed }.sorted { lhs, rhs in
                    if lhs.creation != rhs.creation { return lhs.creation < rhs.creation }
                    if lhs.rowId != rhs.rowId { return lhs.rowId < rhs.rowId }
                    return lhs.objectId.utf8.lexicographicallyPrecedes(rhs.objectId.utf8)
                }
            }

            // Structure from every row (removed ones included); content only from rows that are not removed.
            var groups: [String: Group] = [:]
            for info in rows {
                guard let group = info.group else { continue }
                var value = groups[group] ?? Group()
                if value.earliest == nil { value.earliest = info }
                switch info.role {
                case Role.assistant where !info.removed:
                    if value.owner == nil { value.owner = info }
                case Role.assistant:
                    if value.removedOwner == nil { value.removedOwner = info }
                case Role.toolHint:
                    value.toolRows.append(info)
                    if !info.removed, info.toolRequest != nil { value.calls.append(info) }
                default:
                    break
                }
                groups[group] = value
            }
            // A removed assistant whose metadata the launch clean-up cleared still owns the group that starts right after it.
            for (index, info) in rows.enumerated() where index > 0 {
                guard let group = info.group, var value = groups[group], value.owner == nil, value.removedOwner == nil, value.earliest === info else { continue }
                let previous = rows[index - 1]
                guard previous.role == Role.assistant, previous.removed, previous.metadata == nil, previous.group == nil else { continue }
                previous.group = group
                previous.groupByPosition = true
                value.removedOwner = previous
                value.earliest = previous
                groups[group] = value
            }
            // Only a group with no assistant row at all on this device gets a synthesized `<group>.call`.
            var syntheticGroupCallBefore: [String: String] = [:]
            for (group, value) in groups where value.owner == nil && value.removedOwner == nil && !value.calls.isEmpty {
                if let earliest = value.earliest { syntheticGroupCallBefore[earliest.recordId] = group }
            }

            // 6.0 assistant/tool native attachments migration pre-pass:
            // Fold active 5.x `attachment_holder` user rows into their owning `toolResult` or `assistant` record
            // (or convert orphan image holders into standalone `assistant` records) so no right-side user bubble remains.
            var foldedHolderIds: Set<String> = []
            var standaloneAssistantHolderIds: Set<String> = []
            var mergedToolAttachments: [String: [LegacyAttachmentRow]] = [:]
            var mergedAssistantAttachments: [String: [LegacyAttachmentRow]] = [:]
            var hasMergedGeneratedImages: Set<String> = []
            var mergedRev: [String: Int64] = [:]

            func recordMergedRev(_ targetId: String, base: Int64, incoming: Int64) {
                mergedRev[targetId] = max(mergedRev[targetId] ?? base, incoming)
            }

            func precedingNonFoldedRow(before index: Int) -> RowInfo? {
                for j in stride(from: index - 1, through: 0, by: -1) {
                    let candidate = rows[j]
                    if foldedHolderIds.contains(candidate.recordId) { continue }
                    return candidate
                }
                return nil
            }

            for (index, info) in rows.enumerated() where info.role == Role.user && !info.removed && info.isHolder {
                let allAttachments = attachmentsByMessage[info.row.objectId] ?? []
                let activeAttachments = orderedActiveAttachments(for: info.row.objectId)
                let holderRev = allAttachments.reduce(info.modifiedMs) { max($0, ConversationTimestamp.milliseconds(of: $1.modified)) }

                // 1. Grouped tool attachment holder: fold into closest preceding (or last) active toolHint with toolRequest in the same group.
                if let group = info.group {
                    let target = rows[..<index].reversed().first {
                        $0.role == Role.toolHint && !$0.removed && $0.group == group && $0.toolRequest != nil
                    } ?? rows.reversed().first {
                        $0.role == Role.toolHint && !$0.removed && $0.group == group && $0.toolRequest != nil
                    }
                    if let target {
                        mergedToolAttachments[target.recordId, default: []] += activeAttachments
                        recordMergedRev(target.recordId, base: target.modifiedMs, incoming: holderRev)
                        foldedHolderIds.insert(info.recordId)
                        continue
                    }
                    // Group has no active toolResult (e.g. all tool rows deleted or legacySteps): fold into preceding active assistant or emit standalone assistant.
                    if let prev = precedingNonFoldedRow(before: index),
                       !prev.removed,
                       (prev.role == Role.assistant || standaloneAssistantHolderIds.contains(prev.recordId))
                    {
                        mergedAssistantAttachments[prev.recordId, default: []] += activeAttachments
                        recordMergedRev(prev.recordId, base: prev.modifiedMs, incoming: holderRev)
                        foldedHolderIds.insert(info.recordId)
                    } else if !activeAttachments.isEmpty {
                        standaloneAssistantHolderIds.insert(info.recordId)
                        mergedAssistantAttachments[info.recordId, default: []] += activeAttachments
                        recordMergedRev(info.recordId, base: info.modifiedMs, incoming: holderRev)
                    } else {
                        foldedHolderIds.insert(info.recordId)
                    }
                    continue
                }

                // 2. Pre-#497 ungrouped tool attachment holder: immediately preceded (skipping earlier folded holders)
                // by a non-removed toolHint/webSearch with toolRequest, and not matching generated-image placeholder text.
                let previous = precedingNonFoldedRow(before: index)
                if !LegacyConversationConverter.isGeneratedImagePlaceholder(info.row.document),
                   let previous, !previous.removed,
                   (previous.role == Role.toolHint || previous.role == Role.webSearch),
                   previous.toolRequest != nil
                {
                    mergedToolAttachments[previous.recordId, default: []] += activeAttachments
                    recordMergedRev(previous.recordId, base: previous.modifiedMs, incoming: holderRev)
                    foldedHolderIds.insert(info.recordId)
                    continue
                }

                // 3. Generated-image holder: merge into immediately preceding active assistant (or standalone assistant).
                if let previous, !previous.removed,
                   (previous.role == Role.assistant || standaloneAssistantHolderIds.contains(previous.recordId))
                {
                    mergedAssistantAttachments[previous.recordId, default: []] += activeAttachments
                    hasMergedGeneratedImages.insert(previous.recordId)
                    recordMergedRev(previous.recordId, base: previous.modifiedMs, incoming: holderRev)
                    foldedHolderIds.insert(info.recordId)
                } else if !activeAttachments.isEmpty {
                    standaloneAssistantHolderIds.insert(info.recordId)
                    mergedAssistantAttachments[info.recordId, default: []] += activeAttachments
                    recordMergedRev(info.recordId, base: info.modifiedMs, incoming: holderRev)
                } else {
                    foldedHolderIds.insert(info.recordId)
                }
            }

            var replies: [(info: RowInfo, recordId: String)] = []
            for info in rows {
                if let group = syntheticGroupCallBefore[info.recordId], let value = groups[group] {
                    try appendGroupCall(group: group, value, time: info.ms - 1)
                }
                if foldedHolderIds.contains(info.recordId) { continue }
                let rev = info.modifiedMs
                switch info.role {
                case Role.system:
                    if info.removed {
                        appendErased(info, message: ["role": .string("system")])
                        continue
                    }
                    try append(id: info.recordId, ms: info.ms, rev: rev, body: .message(.system(PISystemMessage(content: .text(info.row.document), timestamp: info.ms))))
                case Role.user:
                    let attachments = attachmentsByMessage[info.row.objectId] ?? []
                    let userRev = attachments.reduce(rev) { max($0, ConversationTimestamp.milliseconds(of: $1.modified)) }
                    if info.removed {
                        appendErased(info, rev: userRev, message: ["role": .string("user")])
                        continue
                    }
                    if standaloneAssistantHolderIds.contains(info.recordId) {
                        let extraAttachments = mergedAssistantAttachments[info.recordId] ?? orderedActiveAttachments(for: info.row.objectId)
                        let blocks = extraAttachments.compactMap { attachmentBlock($0) }
                        let assistantRev = max(userRev, mergedRev[info.recordId] ?? userRev)
                        let message = PIAssistantMessage(
                            content: blocks, api: "", provider: "", model: "",
                            stopReason: "stop", errorMessage: nil, timestamp: info.ms, fd: nil,
                        )
                        try append(id: info.recordId, ms: info.ms, rev: assistantRev, body: .message(.assistant(message)))
                        continue
                    }
                    try appendUser(info, attachments: attachments.filter { !$0.removed }, rev: userRev)
                case Role.assistant:
                    if info.removed {
                        // The erased stub keeps the model when the row still says which (pi reads it, see ConversationErasure).
                        let model = modelInfo(info.string(Key.modelId))
                        var message: [String: ConversationJSON] = [
                            "role": .string("assistant"), "api": .string(model.api), "provider": .string(model.provider), "model": .string(model.model),
                        ]
                        var keepsCalls = false
                        if let name = info.group, let value = groups[name], value.owner == nil, value.removedOwner === info, !value.calls.isEmpty {
                            // The deleted reply owned the group: its calls, rebuilt from the tool rows, stay on the erased
                            // record, as when a reply is deleted today. The results hang under this record on every device,
                            // so a device that kept the reply merges with this one without a fork. A device missing some of
                            // the tool rows rebuilds fewer calls: its copy loses to one with more (`ConversationMerge`).
                            message["content"] = try .array(callBlocks(value.calls).map { try ConversationJSONCoding.encode($0) })
                            message["fd"] = .object(["toolCallGroup": .string(name)])
                            keepsCalls = true
                        }
                        appendErased(info, message: message, keepToolCalls: keepsCalls)
                        // Owner by position only (metadata cleared): a guess, which is wrong when the rows between it and
                        // the group (the next turn and the real reply) never reached this device. The group's first row
                        // then hangs on it without `fd.pts` (`parentTime`): a device with the real reply, or with a
                        // stand-in further down, wins with that row, and this reply, left without results, is hollow. It
                        // keeps its calls, so the rows that hang on it in the merge always find them: against the same
                        // deletion from a device with fewer of the group's rows (fewer calls, or none and the model), the
                        // version with more calls wins (`ConversationMerge.keptCallCount`).
                        if keepsCalls, info.groupByPosition { guessedOwners.insert(info.recordId) }
                        continue
                    }
                    let group = info.group.flatMap { groups[$0] }
                    let owns = group?.owner === info
                    let calls = owns ? group!.calls : []
                    let groupRev = owns ? group!.toolRows.reduce(rev) { max($0, $1.modifiedMs) } : rev
                    let assistantRev = max(groupRev, mergedRev[info.recordId] ?? groupRev)
                    try appendAssistant(
                        info, calls: calls, groupName: owns ? info.group : nil,
                        attachments: mergedAssistantAttachments[info.recordId] ?? [],
                        clearImagePlaceholder: hasMergedGeneratedImages.contains(info.recordId),
                        rev: assistantRev,
                    )
                    replies.append((info, info.recordId))
                case Role.hint, Role.userAttachmentHint:
                    if info.removed {
                        appendErased(info, type: ConversationFileFormat.EntryType.custom, extra: ["customType": .string(ConversationFileFormat.CustomType.hint)])
                        continue
                    }
                    var data: [String: ConversationJSON] = ["text": .string(info.row.document)]
                    if info.role == Role.userAttachmentHint { data["kind"] = .string("legacyAttachment") }
                    try append(id: info.recordId, ms: info.ms, rev: rev, body: .custom(customType: ConversationFileFormat.CustomType.hint, data: .object(data)))
                case Role.toolHint:
                    try appendToolRow(
                        info, grouped: info.group != nil,
                        attachments: mergedToolAttachments[info.recordId] ?? [],
                        rev: max(rev, mergedRev[info.recordId] ?? rev),
                    )
                case Role.webSearch:
                    try appendToolRow(
                        info, grouped: false,
                        attachments: mergedToolAttachments[info.recordId] ?? [],
                        rev: max(rev, mergedRev[info.recordId] ?? rev),
                    )
                default:
                    continue
                }
            }
            var wroteVersion = false
            var latestVersion: Int64 = .min
            for (info, replyId) in replies {
                // Versions are siblings of the reply: same parent, which is nil when the reply is the first record.
                guard let replyLine = lines.first(where: { $0.id == replyId }) else { continue }
                let parent = replyLine.parentId
                let parentEnd = parent.flatMap { id in recordTimes[id].map { (id: id, ms: $0) } }
                for version in info.previousVersions {
                    let id = version.id.lowercased()
                    guard usedIds.insert(id).inserted else { continue }
                    let ms = ConversationTimestamp.milliseconds(of: Date(timeIntervalSince1970: version.createdAt / 1000.0))
                    var content: [PIContentBlock] = []
                    if !version.reasoningContent.isEmpty { content.append(.thinking(PIThinkingContent(thinking: version.reasoningContent))) }
                    if !version.document.isEmpty { content.append(.text(PITextContent(text: version.document))) }
                    let message = PIAssistantMessage(
                        content: content, api: "", provider: "", model: "",
                        stopReason: errorDescription(in: version.document) != nil ? "error" : "stop",
                        errorMessage: errorDescription(in: version.document), timestamp: ms,
                        fd: MessageFD(thinkingMs: thinkingMilliseconds(version.thinkingDuration), versionOf: replyId),
                    )
                    let entry = ConversationEntry(
                        id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: ms),
                        fd: EntryFD(rev: info.modifiedMs, pts: parentTime(parentEnd)), body: .message(.assistant(message)),
                    )
                    // A record that does not encode fails the conversation instead of leaving the file a record short.
                    try lines.append(encode(entry))
                    recordTimes[id] = ms
                    wroteVersion = true
                    latestVersion = max(latestVersion, ms)
                }
            }
            if wroteVersion, let end = chainEnd {
                // No `fd.rev`: between devices only `fd.pts` (the time of the chain end it hangs on) decides, so the
                // select of the longer chain wins and stays the leaf. A rev from the rows' modified times would let a
                // device that misses the newest rows win with a later edit elsewhere, and leave a fake fork.
                // 1 ms after the chain end and after every version: a version dated later than the last row (its
                // `createdAt` comes from metadata) would otherwise be the latest entry, and so the leaf.
                try append(
                    id: conversationId + ".select", ms: max(end.ms, latestVersion) + 1, rev: nil,
                    body: .custom(customType: ConversationFileFormat.CustomType.select, data: nil),
                )
            }
            let conversation = snapshot.conversation
            let conversationRev = ConversationTimestamp.milliseconds(of: conversation.modified)
            let creationMs = ConversationTimestamp.milliseconds(of: conversation.creation)
            // They are as old as the last change 5.x made to the conversation itself, not as its last message: what was chosen in 6.0
            // since then is newer. A title 5.x would still replace by itself is older than any that was chosen.
            let latestMs = chainEnd.map { $0.ms + 1 } ?? creationMs
            let changedMs = min(latestMs, max(conversationRev, creationMs))
            let titleMs = conversation.shouldAutoRename ? min(latestMs, creationMs) : changedMs
            try append(id: conversationId + ".title", ms: titleMs, rev: conversationRev, body: .sessionInfo(name: conversation.title))
            var meta: [String: ConversationJSON] = [
                "isFavorite": .bool(conversation.isFavorite),
                "autoRename": .bool(conversation.shouldAutoRename),
            ]
            if !conversation.icon.isEmpty {
                let type = ConversationAttachmentFile.detectType(conversation.icon)
                let name = ConversationAttachmentFile.fileName(for: conversation.icon, type: type)
                files[name] = conversation.icon
                meta["icon"] = .string(name)
            }
            try append(id: conversationId + ".meta", ms: changedMs, rev: conversationRev, body: .custom(customType: ConversationFileFormat.CustomType.meta, data: .object(meta)))
        }

        // MARK: Records

        /// Appends a record to the chain: its parent is the current end. A record that does not encode throws, so the
        /// conversation fails to convert instead of losing the record (as a read that fails throws, S1).
        mutating func append(id: String, ms: Int64, rev: Int64?, body: ConversationEntryBody) throws {
            guard !usedIds.contains(id) else { return }
            let parent = chainEnd
            let entry = ConversationEntry(
                id: id, parentId: parent?.id, timestamp: ConversationTimestamp.string(milliseconds: ms),
                fd: EntryFD(rev: rev, pts: parentTime(parent)), body: body,
            )
            let line = try encode(entry)
            usedIds.insert(id)
            lines.append(line)
            chainEnd = (id, ms)
            recordTimes[id] = ms
        }

        /// A removed row: the erased form of a record with its id, parent, time and role.
        mutating func appendErased(_ info: RowInfo, id: String? = nil, ms: Int64? = nil, rev: Int64? = nil, type: String = ConversationFileFormat.EntryType.message, message: [String: ConversationJSON]? = nil, extra: [String: ConversationJSON] = [:], keepToolCalls: Bool = false) {
            let id = id ?? info.recordId
            let ms = ms ?? info.ms
            guard usedIds.insert(id).inserted else { return }
            let parent = chainEnd
            var fields: [String: ConversationJSON] = [
                "type": .string(type), "id": .string(id), "parentId": parent.map { .string($0.id) } ?? .null,
                "timestamp": .string(ConversationTimestamp.string(milliseconds: ms)),
            ]
            if let pts = parentTime(parent) { fields["fd"] = .object(["pts": .int(pts)]) }
            if var message {
                message["timestamp"] = .int(ms)
                fields["message"] = .object(message)
            }
            for (key, value) in extra { fields[key] = value }
            lines.append(ConversationErasure.erasedLine(ConversationLine(json: .object(fields)), rev: rev ?? info.modifiedMs, keepToolCalls: keepToolCalls))
            chainEnd = (id, ms)
            recordTimes[id] = ms
        }

        mutating func appendUser(_ info: RowInfo, attachments: [LegacyAttachmentRow], rev: Int64) throws {
            var blocks: [PIContentBlock] = []
            // `attachment(for:)` today: by creation, rows with the same time in database order (rowid). The id only
            // separates rows that share a rowid (rows built without one), so the order never depends on the array's.
            let ordered = attachments.sorted { lhs, rhs in
                if lhs.creation != rhs.creation { return lhs.creation < rhs.creation }
                if lhs.rowId != rhs.rowId { return lhs.rowId < rhs.rowId }
                return lhs.objectId.utf8.lexicographicallyPrecedes(rhs.objectId.utf8)
            }
            for attachment in ordered {
                if let block = attachmentBlock(attachment) { blocks.append(block) }
            }
            blocks.append(.text(PITextContent(text: info.row.document)))
            var fd = MessageFD()
            if let timestamp = info.string(Key.promptTimestamp) { fd.promptTimestamp = timestamp }
            if info.isHolder {
                fd.attachmentHolder = true
                fd.toolCallGroup = info.group
            }
            let message = PIUserMessage(content: .blocks(blocks), timestamp: info.ms, fd: fd.isEmpty ? nil : fd)
            try append(id: info.recordId, ms: info.ms, rev: rev, body: .message(.user(message)))
        }

        mutating func storeFile(_ data: Data, type: ConversationAttachmentFile.FileType) -> String? {
            guard !data.isEmpty else { return nil }
            let name = ConversationAttachmentFile.fileName(for: data, type: type)
            files[name] = data
            return name
        }

        /// Section 4: the original bytes go to `attachments/`, the message keeps a reference block.
        mutating func attachmentBlock(_ attachment: LegacyAttachmentRow) -> PIContentBlock? {
            let preview = storeFile(attachment.previewImageData, type: ConversationAttachmentFile.detectType(attachment.previewImageData))
            let suffix = attachment.storageSuffix.isEmpty ? nil : attachment.storageSuffix
            let description = attachment.representedDocument.isEmpty ? nil : attachment.representedDocument
            switch attachment.type {
            case "image":
                let type = ConversationAttachmentFile.detectType(attachment.imageRepresentation)
                let fd = BlockFD(
                    file: storeFile(attachment.imageRepresentation, type: type), preview: preview, name: attachment.name,
                    bytes: Int64(attachment.imageRepresentation.count), description: description, id: attachment.objectId, storageSuffix: suffix,
                )
                return .image(PIImageContent(data: "", mimeType: type.mimeType, fd: fd))
            case "audio":
                let type = ConversationAttachmentFile.detectType(attachment.imageRepresentation, preferAudio: true)
                let fd = BlockFD(
                    kind: "audio", file: storeFile(attachment.imageRepresentation, type: type), preview: preview, name: attachment.name,
                    bytes: Int64(attachment.imageRepresentation.count), description: description, id: attachment.objectId, storageSuffix: suffix,
                )
                return .text(PITextContent(text: "", fd: fd))
            case "text":
                let fd = BlockFD(
                    kind: "document", file: storeFile(Data(attachment.representedDocument.utf8), type: ConversationAttachmentFile.text),
                    preview: preview, name: attachment.name, id: attachment.objectId, storageSuffix: suffix,
                )
                return .text(PITextContent(text: "", fd: fd))
            default:
                // `Attachment.editorAttachment` drops unknown types: nothing shows or sends them today.
                return nil
            }
        }

        func toolCallBlock(_ request: ToolRequestValue, extraFields: ConversationJSON?) -> PIContentBlock {
            let parsed = try? ConversationJSON.parse(request.args)
            let arguments: ConversationJSON
            var argumentsError: String?
            if let parsed, case .object = parsed { arguments = parsed } else {
                arguments = .object([:])
                argumentsError = request.args
            }
            return .toolCall(PIToolCallContent(
                id: request.id, name: request.name, arguments: arguments, argumentsError: argumentsError,
                fd: BlockFD(argumentsText: request.args, extraFields: extraFields),
            ))
        }

        func modelInfo(_ modelId: String?) -> LegacyModelInfo {
            modelId.flatMap(models) ?? LegacyModelInfo(model: "", provider: "", api: "")
        }

        /// The toolCall blocks of a group's call rows, in `tool_call_index` order (then row order).
        func callBlocks(_ calls: [RowInfo]) -> [PIContentBlock] {
            let ordered = calls.enumerated().sorted { ($0.element.toolCallIndex, $0.offset) < ($1.element.toolCallIndex, $1.offset) }.map(\.element)
            return ordered.compactMap { call in call.toolRequest.map { toolCallBlock($0, extraFields: call.metadata?[Key.toolExtraFields]) } }
        }

        mutating func appendAssistant(
            _ info: RowInfo, calls: [RowInfo], groupName: String?,
            attachments: [LegacyAttachmentRow] = [], clearImagePlaceholder: Bool = false, rev: Int64,
        ) throws {
            let row = info.row
            var content: [PIContentBlock] = []
            if !row.reasoningContent.isEmpty { content.append(.thinking(PIThinkingContent(thinking: row.reasoningContent))) }
            let placeholder = info.isPlaceholder
            let dropGeneratedPlaceholder = clearImagePlaceholder && LegacyConversationConverter.isGeneratedImagePlaceholder(row.document)
            if !row.document.isEmpty, !placeholder, !dropGeneratedPlaceholder { content.append(.text(PITextContent(text: row.document))) }
            for attachment in attachments {
                if let block = attachmentBlock(attachment) { content.append(block) }
            }
            let blocks = callBlocks(calls)
            content += blocks
            let modelId = info.string(Key.modelId)
            let model = modelInfo(modelId)
            let errorMessage = (placeholder || dropGeneratedPlaceholder) ? nil : errorDescription(in: row.document)
            let timestamp = info.metadata?[Key.versionCreatedAt]?.doubleValue
                .map { ConversationTimestamp.milliseconds(of: Date(timeIntervalSince1970: $0 / 1000.0)) } ?? info.ms
            var fd = MessageFD(modelId: modelId, thinkingMs: thinkingMilliseconds(row.thinkingDuration), toolCallGroup: groupName)
            if row.isThinkingFold { fd.thinkingFolded = true }
            if placeholder { fd.placeholder = row.document }
            let message = PIAssistantMessage(
                content: content, api: model.api, provider: model.provider, model: model.model,
                stopReason: errorMessage != nil ? "error" : (blocks.isEmpty ? "stop" : "toolUse"),
                errorMessage: errorMessage, timestamp: timestamp, fd: fd.isEmpty ? nil : fd,
            )
            try append(id: info.recordId, ms: info.ms, rev: rev, body: .message(.assistant(message)))
        }

        /// A group with no assistant row on this device (not synced here): its calls in `<group>.call`, 1 ms before the
        /// group's first row, a stand-in for the reply (`standIns`). A removed assistant row owns its group instead (erased
        /// with the calls kept, see `Group`).
        mutating func appendGroupCall(group: String, _ value: Group, time: Int64) throws {
            let content = callBlocks(value.calls)
            let rev = value.toolRows.map(\.modifiedMs).max() ?? 0
            let message = PIAssistantMessage(content: content, api: "", provider: "", model: "", stopReason: "toolUse", timestamp: time, fd: MessageFD(toolCallGroup: group))
            let id = group.lowercased() + ".call"
            let place = parentTime(chainEnd)
            try append(id: id, ms: time, rev: rev, body: .message(.assistant(message)))
            standIns[id] = place
        }

        /// toolHint and webSearch rows: the toolResult (row id), and for rows outside a group the assistant record
        /// that carries the call (`<row>.call`, 1 ms earlier). A row without a `tool_request` has no call: it becomes a
        /// `flowdown.legacyStep` entry instead (Ato 5198), which is shown and never sent.
        mutating func appendToolRow(
            _ info: RowInfo, grouped: Bool,
            attachments: [LegacyAttachmentRow] = [], rev: Int64? = nil,
        ) throws {
            let row = info.row
            let callId = info.recordId + ".call"
            if info.removed {
                if info.metadata != nil, info.toolRequest == nil {
                    // Still readable as a step without a call: erased in the form the row has on a device that kept it.
                    appendErased(info, type: ConversationFileFormat.EntryType.custom, extra: ["customType": .string(ConversationFileFormat.CustomType.legacyStep)])
                    return
                }
                // Metadata cleared on deletion: the row cannot be told apart, so it is taken for a call and its result.
                if !grouped {
                    appendErased(info, id: callId, ms: info.ms - 1, message: ["role": .string("assistant")])
                }
                appendErased(info, message: ["role": .string("toolResult")])
                return
            }
            let request = info.toolRequest
            var state = row.toolStatus.state
            var displayText = row.toolStatus.message
            var modelOutput = info.string(Key.modelOutput)
            if info.role == Role.toolHint, state == toolStateRunning {
                // `refreshContentsFromDatabase(sanitizeInterrupted: true)` does this when the conversation opens.
                state = toolStateFailed
                displayText = LegacyText.interruptedToolCall
                modelOutput = LegacyText.interruptedToolCall
            }
            guard let request else {
                try appendLegacyStep(info, state: state, displayText: displayText, modelOutput: modelOutput)
                return
            }
            let output: String
            var details: [String: ConversationJSON] = ["displayText": .string(displayText), "state": .int(Int64(state))]
            if info.role == Role.webSearch {
                output = Self.webSearchOutput(row.webSearchStatus)
                details["webSearch"] = Self.webSearchJSON(row.webSearchStatus)
            } else if grouped {
                output = modelOutput ?? row.toolStatus.message
            } else {
                let text = modelOutput ?? displayText
                output = nilIfEmpty(text) == nil ? LegacyText.emptyToolOutput : text
            }
            if !grouped {
                let message = PIAssistantMessage(content: [toolCallBlock(request, extraFields: nil)], api: "", provider: "", model: "", stopReason: "toolUse", timestamp: info.ms - 1)
                try append(id: callId, ms: info.ms - 1, rev: info.modifiedMs, body: .message(.assistant(message)))
            }
            let toolName = row.toolStatus.name.isEmpty ? request.name : row.toolStatus.name
            var content: [PIContentBlock] = [.text(PITextContent(text: output))]
            for attachment in attachments {
                if let block = attachmentBlock(attachment) { content.append(block) }
            }
            let result = PIToolResultMessage(
                toolCallId: request.id, toolName: toolName, content: content,
                details: .object(["fd": .object(details)]), isError: state == toolStateFailed, timestamp: info.ms,
            )
            try append(id: info.recordId, ms: info.ms, rev: rev ?? info.modifiedMs, body: .message(.toolResult(result)))
        }

        /// A toolHint or webSearch row without a `tool_request` (older tool rows, web searches recorded before the
        /// search ran as a tool call): today the app shows it as a folded step and sends nothing for it. It becomes a
        /// pi `custom` entry (`flowdown.legacyStep`, never part of pi's context) whose `data` holds what the step view
        /// reads from the row:
        /// - `kind`: `"tool"` (toolHint) or `"webSearch"`;
        /// - `toolStatusId`, `toolName`, `state`, `displayText`: the row's `toolStatus` (id, name, state, message), a
        ///   running tool already marked interrupted as opening the conversation does today;
        /// - `webSearch` (webSearch rows): the whole `webSearchStatus`, queries, progress counters and results, in the
        ///   shape of a tool result's `details.fd.webSearch`;
        /// - `modelOutput`: the row's `model_output` when it has one; `toolCallGroup`: its group when it has one.
        mutating func appendLegacyStep(_ info: RowInfo, state: Int, displayText: String, modelOutput: String?) throws {
            let row = info.row
            var data: [String: ConversationJSON] = [
                "kind": .string(info.role == Role.webSearch ? "webSearch" : "tool"),
                "toolStatusId": .string(row.toolStatus.id.uuidString),
                "toolName": .string(row.toolStatus.name),
                "state": .int(Int64(state)),
                "displayText": .string(displayText),
            ]
            if info.role == Role.webSearch { data["webSearch"] = Self.webSearchJSON(row.webSearchStatus) }
            if let modelOutput { data["modelOutput"] = .string(modelOutput) }
            if let group = info.group { data["toolCallGroup"] = .string(group) }
            try append(id: info.recordId, ms: info.ms, rev: info.modifiedMs, body: .custom(customType: ConversationFileFormat.CustomType.legacyStep, data: .object(data)))
        }

        static func webSearchOutput(_ status: Message.WebSearchStatus) -> String {
            let text = status.searchResults.enumerated().map { index, result in
                "<index>\(index + 1)</index>\n<title>\(result.title)</title>\n<url>\(result.url.absoluteString)</url>\n<content>\(searchResultJSON(result))</content>"
            }.joined(separator: "\n")
            return nilIfEmpty(text) == nil ? LegacyText.emptySearchOutput : text
        }

        /// What `Encodable.toolResult` (MLXLMCommon) gives for a search result: `JSONEncoder` with snake_case keys and
        /// `/` escaped. That encoder does not fix the key order, so today's request has `title` and `url` in either
        /// order from one request to the next; the file always writes them sorted. Written by hand so the bytes do not
        /// depend on the Foundation version of the device that converts.
        static func searchResultJSON(_ result: Message.WebSearchStatus.SearchResult) -> String {
            "{\"title\":\(foundationJSONString(result.title)),\"url\":\(foundationJSONString(result.url.absoluteString))}"
        }

        /// A string as `JSONEncoder` writes it without `.withoutEscapingSlashes`.
        static func foundationJSONString(_ text: String) -> String {
            var output = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": output += "\\\""
                case "\\": output += "\\\\"
                case "/": output += "\\/"
                case "\u{08}": output += "\\b"
                case "\u{0C}": output += "\\f"
                case "\n": output += "\\n"
                case "\r": output += "\\r"
                case "\t": output += "\\t"
                case "\u{00}" ..< "\u{20}": output += String(format: "\\u%04x", scalar.value)
                default: output.unicodeScalars.append(scalar)
                }
            }
            return output + "\""
        }

        static func webSearchJSON(_ status: Message.WebSearchStatus) -> ConversationJSON {
            .object([
                "id": .string(status.id.uuidString),
                "queries": .array(status.queries.map(ConversationJSON.string)),
                "currentQuery": .int(Int64(status.currentQuery)),
                "currentQueryBeginDate": .int(ConversationTimestamp.milliseconds(of: status.currentQueryBeginDate)),
                "currentSource": .int(Int64(status.currentSource)),
                "numberOfSource": .int(Int64(status.numberOfSource)),
                "numberOfWebsites": .int(Int64(status.numberOfWebsites)),
                "numberOfResults": .int(Int64(status.numberOfResults)),
                // Permille, an integer: the file avoids fractional numbers (`webSearchStatus(_:)` converts back).
                "proccessProgressPermille": .int(ConversationTimestamp.isPossible(status.proccessProgress) ? Int64((status.proccessProgress * 1000).rounded()) : 0),
                "searchResults": .array(status.searchResults.map { .object(["title": .string($0.title), "url": .string($0.url.absoluteString)]) }),
            ])
        }
    }

    /// Reads back the `webSearch` object written for a web search row (`details.fd.webSearch` of its tool result, or
    /// `data.webSearch` of a legacy step). Nil when it is not one.
    public static func webSearchStatus(_ json: ConversationJSON) -> Message.WebSearchStatus? {
        guard case .object = json, let id = json["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return nil }
        var status = Message.WebSearchStatus()
        status.id = id
        status.queries = (json["queries"]?.arrayValue ?? []).compactMap(\.stringValue)
        status.currentQuery = Int(json["currentQuery"]?.int64Value ?? 0)
        status.currentQueryBeginDate = Date(timeIntervalSince1970: Double(json["currentQueryBeginDate"]?.int64Value ?? 0) / 1000)
        status.currentSource = Int(json["currentSource"]?.int64Value ?? 0)
        status.numberOfSource = Int(json["numberOfSource"]?.int64Value ?? 0)
        status.numberOfWebsites = Int(json["numberOfWebsites"]?.int64Value ?? 0)
        status.numberOfResults = Int(json["numberOfResults"]?.int64Value ?? 0)
        status.proccessProgress = Double(json["proccessProgressPermille"]?.int64Value ?? 0) / 1000
        status.searchResults = (json["searchResults"]?.arrayValue ?? []).compactMap { item in
            guard let title = item["title"]?.stringValue, let url = item["url"]?.stringValue.flatMap(URL.init(string:)) else { return nil }
            return .init(title: title, url: url)
        }
        return status
    }
}
