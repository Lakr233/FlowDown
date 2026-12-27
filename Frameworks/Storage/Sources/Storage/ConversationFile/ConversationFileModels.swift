import Foundation

// Swift mirrors of pi's session format v3 (earendil-works/pi 1b90f0ea608bd989628467b7f00320e58948ba4d, the commit
// the Test workflow checks the files against: packages/coding-agent/src/core/session-manager.ts,
// packages/ai/src/types.ts, packages/coding-agent/src/core/messages.ts). Field names and value types follow pi; FlowDown
// keeps its own data in `fd` objects that pi ignores. Unknown entry types, roles and content blocks are kept as raw JSON.

public enum ConversationFileFormat {
    public static let sessionVersion = 3
    public static let jsonlFileName = "conversation.jsonl"
    public static let attachmentsDirectoryName = "attachments"
    public static let filesDirectoryName = "files"
    public static let packageExtension = "fdconv"

    public enum CustomType {
        public static let hint = "flowdown.hint"
        public static let meta = "flowdown.meta"
        public static let select = "flowdown.select"
        public static let compaction = "flowdown.compaction"
        /// A legacy toolHint or webSearch row that has a result but no call (no `tool_request`): shown as a folded step
        /// exactly as today, never sent (pi's plain `custom` entries are not part of the context either). See
        /// `LegacyConversationConverter.Builder.appendLegacyStep` for the `data` fields.
        public static let legacyStep = "flowdown.legacyStep"
    }

    public enum EntryType {
        public static let session = "session"
        public static let message = "message"
        public static let thinkingLevelChange = "thinking_level_change"
        public static let modelChange = "model_change"
        public static let usage = "usage"
        public static let compaction = "compaction"
        public static let branchSummary = "branch_summary"
        public static let custom = "custom"
        public static let customMessage = "custom_message"
        public static let contextEdit = "context_edit"
        public static let label = "label"
        public static let sessionInfo = "session_info"
    }
}

// MARK: - FlowDown Fields

/// Entry-level `fd`: what merging looks at. `erasedBy` marks an entry erased only because the reply it is a version of
/// was erased (merge closure); such an entry still competes with its original rank (see `ConversationMerge`).
public struct EntryFD: Codable, Hashable, Sendable {
    public var rev: Int64?
    public var pts: Int64?
    public var erased: Bool?
    public var erasedBy: String?

    public init(rev: Int64? = nil, pts: Int64? = nil, erased: Bool? = nil, erasedBy: String? = nil) {
        self.rev = rev
        self.pts = pts
        self.erased = erased
        self.erasedBy = erasedBy
    }

    public var isEmpty: Bool { rev == nil && pts == nil && erased == nil && erasedBy == nil }

    /// Each field read on its own, as `ConversationLine` reads them (`rev`, `pts`, `isErased`, `erasedBy`), so a field of
    /// the wrong type does not hide the others and an entry and its line always agree.
    init?(json: ConversationJSON) {
        guard case let .object(fields) = json else { return nil }
        self.init(rev: fields["rev"]?.int64Value, pts: fields["pts"]?.int64Value, erased: fields["erased"]?.boolValue, erasedBy: fields["erasedBy"]?.stringValue)
    }
}

/// Message-level `fd`: what the interface needs.
public struct MessageFD: Codable, Hashable, Sendable {
    public var modelId: String?
    public var thinkingMs: Int64?
    public var thinkingFolded: Bool?
    public var placeholder: String?
    public var promptTimestamp: String?
    public var attachmentHolder: Bool?
    /// Id of the reply entry a migrated previous version belongs to (Ato 5186).
    public var versionOf: String?
    /// `tool_call_group` of an assistant that called tools, and of the user rows holding attachments those calls returned.
    public var toolCallGroup: String?

