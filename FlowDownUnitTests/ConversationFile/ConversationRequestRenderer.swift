@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage

/// Builds `[ChatRequestBody.Message]` from a conversation file's projection the way `buildInitialRequestMessages`
/// builds it from rows today, so the two can be compared byte for byte. Step 2 moves this into the app.
///
/// Mapping (rows → records → request):
/// - system: `.system(text)` when not empty.
/// - user: one message per attachment block (rebuilt from the package files and rendered by the app's own attachment
///   path), then the text with the `prompt_timestamp` prefix when `includeDynamicSystemInfo` and the placement is the
///   final user message (not for attachment holders).
/// - assistant with toolCall blocks and a `fd.toolCallGroup`: the group replay — one assistant (owner text unless it is a
///   placeholder, trimmed reasoning, calls with `fd.argumentsText` and `fd.extraFields`), the results in call order,
///   then the attachment messages of the group's holders (their text is not sent, as today).
/// - assistant with toolCall blocks and no group (`<row>.call`): the legacy replay — calls normalized against the
///   current tools, no extra fields, then the result.
/// - other assistants: skipped when the document is empty; a placeholder right before a legacy call sends only its
///   reasoning; else `.assistant(text, reasoning)`. A reasoning-only reply is sent as "Empty message." because
///   `refreshContentsFromDatabase` puts that text on such rows in memory.
/// - toolResult records are sent only with their call (Ato 5186 point 3), and a call takes its result from the records
///   after it and before the next assistant only (review item 3: ids such as `call_0` repeat across turns); hints never.
/// - an erased assistant that kept its tool calls (a deleted reply) has only those calls: it replays like a group whose
///   assistant row is gone, with no text and no reasoning.
struct ConversationRequestRenderer {
    var placement: ConversationSystemPromptBuilder.ContextPlacement = .finalUserMessage
    var includeDynamicSystemInfo = true
    var files: [String: Data] = [:]
    /// The app's per-attachment rendering (`makeMessageFromAttachments`).
    var renderAttachments: ([RichEditorView.Object.Attachment]) async -> [ChatRequestBody.Message]
    /// `normalizeStoredToolRequest` for calls stored without a group.
    var normalizeLegacyCall: (ToolRequest) async -> ToolRequest

    private struct Item {
        let entry: ConversationEntry
        let message: ConversationJSON?
    }

