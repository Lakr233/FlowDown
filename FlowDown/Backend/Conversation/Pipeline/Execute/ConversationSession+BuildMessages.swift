import ChatClientKit
import Foundation
import Storage
import UIKit

enum ConversationSystemPromptBuilder {
    enum ContextPlacement { case finalUserMessage, systemMessages }
    static let contextSectionOpening = "<context>"
    static let contextSectionClosing = "</context>"

    static func contextPlacement(for modelID: ModelManager.ModelIdentifier) -> ContextPlacement {
        if #available(iOS 26.0, macCatalyst 26.0, *), modelID == AppleIntelligenceModel.shared.modelIdentifier { return .systemMessages }
        return modelID == PrivateCloudComputeCenter.modelIdentifier ? .systemMessages : .finalUserMessage
    }

    struct Input {
        let userText: String
        let modelName: String
        let modelWillExecuteTools: Bool
        var userMessageTimestamp: String?
        var contextPlacement: ContextPlacement = .finalUserMessage
    }

    struct Dependencies {
        let runtimeSystemInfoProvider: ((String) -> String)?
        var messageTimestampProvider: ((String) -> String)? = nil

        static func live() -> Dependencies {
            guard ModelManager.shared.includeDynamicSystemInfo else { return .init(runtimeSystemInfoProvider: nil, messageTimestampProvider: nil) }
            return .init(runtimeSystemInfoProvider: { runtimeSystemInfo(modelName: $0) }, messageTimestampProvider: { messageTimestampContext($0) })
        }
    }

    static func runtimeSystemInfo(modelName: String, localeIdentifier: String = Locale.current.identifier) -> String {
        String(localized:
            """
            Current context:
            Your Name: \(modelName)
            User Locale: \(localeIdentifier)
            """)
    }

    static func messageTimestampContext(_ timestamp: String) -> String { String(localized: "Current Time: \(timestamp)") }
    static var toolGuidance: String {
        String(localized:
            """
            Use the provided tools when they fit the user's request. Don't look up what is already given or easily inferred.
            """)
    }

    static func contextSection(_ blocks: [String]) -> String { ([contextSectionOpening, blocks.joined(separator: "\n\n"), contextSectionClosing]).joined(separator: "\n") }
    private static func formatTimestamp(_ timestamp: String?, using formatter: ((String) -> String)?) -> String? {
        timestamp?.nilIfEmpty.flatMap { formatter?($0).nilIfEmpty }
    }

    static func userMessageText(_ text: String, timestamp: String?, timestampFormatter: ((String) -> String)? = { messageTimestampContext($0) }) -> String {
        guard let formatted = formatTimestamp(timestamp, using: timestampFormatter) else { return text }
        return contextSection([formatted]) + "\n\n" + text
    }

    static func strippingContextSection(from text: String) -> String {
        let closing = contextSectionClosing + "\n\n"
        guard text.hasPrefix(contextSectionOpening), let end = text.range(of: closing) else { return text }
        return String(text[end.upperBound...])
    }

    static func appendMessages(to requestMessages: inout [ChatRequestBody.Message], input: Input, dependencies: Dependencies) async {
        var fixedBlocks: [String] = []
        if let runtime = dependencies.runtimeSystemInfoProvider?(input.modelName), runtime.nilIfEmpty != nil { fixedBlocks.append(runtime) }
        if input.modelWillExecuteTools { fixedBlocks.append(toolGuidance) }

        var systemMessages = fixedBlocks.map { ChatRequestBody.Message.system(content: .text($0)) }
        let userMessage: ChatRequestBody.Message
        switch input.contextPlacement {
        case .systemMessages:
            if let formatted = formatTimestamp(input.userMessageTimestamp, using: dependencies.messageTimestampProvider) {
                systemMessages.append(.system(content: .text(formatted)))
            }
            userMessage = .user(content: .text(input.userText))
        case .finalUserMessage:
            userMessage = .user(content: .text(userMessageText(input.userText, timestamp: input.userMessageTimestamp, timestampFormatter: dependencies.messageTimestampProvider)))
        }

        let leadingSystemCount = requestMessages.prefix {
            if case .system = $0 { return true }
            return false
        }.count
        requestMessages.insert(contentsOf: systemMessages, at: leadingSystemCount)
        requestMessages.append(userMessage)
    }
}