    public init(
        modelId: String? = nil, thinkingMs: Int64? = nil, thinkingFolded: Bool? = nil, placeholder: String? = nil,
        promptTimestamp: String? = nil, attachmentHolder: Bool? = nil, versionOf: String? = nil, toolCallGroup: String? = nil,
    ) {
        self.modelId = modelId
        self.thinkingMs = thinkingMs
        self.thinkingFolded = thinkingFolded
        self.placeholder = placeholder
        self.promptTimestamp = promptTimestamp
        self.attachmentHolder = attachmentHolder
        self.versionOf = versionOf
        self.toolCallGroup = toolCallGroup
    }

    public var isEmpty: Bool { self == MessageFD() }
}

/// Block-level `fd`: attachment references, raw tool arguments, provider extra fields.
public struct BlockFD: Codable, Hashable, Sendable {
    public var kind: String?
    public var file: String?
    public var preview: String?
    public var name: String?
    public var bytes: Int64?
    public var description: String?
    public var id: String?
    public var storageSuffix: String?
    public var argumentsText: String?
    public var extraFields: ConversationJSON?
    public var conversationFile: String?
    public var truncated: Bool?
    public var totalLines: Int?
    public var totalCharacters: Int?

    public init(
        kind: String? = nil, file: String? = nil, preview: String? = nil, name: String? = nil, bytes: Int64? = nil,
        description: String? = nil, id: String? = nil, storageSuffix: String? = nil, argumentsText: String? = nil, extraFields: ConversationJSON? = nil,
        conversationFile: String? = nil, truncated: Bool? = nil, totalLines: Int? = nil, totalCharacters: Int? = nil,
    ) {
        self.kind = kind
        self.file = file
        self.preview = preview
        self.name = name
        self.bytes = bytes
        self.description = description
        self.id = id
        self.storageSuffix = storageSuffix
        self.argumentsText = argumentsText
        self.extraFields = extraFields
        self.conversationFile = conversationFile
        self.truncated = truncated
        self.totalLines = totalLines
        self.totalCharacters = totalCharacters
    }
}

// MARK: - Content

public struct PITextContent: Codable, Hashable, Sendable {
    public var type = "text"
    public var text: String
    public var textSignature: String?
    public var fd: BlockFD?

    public init(text: String, textSignature: String? = nil, fd: BlockFD? = nil) {
        self.text = text
        self.textSignature = textSignature
        self.fd = fd
    }
}

public struct PIThinkingContent: Codable, Hashable, Sendable {
    public var type = "thinking"
    public var thinking: String
    public var thinkingSignature: String?
    public var redacted: Bool?
    public var fd: BlockFD?

    public init(thinking: String, thinkingSignature: String? = nil, redacted: Bool? = nil, fd: BlockFD? = nil) {
        self.thinking = thinking
        self.thinkingSignature = thinkingSignature
        self.redacted = redacted
        self.fd = fd
    }
}

public struct PIImageContent: Codable, Hashable, Sendable {
    public var type = "image"
    public var data: String
    public var mimeType: String
    public var fd: BlockFD?

    public init(data: String, mimeType: String, fd: BlockFD? = nil) {
        self.data = data
        self.mimeType = mimeType
        self.fd = fd
    }
}

public struct PIToolCallContent: Codable, Hashable, Sendable {
    public var type = "toolCall"
    public var id: String
    public var name: String
    public var arguments: ConversationJSON
    public var thoughtSignature: String?
    public var namespace: String?
    public var argumentsError: String?
    public var fd: BlockFD?

    public init(id: String, name: String, arguments: ConversationJSON, thoughtSignature: String? = nil, namespace: String? = nil, argumentsError: String? = nil, fd: BlockFD? = nil) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.thoughtSignature = thoughtSignature
        self.namespace = namespace
        self.argumentsError = argumentsError
        self.fd = fd
    }
}

public enum PIContentBlock: Hashable, Sendable, Codable {
    case text(PITextContent)
    case thinking(PIThinkingContent)
    case image(PIImageContent)
    case toolCall(PIToolCallContent)
    case unknown(ConversationJSON)