    func render(_ projection: ConversationTree.Projection) async -> [ChatRequestBody.Message] {
        var items: [Item] = []
        for projected in projection.entries {
            if projected.messages.isEmpty { items.append(Item(entry: projected.entry, message: nil)) }
            for message in projected.messages { items.append(Item(entry: projected.entry, message: message)) }
        }
        var holders: [String: [ConversationJSON]] = [:]
        for item in items {
            guard let message = item.message, message["role"]?.stringValue == "user" else { continue }
            if message["fd"]?["attachmentHolder"]?.boolValue == true, let group = message["fd"]?["toolCallGroup"]?.stringValue {
                holders[group, default: []].append(message)
            }
        }

        var output: [ChatRequestBody.Message] = []
        var replayedGroups: Set<String> = []
        var sentResults: Set<String> = []
        for (index, item) in items.enumerated() {
            guard let message = item.message else { continue }
            switch message["role"]?.stringValue {
            case "system":
                let text = Self.text(of: message)
                if !text.isEmpty { output.append(.system(content: .text(text))) }
            case "user":
                if let group = message["fd"]?["toolCallGroup"]?.stringValue, replayedGroups.contains(group),
                   message["fd"]?["attachmentHolder"]?.boolValue == true
                { continue }
                output.append(contentsOf: await attachmentMessages(of: message))
                let text = Self.documentText(of: message)
                if !text.isEmpty {
                    let isHolder = message["fd"]?["attachmentHolder"]?.boolValue == true
                    let stamp = (includeDynamicSystemInfo && placement == .finalUserMessage && !isHolder)
                        ? message["fd"]?["promptTimestamp"]?.stringValue.flatMap(\.nilIfEmpty) : nil
                    output.append(.user(content: .text(ConversationSystemPromptBuilder.userMessageText(text, timestamp: stamp))))
                }
            case "assistant":
                let calls = (message["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "toolCall" }
                let group = message["fd"]?["toolCallGroup"]?.stringValue
                let results = Self.results(answering: items, at: index)
                if !calls.isEmpty, let group {
                    replayedGroups.insert(group)
                    output.append(contentsOf: await groupReplay(message, calls: calls, group: group, results: results, holders: holders[group] ?? [], sent: &sentResults))
                    continue
                }
                if !calls.isEmpty {
                    output.append(contentsOf: await legacyReplay(calls: calls, results: results, sent: &sentResults))
                    continue
                }
                let document = Self.assistantDocument(of: message)
                let reasoning = Self.thinking(of: message).nilIfEmpty
                let media = await attachmentMessages(of: message)
                if !document.isEmpty {
                    if message["fd"]?["placeholder"] != nil, Self.replaysStoredCall(items, after: index) {
                        if let reasoning { output.append(.assistant(content: nil, reasoning: reasoning)) }
                    } else {
                        output.append(.assistant(content: .text(document), reasoning: reasoning))
                    }
                }
                output.append(contentsOf: media)
            default:
                continue
            }
        }
        return output
    }

    // MARK: Tool Calls

    private func groupReplay(_ message: ConversationJSON, calls: [ConversationJSON], group _: String, results: [String: ConversationJSON], holders: [ConversationJSON], sent: inout Set<String>) async -> [ChatRequestBody.Message] {
        var toolCalls: [ChatRequestBody.Message.ToolCall] = []
        var toolMessages: [ChatRequestBody.Message] = []
        var resultMedia: [ChatRequestBody.Message] = []
        for call in calls {
            guard let request = Self.request(of: call) else { continue }
            toolCalls.append(.init(id: request.id, function: .init(name: request.name, arguments: request.args), extraFields: Self.extraFields(of: call)))
            if let result = results[request.id] {
                sent.insert(request.id)
                toolMessages.append(.tool(content: .text(Self.text(of: result)), toolCallID: request.id))
                resultMedia.append(contentsOf: await attachmentMessages(of: result))
            }
        }
        let isPlaceholder = message["fd"]?["placeholder"] != nil
        let document = Self.assistantDocument(of: message)
        let content: ChatRequestBody.Message.MessageContent<String, [String]>? = isPlaceholder || document.nilIfEmpty == nil ? nil : .text(document)
        var replay: [ChatRequestBody.Message] = [.assistant(content: content, toolCalls: toolCalls, reasoning: Self.thinking(of: message).nilIfEmpty)]
        replay.append(contentsOf: toolMessages)
        replay.append(contentsOf: resultMedia)
        for holder in holders { replay.append(contentsOf: await attachmentMessages(of: holder)) }
        replay.append(contentsOf: await attachmentMessages(of: message))
        return replay
    }

    private func legacyReplay(calls: [ConversationJSON], results: [String: ConversationJSON], sent: inout Set<String>) async -> [ChatRequestBody.Message] {
        var replay: [ChatRequestBody.Message] = []
        for call in calls {
            guard let stored = Self.request(of: call) else { continue }
            let request = await normalizeLegacyCall(stored)
            replay.append(.assistant(content: nil, toolCalls: [.init(id: request.id, function: .init(name: request.name, arguments: request.args))]))
            if let result = results[stored.id] {
                sent.insert(stored.id)
                replay.append(.tool(content: .text(Self.text(of: result)), toolCallID: request.id))
                replay.append(contentsOf: await attachmentMessages(of: result))
            }
        }
        return replay
    }

    /// The tool results that answer the assistant at `index`: those after it and before the next assistant, as the
    /// projection pairs them (the first one for an id).
    private static func results(answering items: [Item], at index: Int) -> [String: ConversationJSON] {
        var results: [String: ConversationJSON] = [:]
        for item in items[(index + 1)...] {
            guard let message = item.message else { continue }
            let role = message["role"]?.stringValue
            if role == "assistant" { break }
            if role == "toolResult", let id = message["toolCallId"]?.stringValue, results[id] == nil { results[id] = message }
        }
        return results
    }

    /// `replaysStoredToolCall(stored[index + 1])`: the next record carries a call (the synthesized `<row>.call`, or a
    /// tool result whose call sits in an earlier record).
    private static func replaysStoredCall(_ items: [Item], after index: Int) -> Bool {
        guard items.indices.contains(index + 1), let next = items[index + 1].message else { return false }
        switch next["role"]?.stringValue {
        case "assistant": return (next["content"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "toolCall" }
        case "toolResult": return !(next["toolCallId"]?.stringValue ?? "").isEmpty
        default: return false
        }
    }

    /// The stored request as `decodeToolRequestFromToolMessage` decodes it (`JSONDecoder`, no trimming).
    static func request(of call: ConversationJSON) -> ToolRequest? {
        guard let id = call["id"]?.stringValue, let name = call["name"]?.stringValue else { return nil }
        let args = call["fd"]?["argumentsText"]?.stringValue ?? String(decoding: (call["arguments"] ?? .object([:])).canonicalData(), as: UTF8.self)
        let object: ConversationJSON = .object(["id": .string(id), "name": .string(name), "args": .string(args)])
        return try? JSONDecoder().decode(ToolRequest.self, from: object.canonicalData())
    }

    static func extraFields(of call: ConversationJSON) -> [String: AnyCodingValue]? {
        guard let fields = call["fd"]?["extraFields"], fields != .null else { return nil }
        return try? JSONDecoder().decode([String: AnyCodingValue].self, from: fields.canonicalData())
    }

    // MARK: Content

    static func text(of message: ConversationJSON) -> String {
        switch message["content"] {
        case let .string(text): return text
        case let .array(blocks):
            return blocks.filter { $0["type"]?.stringValue == "text" && $0["fd"]?["kind"] == nil }.compactMap { $0["text"]?.stringValue }.joined()
        default: return ""
        }
    }

    static func thinking(of message: ConversationJSON) -> String {
        (message["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "thinking" }.compactMap { $0["thinking"]?.stringValue }.joined()
    }

    static func hasAttachments(of message: ConversationJSON) -> Bool {
        (message["content"]?.arrayValue ?? []).contains { block in
            switch (block["type"]?.stringValue, block["fd"]?["kind"]?.stringValue) {
            case ("image", _): return block["fd"] != nil || !(block["data"]?.stringValue ?? "").isEmpty
            case ("text", "audio"), ("text", "document"): return true
            default: return false
            }
        }
    }

    /// The row's document: the text blocks, or the placeholder text kept in `fd.placeholder`; a reasoning-only reply
    /// gets the in-memory "Empty message." of `refreshContentsFromDatabase` (unless it carries attachments).
    static func assistantDocument(of message: ConversationJSON) -> String {
        if let placeholder = message["fd"]?["placeholder"]?.stringValue { return placeholder }
        let text = text(of: message)
        if text.nilIfEmpty == nil, !thinking(of: message).isEmpty, !hasAttachments(of: message) { return String(localized: "Empty message.") }
        return text
    }

    /// The user's own text: text blocks without `fd` (attachment blocks carry `fd.kind`).
    static func documentText(of message: ConversationJSON) -> String {
        switch message["content"] {
        case let .string(text): return text
        case let .array(blocks):
            return blocks.filter { $0["type"]?.stringValue == "text" && $0["fd"]?["kind"] == nil }.compactMap { $0["text"]?.stringValue }.joined()
        default: return ""
        }
    }

    // MARK: Attachments

    func editorAttachments(of message: ConversationJSON) -> [RichEditorView.Object.Attachment] {
        (message["content"]?.arrayValue ?? []).compactMap { block -> RichEditorView.Object.Attachment? in
            guard let fd = block["fd"], fd != .null else { return nil }
            let type: RichEditorView.Object.Attachment.AttachmentType
            switch (block["type"]?.stringValue, fd["kind"]?.stringValue) {
            case ("image", _): type = .image
            case ("text", "audio"): type = .audio
            case ("text", "document"): type = .text
            default: return nil
            }
            let file = fd["file"]?.stringValue.flatMap { files[$0] } ?? Data()
            let preview = fd["preview"]?.stringValue.flatMap { files[$0] } ?? Data()
            let text = type == .text ? String(decoding: file, as: UTF8.self) : (fd["description"]?.stringValue ?? "")
            return .init(
                id: fd["id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID(), type: type, name: fd["name"]?.stringValue ?? "",
                previewImage: preview, imageRepresentation: type == .text ? Data() : file, textRepresentation: text,
                storageSuffix: fd["storageSuffix"]?.stringValue ?? "",
                isTruncated: fd["truncated"]?.boolValue ?? false,
                totalLines: fd["totalLines"]?.int64Value.map(Int.init),
                totalCharacters: fd["totalCharacters"]?.int64Value.map(Int.init),
                originalByteCount: fd["bytes"]?.int64Value,
                conversationFile: fd["conversationFile"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            )
        }
    }

    func attachmentMessages(of message: ConversationJSON) async -> [ChatRequestBody.Message] {
        let attachments = editorAttachments(of: message)
        guard !attachments.isEmpty else { return [] }
        return await renderAttachments(attachments)
    }

    // MARK: Bytes

    /// Wire bytes for comparison: sorted keys, reasoning included.
    static func encoded(_ messages: [ChatRequestBody.Message]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.userInfo[.preservesReasoningContent] = true
        return try encoder.encode(messages)
    }
}
