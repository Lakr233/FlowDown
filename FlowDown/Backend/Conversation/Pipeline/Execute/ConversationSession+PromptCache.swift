import ChatClientKit
import CryptoKit
import Foundation
import Storage

/// Why the request about to be sent no longer starts with the last one sent in the conversation.
enum PromptCacheResetReason: Equatable {
    case modelChanged, toolsChanged, contextTrimmed, earlierMessagesChanged, systemPromptChanged, other

    var hintText: String {
        switch self {
        case .modelChanged: String(localized: "Inference cache reset: the model changed.")
        case .toolsChanged: String(localized: "Inference cache reset: the available tools changed.")
        case .contextTrimmed: String(localized: "Inference cache reset: earlier messages were left out to fit the context length.")
        case .earlierMessagesChanged: String(localized: "Inference cache reset: earlier messages changed.")
        case .systemPromptChanged: String(localized: "Inference cache reset: the system prompt changed.")
        case .other: String(localized: "Inference cache reset.")
        }
    }
}

/// Where earlier messages are cut to fit the context: the first `evictedCount` non-system messages are left out
/// and `note` goes after the system messages. Kept per model and context length, and reused as is until a request
/// to that model no longer fits.
struct ContextCut: Sendable {
    let id = UUID()
    let evictedCount: Int
    let evictedDigest: Data
    let note: ChatRequestBody.Message?

    static let targetRatio = 0.7
    static let notePrefix = "The following messages were summarized due to context length limits:\n"

    /// A cut made for one model and context length is never used for another, which computes its own from the full list.
    static func key(model: ModelManager.ModelIdentifier, contextLength: Int) -> String { "\(model)\n\(contextLength)" }
}

struct TrimmedRequest {
    var messages: [ChatRequestBody.Message]
    var noteIndex: Int?
    var cut: ContextCut?
    var evictedCount: Int { cut?.evictedCount ?? 0 }
}

/// A request reduced to what prompt caching depends on, compared before the sanitizer merges system messages
/// so a cut note and a changed system prompt stay apart. Messages are compared after adjacent assistant
/// messages merge, as they go on the wire.
struct PromptCacheSnapshot: Equatable {
    let model: String
    let options: String
    let tools: Data
    let system: [Data]
    let contextCut: UUID?
    let messages: [Data]
    let historyCount: Int

    init(model: String, options: String = "", tools: [ChatRequestBody.Tool]?, messages: [ChatRequestBody.Message], noteIndex: Int?, contextCut: UUID?, historyCount: Int, preservesReasoning: Bool) {
        let encoder = Self.encoder(preservesReasoning: preservesReasoning)
        var system: [Data] = []
        var others: [ChatRequestBody.Message] = []
        for (index, message) in messages.enumerated() {
            if message.isSystemMessage {
                if index != noteIndex { system.append(Self.digest(message, encoder)) }
            } else { others.append(message) }
        }
        let history = min(max(0, historyCount), others.count)
        self.model = model
        self.options = options
        self.tools = Self.digest(tools ?? [], encoder)
        self.system = system
        self.contextCut = contextCut
        self.messages = ChatRequest.mergeAssistantMessages(others).map { Self.digest($0, encoder) }
        self.historyCount = ChatRequest.mergeAssistantMessages(Array(others.prefix(history))).count
    }