struct AssistantReplyVersion: Identifiable, Codable, Hashable, Sendable {
    static let maxCount = 10
    static let maxEncodedBytes = 256 * 1024

    let id: String
    let document: String
    let reasoningContent: String
    let thinkingDuration: TimeInterval
    let createdAt: Date

    init(id: String = UUID().uuidString, document: String, reasoningContent: String = "", thinkingDuration: TimeInterval = 0, createdAt: Date = .now) {
        self.id = id
        self.document = document
        self.reasoningContent = reasoningContent
        self.thinkingDuration = thinkingDuration
        self.createdAt = createdAt
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }()

    static func normalized(_ versions: [AssistantReplyVersion], maxCount: Int = Self.maxCount, maxEncodedBytes: Int = Self.maxEncodedBytes) -> [AssistantReplyVersion] {
        guard maxCount > 0, maxEncodedBytes > 0 else { return [] }
        var kept = Array(versions.filter { $0.document.nilIfEmpty != nil }.prefix(maxCount))
        while kept.count > 1, encodedByteCount(of: kept) > maxEncodedBytes { kept.removeLast() }
        if kept.count == 1, encodedByteCount(of: kept) > maxEncodedBytes { kept[0] = trimmed(kept[0], toFitBytes: maxEncodedBytes) }
        return kept
    }

    static func encodeJSONArray(_ versions: [AssistantReplyVersion]) -> [Any]? {
        (try? encoder.encode(versions)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) as? [Any] }
    }

    static func decodeJSONArray(_ object: Any?) -> [AssistantReplyVersion] {
        guard let object, JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]),
              let decoded = try? decoder.decode([AssistantReplyVersion].self, from: data)
        else { return [] }
        return decoded
    }

    static func encodedByteCount(of versions: [AssistantReplyVersion]) -> Int { (try? encoder.encode(versions).count) ?? Int.max }

    private static func trimmed(_ version: AssistantReplyVersion, toFitBytes limit: Int) -> AssistantReplyVersion {
        func make(_ doc: String) -> AssistantReplyVersion {
            AssistantReplyVersion(id: version.id, document: doc, reasoningContent: "", thinkingDuration: version.thinkingDuration, createdAt: version.createdAt)
        }
        let withoutReasoning = make(version.document)
        if encodedByteCount(of: [withoutReasoning]) <= limit { return withoutReasoning }
        let chars = Array(version.document)
        var low = 0
        var high = chars.count
        var best = ""
        while low <= high {
            let mid = (low + high) / 2
            let slice = String(chars[..<mid])
            if encodedByteCount(of: [make(slice)]) <= limit {
                best = slice
                low = mid + 1
            } else { high = mid - 1 }
        }
        return make(best)
    }
}

extension ConversationSession {
    private static let promptTimestampMetadataKey = "prompt_timestamp"
    private static let previousVersionsMetadataKey = "previous_versions"
    private static let versionCreatedAtMetadataKey = "version_created_at"
    private static let modelOutputMetadataKey = "model_output"
    private static let toolExtraFieldsMetadataKey = "tool_extra_fields"
    private static let toolCallGroupMetadataKey = "tool_call_group"
    private static let toolCallIndexMetadataKey = "tool_call_index"