    public init(from decoder: any Decoder) throws {
        let raw = try ConversationJSON(from: decoder)
        let decoded: PIContentBlock? = switch raw["type"]?.stringValue {
        case "text": (try? ConversationJSONCoding.decode(PITextContent.self, from: raw)).map(PIContentBlock.text)
        case "thinking": (try? ConversationJSONCoding.decode(PIThinkingContent.self, from: raw)).map(PIContentBlock.thinking)
        case "image": (try? ConversationJSONCoding.decode(PIImageContent.self, from: raw)).map(PIContentBlock.image)
        case "toolCall": (try? ConversationJSONCoding.decode(PIToolCallContent.self, from: raw)).map(PIContentBlock.toolCall)
        default: nil
        }
        self = decoded ?? .unknown(raw)
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case let .text(block): try block.encode(to: encoder)
        case let .thinking(block): try block.encode(to: encoder)
        case let .image(block): try block.encode(to: encoder)
        case let .toolCall(block): try block.encode(to: encoder)
        case let .unknown(raw): try raw.encode(to: encoder)
        }
    }

    public var fd: BlockFD? {
        switch self {
        case let .text(block): block.fd
        case let .thinking(block): block.fd
        case let .image(block): block.fd
        case let .toolCall(block): block.fd
        case .unknown: nil
        }
    }
}

/// `string | block[]`, as pi allows for user, system, custom and context-edit content.
public enum PIMessageContent: Hashable, Sendable, Codable {
    case text(String)
    case blocks([PIContentBlock])

    public init(from decoder: any Decoder) throws {
        let raw = try ConversationJSON(from: decoder)
        if case let .string(text) = raw {
            self = .text(text)
            return
        }
        self = .blocks(try ConversationJSONCoding.decode([PIContentBlock].self, from: raw))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .text(text): try container.encode(text)
        case let .blocks(blocks): try container.encode(blocks)
        }
    }

    public var blocks: [PIContentBlock] {
        switch self {
        case let .text(text): [.text(PITextContent(text: text))]
        case let .blocks(blocks): blocks
        }
    }
}

// MARK: - PIUsage

public struct PIUsageCost: Codable, Hashable, Sendable {
    public var input: Double = 0
    public var output: Double = 0
    public var cacheRead: Double = 0
    public var cacheWrite: Double = 0
    public var total: Double = 0
    public var totalFromProvider: Bool?

    public init() {}
}

public struct PIUsage: Codable, Hashable, Sendable {
    public var input: Int64 = 0
    public var output: Int64 = 0
    public var cacheRead: Int64 = 0
    public var cacheWrite: Int64 = 0
    public var cacheWrite1h: Int64?
    public var reasoning: Int64?
    public var imageOutput: Int64?
    public var totalTokens: Int64 = 0
    public var cost = PIUsageCost()

    public init() {}
    public static let zero = PIUsage()
}

// MARK: - Messages

public struct PISystemMessage: Codable, Hashable, Sendable {
    public var content: PIMessageContent
    public var sections: [String: ConversationJSON]?
    public var toolsAdded: [ConversationJSON]?
    public var toolsRemoved: [ConversationJSON]?
    public var timestamp: Int64
    public var fd: MessageFD?

    public init(content: PIMessageContent, sections: [String: ConversationJSON]? = nil, toolsAdded: [ConversationJSON]? = nil, toolsRemoved: [ConversationJSON]? = nil, timestamp: Int64, fd: MessageFD? = nil) {
        self.content = content
        self.sections = sections
        self.toolsAdded = toolsAdded
        self.toolsRemoved = toolsRemoved
        self.timestamp = timestamp
        self.fd = fd
    }
}

public struct PIUserMessage: Codable, Hashable, Sendable {
    public var content: PIMessageContent
    public var timestamp: Int64
    public var fd: MessageFD?

    public init(content: PIMessageContent, timestamp: Int64, fd: MessageFD? = nil) {
        self.content = content
        self.timestamp = timestamp
        self.fd = fd
    }
}