    /// Nil when this request continues `previous`. When the turn re-sends a message (retry, edit and resend),
    /// only the history before it has to be part of `previous`, since the re-sent turn carries a new timestamp.
    func resetReason(since previous: PromptCacheSnapshot, resendingTurn: Bool) -> PromptCacheResetReason? {
        let continues = resendingTurn ? previous.messages.starts(with: messages.prefix(historyCount)) : messages.starts(with: previous.messages)
        let sameCut = contextCut == previous.contextCut
        if model == previous.model, options == previous.options, tools == previous.tools, system == previous.system, sameCut, continues { return nil }
        if model != previous.model { return .modelChanged }
        if options != previous.options { return .other }
        if tools != previous.tools { return .toolsChanged }
        if system != previous.system { return .systemPromptChanged }
        if !sameCut, contextCut != nil { return .contextTrimmed }
        if !continues || !sameCut { return .earlierMessagesChanged }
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

    /// Applies the context cut for this model, then compares the result with the last request sent to a cloud model here.
    /// The rows it may add before the reply are display only and never sent: for a cloud model whose request no longer
    /// continues the last one, one cache reset hint; otherwise, when this request made a new cut, the trim hint. A request
    /// to any other model is not compared and leaves the last cloud request in place.
    /// `historyCount` is how many non-system messages come from earlier turns; only those can be left out.
    /// `followsToolCalls` marks a request sent after tool calls; `resendingTurn` is set on the first request of a turn that
    /// sends the last user message again (retry, edit and resend).
    func prepareRequestForSending(_ requestMessages: [ChatRequestBody.Message], modelID: ModelManager.ModelIdentifier, tools: [ChatRequestBody.Tool]?, historyCount: Int, followsToolCalls: Bool = false, resendingTurn: Bool = false) async throws -> [ChatRequestBody.Message] {
        let manager = ModelManager.shared
        let contextLength = manager.modelContextLength(identifier: modelID)
        let preservesReasoning = manager.modelCapabilities(identifier: modelID).contains(.preservedThinking)
        let modelKey = manager.promptCacheModelKey(for: modelID)
        let comparesRequests = manager.cloudModel(identifier: modelID) != nil
        let cutKey = ContextCut.key(model: modelID, contextLength: contextLength)
        let previousCut = contextCuts[cutKey]
        let (trimmed, snapshot) = try await Task.detached(priority: .userInitiated) {
            let trimmed = try Self.trimmedRequest(requestMessages, historyCount: historyCount, tools: tools, contextLength: contextLength, preservesReasoning: preservesReasoning, reusing: previousCut, followsToolCalls: followsToolCalls)
            let snapshot = comparesRequests ? PromptCacheSnapshot(
                model: modelKey.model, options: modelKey.options, tools: tools, messages: trimmed.messages, noteIndex: trimmed.noteIndex, contextCut: trimmed.cut?.id,
                historyCount: historyCount - trimmed.evictedCount, preservesReasoning: preservesReasoning,
            ) : nil
            return (trimmed, snapshot)
        }.value
        contextCuts[cutKey] = trimmed.cut
        let madeCut = trimmed.cut.map { $0.id != previousCut?.id } ?? false
        if madeCut, let cut = trimmed.cut {
            Logger.model.infoFile("context cut for conversation \(id): left out \(cut.evictedCount) messages, note \(cut.note == nil ? "skipped" : "added")")
        }

        var reset: PromptCacheResetReason?
        if let snapshot {
            reset = lastSentRequest.flatMap { snapshot.resetReason(since: $0, resendingTurn: resendingTurn) }
            lastSentRequest = snapshot
        }
        if let reset {
            Logger.model.infoFile("prompt cache reset for conversation \(id): \(reset)")
            appendNewMessage(role: .hint) { $0.update(\.document, to: reset.hintText) }
        } else if madeCut {
            appendNewMessage(role: .hint) { $0.update(\.document, to: String(localized: "Some messages have been removed to fit the model context length.")) }
        } else {
            return trimmed.messages
        }
        await requestUpdate()
        return trimmed.messages
    }

    /// Reuses `cut` while the request fits with it; otherwise cuts again from the full list, or sends it whole when it fits.
    /// Only the first `historyCount` non-system messages, the earlier turns, can be left out. When none can and the request
    /// does not fit, the first request of a turn fails as before; a request after tool calls goes out whole, as it always did.
    static func trimmedRequest(_ messages: [ChatRequestBody.Message], historyCount: Int, tools: [ChatRequestBody.Tool]?, contextLength: Int, preservesReasoning: Bool, reusing cut: ContextCut?, followsToolCalls: Bool = false) throws -> TrimmedRequest {
        func estimate(_ input: [ChatRequestBody.Message]) -> Int {
            ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: input, tools: tools ?? [], includingReasoning: preservesReasoning)
        }
        if let cut, let applied = applying(cut, to: messages, historyCount: historyCount), estimate(applied.messages) <= contextLength { return applied }
        let estimated = estimate(messages)
        Logger.model.debugFile("estimated token count: \(estimated)")
        guard estimated > contextLength else { return .init(messages: messages) }
        guard let fresh = makeContextCut(messages, historyCount: historyCount, tools: tools, contextLength: contextLength, preservesReasoning: preservesReasoning) else {
            Logger.model.errorFile("unable to remove any more messages, estimated token count: \(estimated)")
            if followsToolCalls { return .init(messages: messages) }
            throw NSError(domain: String(localized: "Inference Service"), code: 1)
        }
        guard let applied = applying(fresh, to: messages, historyCount: historyCount) else {
            assertionFailure("a fresh cut must apply to the list it was made from")
            return .init(messages: messages)
        }
        return applied
    }

    /// Leaves out the first `cut.evictedCount` non-system messages when they are still the ones the cut was made from,
    /// all from earlier turns, and the first message kept is not a tool result whose call would be left out.
    static func applying(_ cut: ContextCut, to messages: [ChatRequestBody.Message], historyCount: Int) -> TrimmedRequest? {
        guard cut.evictedCount <= historyCount else { return nil }
        var kept: [ChatRequestBody.Message] = []
        var evicted: [ChatRequestBody.Message] = []
        for message in messages {
            if evicted.count < cut.evictedCount, !message.isSystemMessage { evicted.append(message) } else { kept.append(message) }
        }
        guard evicted.count == cut.evictedCount, let firstKept = kept.first(where: { !$0.isSystemMessage }), !firstKept.isToolResult,
              evictedDigest(evicted) == cut.evictedDigest
        else { return nil }
        guard let note = cut.note else { return .init(messages: kept, cut: cut) }
        let index = kept.lastIndex(where: \.isSystemMessage).map { $0 + 1 } ?? 0
        kept.insert(note, at: index)
        return .init(messages: kept, noteIndex: index, cut: cut)
    }