    /// `rows` are copies for a caller off the main thread while a reply may be changing the live rows; nil reads those.
    func buildInitialRequestMessages(
        _ requestMessages: inout [ChatRequestBody.Message],
        _ modelCapabilities: Set<ModelCapabilities>,
        rows: [Message]? = nil,
        contextPlacement: ConversationSystemPromptBuilder.ContextPlacement = .finalUserMessage,
        includeDynamicSystemInfo: Bool = ModelManager.shared.includeDynamicSystemInfo,
        hasScriptTool: Bool = false,
    ) async {
        let stored = rows ?? messages
        let groups = toolCallGroups(in: stored)
        var replayedGroups: Set<String> = []
        for (index, message) in stored.enumerated() {
            if let group = toolCallGroup(of: message), let rows = groups[group], !rows.calls.isEmpty {
                if replayedGroups.insert(group).inserted { requestMessages.append(contentsOf: await replayToolCallGroup(rows, modelCapabilities: modelCapabilities)) }
                continue
            }
            switch message.role {
            case .system:
                if !message.document.isEmpty { requestMessages.append(.system(content: .text(message.document))) }
            case .user:
                requestMessages.append(
                    contentsOf: await makeMessageFromAttachments(
                        attachments(for: message.objectId).compactMap(\.editorAttachment),
                        modelCapabilities: modelCapabilities,
                        hasScriptTool: hasScriptTool,
                    ),
                )
                if !message.document.isEmpty {
                    let timestamp = (includeDynamicSystemInfo && contextPlacement == .finalUserMessage) ? promptTimestamp(of: message) : nil
                    requestMessages.append(.user(content: .text(ConversationSystemPromptBuilder.userMessageText(message.document, timestamp: timestamp))))
                } else { assertionFailure() }
            case .assistant:
                guard !message.document.isEmpty else { continue }
                let reasoning = message.reasoningContent.nilIfEmpty
                if documentIsPlaceholder(message), stored.indices.contains(index + 1), replaysStoredToolCall(stored[index + 1]) {
                    if let reasoning { requestMessages.append(.assistant(content: nil, reasoning: reasoning)) }
                    continue
                }
                requestMessages.append(.assistant(content: .text(message.document), reasoning: reasoning))
            case .webSearch:
                let results = message.webSearchStatus.searchResults.enumerated().map {
                    "<index>\($0 + 1)</index>\n<title>\($1.title)</title>\n<url>\($1.url.absoluteString)</url>\n<content>\($1.toolResult)</content>"
                }.joined(separator: "\n")
                if let replay = await replayStoredToolCall(from: message, output: results, emptyOutput: "Search completed with no results") {
                    requestMessages.append(contentsOf: replay)
                }
            case .toolHint:
                if let replay = await replayStoredToolCall(from: message, output: modelOutput(of: message) ?? message.toolStatus.message, emptyOutput: ModelToolOutput.emptyModelText) {
                    requestMessages.append(contentsOf: replay)
                }
            default: continue
            }
        }
    }

    private func replayStoredToolCall(from message: Message, output: String, emptyOutput: String) async -> [ChatRequestBody.Message]? {
        guard let toolRequest = decodeToolRequestFromToolMessage(message) else { return nil }
        let normalized = await normalizeStoredToolRequest(toolRequest)
        return [
            .assistant(content: nil, toolCalls: [.init(id: normalized.id, function: .init(name: normalized.name, arguments: normalized.args))]),
            .tool(content: .text(output.nilIfEmpty == nil ? emptyOutput : output), toolCallID: normalized.id),
        ]
    }

    /// Rows written by one assistant response that called tools: the assistant row, one row per call, and the rows holding images the calls returned.
    struct ToolCallGroupRows {
        var owner: Message?
        var calls: [(index: Int, row: Message)] = []
        var holders: [Message] = []
    }

    private func toolCallGroups(in stored: [Message]) -> [String: ToolCallGroupRows] {
        var groups: [String: ToolCallGroupRows] = [:]
        for message in stored {
            guard let group = toolCallGroup(of: message) else { continue }
            switch message.role {
            case .assistant: groups[group, default: .init()].owner = message
            case .toolHint where decodeToolRequestFromToolMessage(message) != nil:
                let index = (metadataDictionary(of: message)?[Self.toolCallIndexMetadataKey] as? NSNumber)?.intValue ?? Int.max
                groups[group, default: .init()].calls.append((index, message))
            case .user where isAttachmentHolder(message): groups[group, default: .init()].holders.append(message)
            default: continue
            }
        }
        return groups
    }

