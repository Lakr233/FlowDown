import ChatClientKit
import CryptoKit
import Foundation
import Storage

/// Why the request about to be sent no longer starts with the last one sent in the conversation.
enum PromptCacheResetReason: Equatable {
    case modelChanged, toolsChanged, earlierMessagesChanged, systemPromptChanged, other

    var hintText: String {
        switch self {
        case .modelChanged: String(localized: "Inference cache reset: the model changed.")
        case .toolsChanged: String(localized: "Inference cache reset: the available tools changed.")
        case .earlierMessagesChanged: String(localized: "Inference cache reset: earlier messages changed.")
        case .systemPromptChanged: String(localized: "Inference cache reset: the system prompt changed.")
        case .other: String(localized: "Inference cache reset.")
        }
    }
}

/// A request reduced to what prompt caching depends on. Messages are compared after adjacent assistant
/// messages merge, as they go on the wire.
struct PromptCacheSnapshot: Equatable {
    let model: String
    let options: String
    let tools: Data
    let system: [Data]
    let messages: [Data]
    let historyCount: Int

    init(
        model: String,
        options: String = "",
        tools: [ChatRequestBody.Tool]?,
        messages: [ChatRequestBody.Message],
        historyCount: Int,
        preservesReasoning: Bool,
    ) {
        let encoder = Self.encoder(preservesReasoning: preservesReasoning)
        var system: [Data] = []
        var others: [ChatRequestBody.Message] = []
        for message in messages {
            if message.isSystemMessage {
                system.append(Self.digest(message, encoder))
            } else {
                others.append(message)
            }
        }
        let history = min(max(0, historyCount), others.count)
        self.model = model
        self.options = options
        self.tools = Self.digest(tools ?? [], encoder)
        self.system = system
        self.messages = ChatRequest.mergeAssistantMessages(others).map { Self.digest($0, encoder) }
        self.historyCount = ChatRequest.mergeAssistantMessages(Array(others.prefix(history))).count
    }

    /// Nil when this request continues `previous`. When the turn re-sends a message (retry, edit and resend),
    /// only the history before it has to be part of `previous`, since the re-sent turn carries a new timestamp.
    func resetReason(since previous: PromptCacheSnapshot, resendingTurn: Bool) -> PromptCacheResetReason? {
        let continues = resendingTurn ? previous.messages.starts(with: messages.prefix(historyCount)) : messages.starts(with: previous.messages)
        if model == previous.model, options == previous.options, tools == previous.tools, system == previous.system, continues { return nil }
        if model != previous.model { return .modelChanged }
        if options != previous.options { return .other }
        if tools != previous.tools { return .toolsChanged }
        if system != previous.system { return .systemPromptChanged }
        if !continues { return .earlierMessagesChanged }
        return .other
    }

    static func encoder(preservesReasoning: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.userInfo[.preservesReasoningContent] = preservesReasoning
        return encoder
    }

    static func digest(_ value: some Encodable, _ encoder: JSONEncoder) -> Data {
        Data(SHA256.hash(data: (try? encoder.encode(value)) ?? Data()))
    }
}

extension ChatRequestBody.Message {
    var isSystemMessage: Bool {
        if case .system = self { return true }
        return false
    }

    var isToolResult: Bool {
        if case .tool = self { return true }
        return false
    }
}