public struct PIAssistantMessage: Codable, Hashable, Sendable {
    public var content: [PIContentBlock]
    public var api: String
    public var provider: String
    public var model: String
    public var responseModel: String?
    public var responseId: String?
    public var providerThinkingLevel: String?
    public var thinkingLevel: String?
    public var diagnostics: ConversationJSON?
    public var usage: PIUsage
    public var stopReason: String
    public var deferred: ConversationJSON?
    public var errorMessage: String?
    public var rawStopReason: String?
    public var endTurn: Bool?
    public var timestamp: Int64
    public var durationMs: Int64?
    public var fd: MessageFD?

    public init(content: [PIContentBlock], api: String, provider: String, model: String, usage: PIUsage = .zero, stopReason: String, errorMessage: String? = nil, timestamp: Int64, fd: MessageFD? = nil) {
        self.content = content
        self.api = api
        self.provider = provider
        self.model = model
        self.usage = usage
        self.stopReason = stopReason
        self.errorMessage = errorMessage
        self.timestamp = timestamp
        self.fd = fd
    }
}

public struct PIToolResultMessage: Codable, Hashable, Sendable {
    public var toolCallId: String
    public var toolName: String
    public var content: [PIContentBlock]
    public var details: ConversationJSON?
    public var usage: PIUsage?
    public var nestedCalls: ConversationJSON?
    public var isError: Bool
    public var timestamp: Int64
    public var durationMs: Int64?

    public init(toolCallId: String, toolName: String, content: [PIContentBlock], details: ConversationJSON? = nil, isError: Bool, timestamp: Int64) {
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.content = content
        self.details = details
        self.isError = isError
        self.timestamp = timestamp
    }
}

/// pi's `CustomMessage` (role "custom"), produced from `custom_message` entries.
public struct PICustomAgentMessage: Codable, Hashable, Sendable {
    public var customType: String
    public var content: PIMessageContent
    public var display: Bool
    public var details: ConversationJSON?
    public var timestamp: Int64
}

public struct PIBranchSummaryMessage: Codable, Hashable, Sendable {
    public var summary: String
    public var fromId: String?
    public var timestamp: Int64
}

public struct PICompactionSummaryMessage: Codable, Hashable, Sendable {
    public var summary: String
    public var tokensBefore: Int64
    public var timestamp: Int64
}

public enum PIAgentMessage: Hashable, Sendable, Codable {
    case system(PISystemMessage)
    case user(PIUserMessage)
    case assistant(PIAssistantMessage)
    case toolResult(PIToolResultMessage)
    case custom(PICustomAgentMessage)
    case branchSummary(PIBranchSummaryMessage)
    case compactionSummary(PICompactionSummaryMessage)
    case unknown(ConversationJSON)

    private enum RoleKey: String, CodingKey { case role }