    /// Rebuilds what the live turn sent: one assistant message carrying every call, the results in call order, then the images the calls returned.
    private func replayToolCallGroup(_ rows: ToolCallGroupRows, modelCapabilities: Set<ModelCapabilities>) async -> [ChatRequestBody.Message] {
        var calls: [ChatRequestBody.Message.ToolCall] = []
        var results: [ChatRequestBody.Message] = []
        let ordered = rows.calls.enumerated().sorted { ($0.element.index, $0.offset) < ($1.element.index, $1.offset) }.map { $0.element.row }
        for row in ordered {
            guard let request = decodeToolRequestFromToolMessage(row) else { continue }
            calls.append(.init(id: request.id, function: .init(name: request.name, arguments: request.args), extraFields: toolExtraFields(of: row)))
            results.append(.tool(content: .text(modelOutput(of: row) ?? row.toolStatus.message), toolCallID: request.id))
        }
        let owner = rows.owner
        let content: ChatRequestBody.Message.MessageContent<String, [String]>? = owner.flatMap { owner in
            documentIsPlaceholder(owner) || owner.document.nilIfEmpty == nil ? nil : .text(owner.document)
        }
        var replay: [ChatRequestBody.Message] = [.assistant(content: content, toolCalls: calls, reasoning: owner?.reasoningContent.nilIfEmpty)]
        replay.append(contentsOf: results)
        for holder in rows.holders {
            // Not the text files the model wrote for the user: their text is in the call.
            let returned = attachments(for: holder.objectId).compactMap(\.editorAttachment).filter { $0.type != .text }
            replay.append(contentsOf: await makeMessageFromAttachments(returned, modelCapabilities: modelCapabilities))
        }
        return replay
    }