extension ModelManager {
    /// Which model serves the request (`model`) and the request settings that come with it (`options`).
    func promptCacheModelKey(for identifier: ModelIdentifier) -> (model: String, options: String) {
        guard let model = cloudModel(identifier: identifier) else { return (identifier, "") }
        let fields = (try? JSONSerialization.data(withJSONObject: modelBodyFields(for: identifier), options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let roles = [ModelCapabilities.developerRole, .preservedThinking].map { model.capabilities.contains($0) ? "1" : "0" }.joined()
        return ([identifier, model.model_identifier, model.endpoint, String(describing: model.response_format)].joined(separator: "\n"), [fields, roles].joined(separator: "\n"))
    }
}

extension ConversationSession {
    /// Image attachments are stored as the bytes a request carries: clean JPEG and PNG as they are, anything else compressed once.
    /// New pictures are already clean when added; this catches older ones sent again, which can be camera photos or other formats.
    static func withSendableImage(_ attachment: RichEditorView.Object.Attachment) -> RichEditorView.Object.Attachment {
        guard attachment.type == .image, !attachment.imageRepresentation.isEmpty,
              !ImageAttachmentProcessor.isSendableAsStored(attachment.imageRepresentation),
              let processed = ImageAttachmentProcessor.process(data: attachment.imageRepresentation)
        else { return attachment }
        var converted = attachment
        converted.imageRepresentation = processed.data
        return converted
    }

    /// Whether `userMessageID` is the last message the user wrote here, so sending it again repeats the history before it.
    func isLastUserMessage(_ userMessageID: Message.ID) -> Bool {
        messages.last { $0.role == .user && !isAttachmentHolder($0) }?.objectId == userMessageID
    }

    /// Redo (Edit) of the last user message: the edited text comes back through the composer, so the next send here repeats
    /// the history before it. Main thread only; `doInfere` takes it and passes it down with the turn.
    func noteResending(_ userMessageID: Message.ID) {
        assert(Thread.isMainThread)
        if let engine { return engine.afterStopping { engine.noteResending(userMessageID) } }
        resendsLastMessageOnNextSend = isLastUserMessage(userMessageID)
    }

    /// Validates that the request fits within the model's context length limit (never silently dropping messages, even
    /// after tool calls) and compares cloud requests against the previous request to emit prompt-cache reset hints.
    func prepareRequestForSending(
        _ requestMessages: [ChatRequestBody.Message],
        modelID: ModelManager.ModelIdentifier,
        tools: [ChatRequestBody.Tool]?,
        historyCount: Int,
        followsToolCalls _: Bool = false,
        resendingTurn: Bool = false,
    ) async throws -> [ChatRequestBody.Message] {
        let manager = ModelManager.shared
        let contextLength = manager.modelContextLength(identifier: modelID)
        let preservesReasoning = manager.modelCapabilities(identifier: modelID).contains(.preservedThinking)
        let modelKey = manager.promptCacheModelKey(for: modelID)
        let comparesRequests = manager.cloudModel(identifier: modelID) != nil
        let snapshot = try await Task.detached(priority: .userInitiated) {
            try Self.validateContextLimit(
                requestMessages,
                tools: tools,
                contextLength: contextLength,
                preservesReasoning: preservesReasoning,
            )
            return comparesRequests ? PromptCacheSnapshot(
                model: modelKey.model,
                options: modelKey.options,
                tools: tools,
                messages: requestMessages,
                historyCount: historyCount,
                preservesReasoning: preservesReasoning,
            ) : nil
        }.value

        var reset: PromptCacheResetReason?
        if let snapshot {
            reset = lastSentRequest.flatMap { snapshot.resetReason(since: $0, resendingTurn: resendingTurn) }
            lastSentRequest = snapshot
        }
        if let reset {
            Logger.model.infoFile("prompt cache reset for conversation \(id): \(reset)")
            appendNewMessage(role: .hint) { $0.update(\.document, to: reset.hintText) }
            await requestUpdate()
        }
        return requestMessages
    }

    /// Strict context-length validation: throws `KWWKContextPolicy.overflowError` whenever the estimated request exceeds
    /// `contextLength` (skipping `.infinity`). Never silently removes messages.
    static func validateContextLimit(
        _ messages: [ChatRequestBody.Message],
        tools: [ChatRequestBody.Tool]?,
        contextLength: Int,
        preservesReasoning: Bool,
    ) throws {
        guard KWWKContextPolicy.enforcesHardLimit(for: contextLength) else { return }
        let estimated = ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(
            input: messages,
            tools: tools ?? [],
            includingReasoning: preservesReasoning,
        )
        Logger.model.debugFile("estimated token count: \(estimated)")
        if estimated > contextLength {
            Logger.model.errorFile("request exceeds context length limit (\(estimated) > \(contextLength))")
            throw KWWKContextPolicy.overflowError
        }
    }
}