    public init(from decoder: any Decoder) throws {
        let raw = try ConversationJSON(from: decoder)
        let decoded: PIAgentMessage? = switch raw["role"]?.stringValue {
        case "system": (try? ConversationJSONCoding.decode(PISystemMessage.self, from: raw)).map(PIAgentMessage.system)
        case "user": (try? ConversationJSONCoding.decode(PIUserMessage.self, from: raw)).map(PIAgentMessage.user)
        case "assistant": (try? ConversationJSONCoding.decode(PIAssistantMessage.self, from: raw)).map(PIAgentMessage.assistant)
        case "toolResult": (try? ConversationJSONCoding.decode(PIToolResultMessage.self, from: raw)).map(PIAgentMessage.toolResult)
        case "custom": (try? ConversationJSONCoding.decode(PICustomAgentMessage.self, from: raw)).map(PIAgentMessage.custom)
        case "branchSummary": (try? ConversationJSONCoding.decode(PIBranchSummaryMessage.self, from: raw)).map(PIAgentMessage.branchSummary)
        case "compactionSummary": (try? ConversationJSONCoding.decode(PICompactionSummaryMessage.self, from: raw)).map(PIAgentMessage.compactionSummary)
        default: nil
        }
        self = decoded ?? .unknown(raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: RoleKey.self)
        switch self {
        case let .system(message):
            try message.encode(to: encoder)
            try container.encode("system", forKey: .role)
        case let .user(message):
            try message.encode(to: encoder)
            try container.encode("user", forKey: .role)
        case let .assistant(message):
            try message.encode(to: encoder)
            try container.encode("assistant", forKey: .role)
        case let .toolResult(message):
            try message.encode(to: encoder)
            try container.encode("toolResult", forKey: .role)
        case let .custom(message):
            try message.encode(to: encoder)
            try container.encode("custom", forKey: .role)
        case let .branchSummary(message):
            try message.encode(to: encoder)
            try container.encode("branchSummary", forKey: .role)
        case let .compactionSummary(message):
            try message.encode(to: encoder)
            try container.encode("compactionSummary", forKey: .role)
        case let .unknown(raw): try raw.encode(to: encoder)
        }
    }

    public var role: String {
        switch self {
        case .system: "system"
        case .user: "user"
        case .assistant: "assistant"
        case .toolResult: "toolResult"
        case .custom: "custom"
        case .branchSummary: "branchSummary"
        case .compactionSummary: "compactionSummary"
        case let .unknown(raw): raw["role"]?.stringValue ?? ""
        }
    }

    public var fd: MessageFD? {
        switch self {
        case let .system(message): message.fd
        case let .user(message): message.fd
        case let .assistant(message): message.fd
        default: nil
        }
    }
}

// MARK: - Entries

public struct PISessionHeader: Codable, Hashable, Sendable {
    public var type = ConversationFileFormat.EntryType.session
    public var version: Int?
    public var id: String
    public var timestamp: String
    public var cwd: String
    public var parentSession: String?

    public init(id: String, timestamp: String, cwd: String = "", version: Int? = ConversationFileFormat.sessionVersion, parentSession: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.cwd = cwd
        self.version = version
        self.parentSession = parentSession
    }
}

public struct ConversationContextReplacement: Codable, Hashable, Sendable {
    public var content: PIMessageContent
    public init(content: PIMessageContent) { self.content = content }
}

/// pi's `CompactionEntry` with FlowDown's rules (mapping v2): `systemMessage` is required (the prompt in effect at the
/// cut, since the system messages before it are left out), so a compaction line without a decodable one is not a
/// compaction; `firstKeptEntryId` must not name a toolResult (`ConversationTree.compactionProblem`, checked by
/// `ConversationFileWriter`); an empty `summary` sends no summary message.
public struct ConversationCompaction: Codable, Hashable, Sendable {
    public var summary: String
    public var firstKeptEntryId: String
    public var tokensBefore: Int64
    public var tokensAfter: Int64?
    public var details: ConversationJSON?
    public var usage: PIUsage?
    public var fromHook: Bool?
    public var systemMessage: PISystemMessage

    public init(
        summary: String,
        firstKeptEntryId: String,
        tokensBefore: Int64,
        tokensAfter: Int64? = nil,
        systemMessage: PISystemMessage,
        details: ConversationJSON? = nil,
        usage: PIUsage? = nil,
        fromHook: Bool? = nil,
    ) {
        self.summary = summary
        self.firstKeptEntryId = firstKeptEntryId
        self.tokensBefore = tokensBefore
        self.tokensAfter = tokensAfter
        self.details = details
        self.usage = usage
        self.fromHook = fromHook
        self.systemMessage = systemMessage
    }