    private func metadataDictionary(of message: Message) -> [String: Any]? {
        message.metadata.flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) as? [String: Any] }
    }

    func subscriptionNotice(of message: Message) -> SubscriptionNotice? {
        guard let info = metadataDictionary(of: message), let code = info[FDConvDisplayRows.Key.errorCode] as? String,
              let modelID = info[FDConvDisplayRows.Key.modelId] as? String
        else { return nil }
        return SubscriptionNotice(code: code, modelID: modelID, date: message.creation)
    }

    private func writeMetadata(_ dict: [String: Any], to message: Message) {
        message.update(\.metadata, to: dict.isEmpty ? nil : (try? JSONSerialization.data(withJSONObject: dict, options: [.fragmentsAllowed])))
    }

    func encodeAdditionalInfoAndAttachToMessage(_ message: Message, dic: [String: Any]) {
        var existing = metadataDictionary(of: message) ?? [:]
        for (key, value) in dic { existing[key] = value }
        writeMetadata(existing, to: message)
    }

    func removeAdditionalInfoKeys(_ keys: [String], from message: Message) {
        guard var existing = metadataDictionary(of: message), keys.reduce(false, { existing.removeValue(forKey: $1) != nil || $0 }) else { return }
        writeMetadata(existing, to: message)
    }

    func recordPromptTimestamp(_ timestamp: String, on message: Message) {
        if let trimmed = timestamp.nilIfEmpty { encodeAdditionalInfoAndAttachToMessage(message, dic: [Self.promptTimestampMetadataKey: trimmed]) }
    }

    func promptTimestamp(of message: Message) -> String? {
        guard message.role == .user, !isAttachmentHolder(message) else { return nil }
        return (metadataDictionary(of: message)?[Self.promptTimestampMetadataKey] as? String)?.nilIfEmpty
    }

    func previousVersions(of message: Message) -> [AssistantReplyVersion] {
        AssistantReplyVersion.decodeJSONArray(metadataDictionary(of: message)?[Self.previousVersionsMetadataKey])
    }

    /// The versions to offer even where the turn shows no reply to put the button below: messages the user wrote are
    /// behind them (`FDConvDisplayRows.BranchSwitch.needsButton`), not only replies made by Retry.
    func versionsHoldingMessages(of message: Message) -> [AssistantReplyVersion] {
        let items = metadataDictionary(of: message)?[Self.previousVersionsMetadataKey]
        guard (items as? [[String: Any]])?.contains(where: { $0[FDConvDisplayRows.Key.holdsMessages] as? Bool == true }) == true else { return [] }
        return AssistantReplyVersion.decodeJSONArray(items)
    }

    func encodePreviousVersions(_ versions: [AssistantReplyVersion], on message: Message) {
        let normalized = AssistantReplyVersion.normalized(versions)
        guard !normalized.isEmpty else { return removeAdditionalInfoKeys([Self.previousVersionsMetadataKey], from: message) }
        if let encoded = AssistantReplyVersion.encodeJSONArray(normalized) { encodeAdditionalInfoAndAttachToMessage(message, dic: [Self.previousVersionsMetadataKey: encoded]) }
    }

    func currentVersionCreatedAt(of message: Message) -> Date {
        (metadataDictionary(of: message)?[Self.versionCreatedAtMetadataKey] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000.0) } ?? message.creation
    }

    func makeReplyVersion(from message: Message) -> AssistantReplyVersion? {
        guard message.role == .assistant, let trimmed = message.document.nilIfEmpty,
              !documentIsPlaceholder(message), !MessageListView.emptyReplyPlaceholders.contains(trimmed),
              ReplyErrorDocument.description(in: trimmed, isStreaming: false) == nil
        else { return nil }
        return AssistantReplyVersion(document: message.document, reasoningContent: message.reasoningContent, thinkingDuration: message.thinkingDuration, createdAt: currentVersionCreatedAt(of: message))
    }

    func capturedPreviousVersionsForRetry(triggeredBy messageIdentifier: Message.ID, nearestUserMessage: Message) -> [AssistantReplyVersion] {
        let replaced: Message? = {
            if let triggered = self.message(for: messageIdentifier), triggered.role == .assistant { return triggered }
            guard let userIndex = messages.firstIndex(where: { $0.objectId == nearestUserMessage.objectId }) else { return nil }
            var candidate: Message?
            for message in messages[(userIndex + 1)...] {
                if message.role == .user, !isAttachmentHolder(message) { break }
                if message.role == .assistant, makeReplyVersion(from: message) != nil || !previousVersions(of: message).isEmpty { candidate = message }
            }
            return candidate
        }()
        guard let replaced else { return [] }
        var versions = previousVersions(of: replaced)
        if let current = makeReplyVersion(from: replaced) { versions.insert(current, at: 0) }
        return AssistantReplyVersion.normalized(versions)
    }

    func attachCarriedPreviousVersions(_ versions: [AssistantReplyVersion], afterUserMessageID userMessageID: Message.ID) {
        guard !versions.isEmpty,
              let userIndex = messages.firstIndex(where: { $0.objectId == userMessageID }),
              let target = messages[(userIndex + 1)...].last(where: { $0.role == .assistant && makeReplyVersion(from: $0) != nil })
        else { return }
        encodePreviousVersions(versions, on: target)
    }

    func restorePreviousVersion(id versionID: String, for messageIdentifier: Message.ID) {
        if let engine { return engine.afterStopping { engine.selectBranch(versionID) } }
        guard !isReadOnlyMigrationFallback else { return }
        cancelCurrentTask { [self] in
            guard let message = self.message(for: messageIdentifier), message.role == .assistant else { return }
            var versions = previousVersions(of: message)
            guard let index = versions.firstIndex(where: { $0.id == versionID }) else { return }
            let selected = versions.remove(at: index)
            if let current = makeReplyVersion(from: message) { versions.insert(current, at: 0) }
            message.update(\.document, to: selected.document)
            message.update(\.reasoningContent, to: selected.reasoningContent)
            message.update(\.thinkingDuration, to: selected.thinkingDuration)
            encodeAdditionalInfoAndAttachToMessage(message, dic: [Self.versionCreatedAtMetadataKey: selected.createdAt.timeIntervalSince1970 * 1000.0])
            encodePreviousVersions(versions, on: message)
            notifyMessagesDidChange()
        }
    }

    func encodeToolRequestAndAttachToToolMessage(_ toolRequest: ToolRequest, message: Message) {
        let predic = (try? JSONEncoder().encode(toolRequest)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) as? [String: Any] } ?? [:]
        encodeAdditionalInfoAndAttachToMessage(message, dic: ["tool_request": predic])
        logger.debugFile("[*] encoded tool request \(toolRequest.name) to message \(message.objectId)")
    }

    /// Stores a call the way it was sent: the request, its provider fields, and its place among the calls of one response.
    func recordToolCall(_ toolRequest: ToolRequest, group: String, index: Int, on message: Message) {
        encodeToolRequestAndAttachToToolMessage(toolRequest, message: message)
        var info: [String: Any] = [Self.toolCallGroupMetadataKey: group, Self.toolCallIndexMetadataKey: index]
        if let extraFields = toolRequest.extraFields,
           let encoded = (try? JSONEncoder().encode(extraFields)).flatMap({ try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) })
        { info[Self.toolExtraFieldsMetadataKey] = encoded }
        encodeAdditionalInfoAndAttachToMessage(message, dic: info)
    }

    func toolExtraFields(of message: Message) -> [String: AnyCodingValue]? {
        guard let object = metadataDictionary(of: message)?[Self.toolExtraFieldsMetadataKey],
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])
        else { return nil }
        return try? JSONDecoder().decode([String: AnyCodingValue].self, from: data)
    }

    func markToolCallGroup(_ group: String, on message: Message) { encodeAdditionalInfoAndAttachToMessage(message, dic: [Self.toolCallGroupMetadataKey: group]) }
    func toolCallGroup(of message: Message) -> String? { (metadataDictionary(of: message)?[Self.toolCallGroupMetadataKey] as? String)?.nilIfEmpty }

    /// Keeps the text the model received for a call, which later turns replay as is. `toolStatus.message` is display text only.
    func recordModelOutput(_ text: String, on message: Message) {
        encodeAdditionalInfoAndAttachToMessage(message, dic: [Self.modelOutputMetadataKey: text])
    }

    func modelOutput(of message: Message) -> String? {
        if let stored = metadataDictionary(of: message)?[Self.modelOutputMetadataKey] as? String { return stored }
        return toolCallGroup(of: message) == nil ? nil : message.toolStatus.message
    }

    func markDocumentAsPlaceholder(_ message: Message) { encodeAdditionalInfoAndAttachToMessage(message, dic: ["placeholder_document": message.document]) }
    func documentIsPlaceholder(_ message: Message) -> Bool { (metadataDictionary(of: message)?["placeholder_document"] as? String) == message.document }
    func markAsAttachmentHolder(_ message: Message) { encodeAdditionalInfoAndAttachToMessage(message, dic: ["attachment_holder": true]) }
    func isAttachmentHolder(_ message: Message) -> Bool { metadataDictionary(of: message)?["attachment_holder"] as? Bool ?? false }
    private func replaysStoredToolCall(_ message: Message) -> Bool { (message.role == .toolHint || message.role == .webSearch) && decodeToolRequestFromToolMessage(message) != nil }

    func decodeToolRequestFromToolMessage(_ message: Message) -> ToolRequest? {
        guard let dic = metadataDictionary(of: message)?["tool_request"], let data = try? JSONSerialization.data(withJSONObject: dic, options: [.fragmentsAllowed]) else { return nil }
        return try? JSONDecoder().decode(ToolRequest.self, from: data)
    }

    func normalizeStoredToolRequest(_ request: ToolRequest) async -> ToolRequest {
        await Self.normalizeStoredToolRequest(request)
    }

    /// A call replayed from a row without a group: arguments trimmed, or rebuilt from the tool's schema when empty.
    static func normalizeStoredToolRequest(_ request: ToolRequest) async -> ToolRequest {
        let definition = await ModelToolsManager.shared.makeToolSet().definition(named: request.name)
        return ToolCallArgumentRepair.normalize(request: request, using: definition.map { [$0] })
    }

    func makeMessageFromAttachments(
        _ attachments: [RichEditorView.Object.Attachment],
        modelCapabilities: Set<ModelCapabilities>,
        hasScriptTool: Bool = false,
    ) async -> [ChatRequestBody.Message] {
        await ConversationAttachmentRenderer.messages(
            for: attachments,
            modelCapabilities: modelCapabilities,
            hasScriptTool: hasScriptTool,
        )
    }
}