    private static func evictedDigest(_ messages: [ChatRequestBody.Message]) -> Data {
        PromptCacheSnapshot.digest(messages, PromptCacheSnapshot.encoder(preservesReasoning: true))
    }

    /// Leaves out the oldest messages of earlier turns until the estimate is about 70% of the context, and with an
    /// assistant's tool calls also their results. The current turn is always sent whole: when it alone is over that,
    /// every earlier message is left out. The note lists the first lines of what was left out. Nil when there is no earlier turn.
    /// Each message is counted on its own, once (the counts are kept by digest), and the cut point comes from their sum.
    static func makeContextCut(_ messages: [ChatRequestBody.Message], historyCount: Int, tools: [ChatRequestBody.Tool]?, contextLength: Int, preservesReasoning: Bool) -> ContextCut? {
        let digestEncoder = CommonTokenEncoder.digestEncoder()
        func cost(_ message: ChatRequestBody.Message) -> Int {
            ModelManager.shared.estimateTokensUsingCommonEncoder(message: message, includingReasoning: preservesReasoning, digestEncoder: digestEncoder)
        }
        let target = Int(Double(contextLength) * ContextCut.targetRatio)
        let costs = messages.map(cost)
        let toolsCost = ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: [], tools: tools ?? [], includingReasoning: preservesReasoning)
        var total = toolsCost + costs.reduce(0, +)
        let history = Array(messages.indices.filter { !messages[$0].isSystemMessage }.prefix(max(0, historyCount)))
        var evictedCount = 0
        while evictedCount < history.count, total > target || messages[history[evictedCount]].isToolResult {
            total -= costs[history[evictedCount]]
            evictedCount += 1
        }
        guard evictedCount > 0 else { return nil }
        if total > contextLength { Logger.model.infoFile("the current turn alone is over the context length (\(total) > \(contextLength)), sending it whole") }
        let evictedIndices = Array(history.prefix(evictedCount))
        Logger.model.debugFile("evicting \(evictedIndices.count) messages at indices: \(evictedIndices)")
        let evicted = evictedIndices.map { messages[$0] }

        let summaryBudget = contextLength / 10
        var summaryLines: [String] = []
        var summaryTokenCount = 0
        for message in evicted {
            let (role, lineText) = summaryLine(for: message)
            guard !lineText.isEmpty else { continue }
            let line = "\(role): \(lineText)"
            let lineTokens = cost(.system(content: .text(line)))
            guard summaryTokenCount + lineTokens <= summaryBudget else { continue }
            summaryLines.append(line)
            summaryTokenCount += lineTokens
        }
        var note: ChatRequestBody.Message?
        if !summaryLines.isEmpty {
            let candidate = ChatRequestBody.Message.system(content: .text(ContextCut.notePrefix + summaryLines.joined(separator: "\n")))
            let withNote = total + cost(candidate)
            if withNote <= contextLength { note = candidate } else { Logger.model.debugFile("skipping summary insertion: would exceed context length (\(withNote) > \(contextLength))") }
        }
        return ContextCut(evictedCount: evicted.count, evictedDigest: evictedDigest(evicted), note: note)
    }

    private static func summaryLine(for message: ChatRequestBody.Message) -> (String, String) {
        func firstLine(_ text: String) -> String { text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "" }
        func firstLineText(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
            switch content {
            case let .text(text): firstLine(text)
            case let .parts(parts): firstLine(parts.joined(separator: "\n"))
            }
        }
        switch message {
        case let .user(content, _):
            let body: String = switch content {
            case let .text(value): ConversationSystemPromptBuilder.strippingContextSection(from: value)
            case let .parts(parts): parts.compactMap { part -> String? in
                    if case let .text(value) = part { return ConversationSystemPromptBuilder.strippingContextSection(from: value) }
                    return nil
                }.first ?? ""
            }
            return ("user", firstLine(body))
        case let .assistant(content, _, _): return ("assistant", content.map(firstLineText) ?? "")
        case let .system(content, _): return ("system", firstLineText(content))
        case let .tool(content, _): return ("tool", firstLineText(content))
        case let .developer(content, _): return ("developer", firstLineText(content))
        }
    }
}

extension TrimmedRequest {
    init(messages: [ChatRequestBody.Message]) {
        self.init(messages: messages, noteIndex: nil, cut: nil)
    }

    init(messages: [ChatRequestBody.Message], cut: ContextCut) {
        self.init(messages: messages, noteIndex: nil, cut: cut)
    }
}