    public init(
        summary: String,
        firstKeptEntryId: String,
        tokensBefore: Int64,
        systemMessage: PISystemMessage,
        tokensAfter: Int64?,
        details: ConversationJSON? = nil,
        usage: PIUsage? = nil,
        fromHook: Bool? = nil,
    ) {
        self.summary = summary
        self.firstKeptEntryId = firstKeptEntryId
        self.tokensBefore = tokensBefore
        self.tokensAfter = tokensAfter
        self.details = details
        self.usage = usage
        self.fromHook = fromHook
        self.systemMessage = systemMessage
    }

    private enum CodingKeys: String, CodingKey { case summary, firstKeptEntryId, tokensBefore, tokensAfter, details, usage, fromHook, systemMessage }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        summary = try container.decode(String.self, forKey: .summary)
        firstKeptEntryId = try container.decode(String.self, forKey: .firstKeptEntryId)
        tokensBefore = try container.decode(Int64.self, forKey: .tokensBefore)
        tokensAfter = try container.decodeIfPresent(Int64.self, forKey: .tokensAfter)
        details = try container.decodeIfPresent(ConversationJSON.self, forKey: .details)
        usage = try container.decodeIfPresent(PIUsage.self, forKey: .usage)
        fromHook = try container.decodeIfPresent(Bool.self, forKey: .fromHook)
        let system = try container.decode(ConversationJSON.self, forKey: .systemMessage)
        guard system["role"]?.stringValue == "system" else {
            throw DecodingError.dataCorruptedError(forKey: .systemMessage, in: container, debugDescription: "a compaction needs a system message")
        }
        systemMessage = try ConversationJSONCoding.decode(PISystemMessage.self, from: system)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(summary, forKey: .summary)
        try container.encode(firstKeptEntryId, forKey: .firstKeptEntryId)
        try container.encode(tokensBefore, forKey: .tokensBefore)
        try container.encodeIfPresent(tokensAfter, forKey: .tokensAfter)
        try container.encodeIfPresent(details, forKey: .details)
        try container.encodeIfPresent(usage, forKey: .usage)
        try container.encodeIfPresent(fromHook, forKey: .fromHook)
        try container.encode(PIAgentMessage.system(systemMessage), forKey: .systemMessage)
    }
}

public struct ConversationBranchSummary: Codable, Hashable, Sendable {
    public var fromId: String
    public var summary: String
    public var details: ConversationJSON?
    public var usage: PIUsage?
    public var fromHook: Bool?
}

public struct ConversationCustomMessage: Codable, Hashable, Sendable {
    public var customType: String
    public var content: PIMessageContent
    public var details: ConversationJSON?
    public var display: Bool
}

public struct ConversationUsageEntry: Codable, Hashable, Sendable {
    public var kind: String
    public var provider: String
    public var model: String
    public var usage: PIUsage
    public var note: String?
}

public enum ConversationEntryBody: Hashable, Sendable {
    case message(PIAgentMessage)
    case thinkingLevelChange(thinkingLevel: String)
    case modelChange(provider: String, modelId: String)
    case usage(ConversationUsageEntry)
    case compaction(ConversationCompaction)
    case branchSummary(ConversationBranchSummary)
    case custom(customType: String, data: ConversationJSON?)
    case customMessage(ConversationCustomMessage)
    case contextEdit(targetId: String, replacement: ConversationContextReplacement?)
    case label(targetId: String, label: String?)
    case sessionInfo(name: String?)
    /// An entry type this code does not know, or a known type whose fields did not decode. `fields` holds every key except
    /// type, id, parentId, timestamp and fd.
    case unknown(type: String, fields: [String: ConversationJSON])

    public var typeName: String {
        switch self {
        case .message: ConversationFileFormat.EntryType.message
        case .thinkingLevelChange: ConversationFileFormat.EntryType.thinkingLevelChange
        case .modelChange: ConversationFileFormat.EntryType.modelChange
        case .usage: ConversationFileFormat.EntryType.usage
        case .compaction: ConversationFileFormat.EntryType.compaction
        case .branchSummary: ConversationFileFormat.EntryType.branchSummary
        case .custom: ConversationFileFormat.EntryType.custom
        case .customMessage: ConversationFileFormat.EntryType.customMessage
        case .contextEdit: ConversationFileFormat.EntryType.contextEdit
        case .label: ConversationFileFormat.EntryType.label
        case .sessionInfo: ConversationFileFormat.EntryType.sessionInfo
        case let .unknown(type, _): type
        }
    }
}