/// How each attachment goes into a request: one user message per attachment, or nothing. Shared by the session and the
/// kwwk bridge (`KWWKProjectionBridge`), so both send the same bytes.
enum ConversationAttachmentRenderer {
    static func messages(
        for attachments: [RichEditorView.Object.Attachment],
        modelCapabilities: Set<ModelCapabilities>,
        hasScriptTool: Bool = false,
    ) async -> [ChatRequestBody.Message] {
        let supportsVision = modelCapabilities.contains(.visual)
        let supportsAudio = modelCapabilities.contains(.auditory)
        var result: [ChatRequestBody.Message] = []
        for attach in attachments {
            if let rendered = await message(
                for: attach,
                supportsVision: supportsVision,
                supportsAudio: supportsAudio,
                hasScriptTool: hasScriptTool,
            ) {
                result.append(rendered)
            }
        }
        return result
    }

    static func formattedTextAttachment(_ attachment: RichEditorView.Object.Attachment, hasScriptTool: Bool) -> String {
        guard attachment.isTruncated else {
            return "[\(attachment.name)]\n\(attachment.textRepresentation)"
        }
        let totalLines = attachment.totalLines ?? LargeTextAttachmentProcessor.countLines(in: attachment.textRepresentation)
        let totalCharacters = attachment.totalCharacters ?? attachment.textRepresentation.count
        let prefix = "This text attachment exceeds the inline limit (200 lines or 65,535 characters): total \(totalLines) lines, \(totalCharacters) characters. Only the beginning and end are shown below."
        let header: String
        if let file = attachment.conversationFile, !file.isEmpty {
            if hasScriptTool {
                let escapedFile = file
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                header = "[\(prefix) The full file is saved in the current conversation folder as \"\(file)\". Use flowdown_script with Chat.readFile(\"\(escapedFile)\", {startLine, lineCount}) or Chat.listFiles() to read or search the rest of the file.]"
            } else {
                header = "[\(prefix) The full file is saved in the current conversation folder as \"\(file)\", but Advanced Features is not enabled for this request, so the rest of the file cannot be read.]"
            }
        } else {
            header = "[\(prefix) The full file is not available in the conversation folder, so the rest of the file cannot be read.]"
        }
        return "[\(attachment.name)]\n\(header)\n\n\(attachment.textRepresentation)"
    }