/// One session entry: pi's `SessionEntryBase` (`type`, `id`, `parentId`, `timestamp`) plus FlowDown's entry-level `fd`.
public struct ConversationEntry: Hashable, Sendable, Codable {
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var fd: EntryFD?
    public var body: ConversationEntryBody

    public var type: String { body.typeName }

    public init(id: String, parentId: String?, timestamp: String, fd: EntryFD? = nil, body: ConversationEntryBody) {
        self.id = id
        self.parentId = parentId
        self.timestamp = timestamp
        self.fd = fd
        self.body = body
    }

    static let baseKeys: Set<String> = ["type", "id", "parentId", "timestamp", "fd"]

    private enum BaseKeys: String, CodingKey { case type, id, parentId, timestamp, fd }
    private enum BodyKeys: String, CodingKey { case message, thinkingLevel, provider, modelId, customType, data, targetId, replacement, label, name }

    public init(from decoder: any Decoder) throws {
        let raw = try ConversationJSON(from: decoder)
        try self.init(json: raw)
    }

    /// Decodes an entry from a parsed line. Throws only when the base fields are unusable; a body that does not match
    /// its type becomes `.unknown` so its line still takes part in merging and in the tree.
    public init(json raw: ConversationJSON) throws {
        guard case let .object(fields) = raw else { throw ConversationJSONParseError(offset: 0, reason: "entry is not an object") }
        guard let type = fields["type"]?.stringValue else { throw ConversationJSONParseError(offset: 0, reason: "entry has no type") }
        guard let id = fields["id"]?.stringValue else { throw ConversationJSONParseError(offset: 0, reason: "entry has no id") }
        self.id = id
        parentId = fields["parentId"]?.stringValue
        timestamp = fields["timestamp"]?.stringValue ?? ""
        fd = fields["fd"].flatMap(EntryFD.init(json:))
        body = Self.decodeBody(type: type, fields: fields) ?? .unknown(type: type, fields: fields.filter { !Self.baseKeys.contains($0.key) })
    }

    private static func decodeBody(type: String, fields: [String: ConversationJSON]) -> ConversationEntryBody? {
        let object = ConversationJSON.object(fields)
        func string(_ key: String) -> String? { fields[key]?.stringValue }
        typealias T = ConversationFileFormat.EntryType
        switch type {
        case T.message:
            guard let message = fields["message"], message.objectValue != nil,
                  let decoded = try? ConversationJSONCoding.decode(PIAgentMessage.self, from: message)
            else { return nil }
            return .message(decoded)
        case T.thinkingLevelChange:
            return string("thinkingLevel").map { .thinkingLevelChange(thinkingLevel: $0) }
        case T.modelChange:
            guard let provider = string("provider"), let modelId = string("modelId") else { return nil }
            return .modelChange(provider: provider, modelId: modelId)
        case T.usage:
            return (try? ConversationJSONCoding.decode(ConversationUsageEntry.self, from: object)).map(ConversationEntryBody.usage)
        case T.compaction:
            return (try? ConversationJSONCoding.decode(ConversationCompaction.self, from: object)).map(ConversationEntryBody.compaction)
        case T.branchSummary:
            return (try? ConversationJSONCoding.decode(ConversationBranchSummary.self, from: object)).map(ConversationEntryBody.branchSummary)
        case T.custom:
            guard let customType = string("customType") else { return nil }
            return .custom(customType: customType, data: fields["data"])
        case T.customMessage:
            return (try? ConversationJSONCoding.decode(ConversationCustomMessage.self, from: object)).map(ConversationEntryBody.customMessage)
        case T.contextEdit:
            guard let targetId = string("targetId"), let replacement = fields["replacement"] else { return nil }
            if replacement == .null { return .contextEdit(targetId: targetId, replacement: nil) }
            guard let decoded = try? ConversationJSONCoding.decode(ConversationContextReplacement.self, from: replacement) else { return nil }
            return .contextEdit(targetId: targetId, replacement: decoded)
        case T.label:
            guard let targetId = string("targetId") else { return nil }
            return .label(targetId: targetId, label: string("label"))
        case T.sessionInfo:
            return .sessionInfo(name: string("name"))
        default:
            return nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var base = encoder.container(keyedBy: BaseKeys.self)
        try base.encode(type, forKey: .type)
        try base.encode(id, forKey: .id)
        if let parentId { try base.encode(parentId, forKey: .parentId) } else { try base.encodeNil(forKey: .parentId) }
        try base.encode(timestamp, forKey: .timestamp)
        if let fd, !fd.isEmpty { try base.encode(fd, forKey: .fd) }
        var body = encoder.container(keyedBy: BodyKeys.self)
        switch self.body {
        case let .message(message): try body.encode(message, forKey: .message)
        case let .thinkingLevelChange(level): try body.encode(level, forKey: .thinkingLevel)
        case let .modelChange(provider, modelId):
            try body.encode(provider, forKey: .provider)
            try body.encode(modelId, forKey: .modelId)
        case let .usage(value): try value.encode(to: encoder)
        case let .compaction(value): try value.encode(to: encoder)
        case let .branchSummary(value): try value.encode(to: encoder)
        case let .custom(customType, data):
            try body.encode(customType, forKey: .customType)
            try body.encodeIfPresent(data, forKey: .data)
        case let .customMessage(value): try value.encode(to: encoder)
        case let .contextEdit(targetId, replacement):
            try body.encode(targetId, forKey: .targetId)
            if let replacement { try body.encode(replacement, forKey: .replacement) } else { try body.encodeNil(forKey: .replacement) }
        case let .label(targetId, label):
            try body.encode(targetId, forKey: .targetId)
            try body.encodeIfPresent(label, forKey: .label)
        case let .sessionInfo(name): try body.encodeIfPresent(name, forKey: .name)
        case let .unknown(_, fields):
            var dynamic = encoder.container(keyedBy: DynamicKey.self)
            for (key, value) in fields where !Self.baseKeys.contains(key) {
                try dynamic.encode(value, forKey: DynamicKey(key))
            }
        }
    }

    public var message: PIAgentMessage? { if case let .message(message) = body { message } else { nil } }
    /// A compaction is never erased (pi would still compact with it): undoing one means writing a later compaction.
    /// Decided by the type string, as `ConversationLine.isErased` is: a compaction line that does not decode as one (no
    /// system message, so an `.unknown` entry here) is not erased either, whatever its `fd.erased`.
    public var isErased: Bool {
        fd?.erased == true && type != ConversationFileFormat.EntryType.compaction
    }

    public var customType: String? {
        switch body {
        case let .custom(customType, _): customType
        case let .customMessage(value): value.customType
        default: nil
        }
    }

    /// True when this entry is a FlowDown `flowdown.compaction` custom entry (distinct from native pi `compaction`).
    public var isFlowDownCompaction: Bool {
        if case let .custom(customType, _) = body, customType == ConversationFileFormat.CustomType.compaction {
            return true
        }
        return false
    }

    /// Decoded compaction payload for either a native pi `compaction` entry or a valid `flowdown.compaction` custom entry.
    public var decodedCompaction: ConversationCompaction? {
        switch body {
        case let .compaction(compaction):
            return compaction
        case let .custom(customType, data) where customType == ConversationFileFormat.CustomType.compaction:
            guard let data else { return nil }
            return try? ConversationJSONCoding.decode(ConversationCompaction.self, from: data)
        default:
            return nil
        }
    }
}

struct DynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
}