    static func message(
        for attachment: RichEditorView.Object.Attachment,
        supportsVision: Bool,
        supportsAudio: Bool,
        hasScriptTool: Bool = false,
    ) async -> ChatRequestBody.Message? {
        func namedText(_ body: String) -> String { "[\(attachment.name)]\n\(body)" }
        switch attachment.type {
        case .text: return .user(content: .text(formattedTextAttachment(attachment, hasScriptTool: hasScriptTool)))
        case .image:
            guard supportsVision else {
                guard !attachment.textRepresentation.isEmpty else {
                    logger.infoFile("[-] image attachment ignored because not processed")
                    return nil
                }
                return .user(content: .text(namedText(attachment.textRepresentation)))
            }
            guard let payload = ImageAttachmentProcessor.sendablePayload(for: attachment.imageRepresentation),
                  let url = URL(string: "data:\(payload.mimeType);base64,\(payload.data.base64EncodedString())")
            else {
                assertionFailure()
                return nil
            }
            var parts: [ChatRequestBody.Message.ContentPart] = [.imageURL(url)]
            if !attachment.textRepresentation.isEmpty { parts.append(.text(attachment.textRepresentation)) }
            return .user(content: .parts(parts))
        case .audio:
            guard supportsAudio else {
                if let description = attachment.textRepresentation.nilIfEmpty { return .user(content: .text(namedText(description))) }
                return .user(content: .text("Audio attachment \"\(attachment.name)\" was skipped because the active model does not support audio input."))
            }
            do {
                let content = try await AudioTranscoder.transcode(data: attachment.imageRepresentation, fileExtension: "m4a", output: .compressedQualityWAV)
                let caption = attachment.textRepresentation.nilIfEmpty.map(namedText) ?? "[\(attachment.name)]"
                return .user(content: .parts([.audioBase64(content.data.base64EncodedString(), format: "wav"), .text(caption)]))
            } catch {
                logger.errorFile("[-] audio attachment transcoding failed: \(error.logCode)")
                return .user(content: .text("Audio attachment \"\(attachment.name)\" was skipped because transcoding failed."))
            }
        }
    }
}
