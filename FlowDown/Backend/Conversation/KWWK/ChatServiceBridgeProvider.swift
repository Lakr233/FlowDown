import ChatClientKit
import Foundation
#if canImport(FoundationModels)
    import FoundationModels
#endif
import KWWKAI
import Storage

/// kwwk's provider for the models today's `ChatService` clients run: MLX models, Apple Intelligence and Private Cloud
/// Compute. A request goes through `ModelManager.streamingInfer` as today's does: the client from `chatService(for:)`,
/// in the on-device queue for an on-device model (one at a time), with the model's developer role and reasoning
/// settings. The context goes in as today's messages (`ChatServiceBridgeRequest`) and the chunks come back as kwwk's
/// events (`ChatServiceBridgeEvents`). Nothing uses it until the kwwk path is switched on.
///
/// A failure is reported with `shouldRetry: false`, so kwwk sends the request once, as today: `ProviderRetryPolicy`
/// retries only a `ProviderFailure` that `isRetryable`, and that is false whenever `shouldRetry` is false.
struct ChatServiceBridgeProvider: APIProvider {
    static let apiName = "fd-chatservice"

    /// The registry scope, and `Model.provider`, of each kind of model the bridge runs.
    enum Scope: String, CaseIterable, Sendable {
        case mlx = "fd.mlx"
        case appleIntelligence = "fd.apple-intelligence"
        case privateCloudCompute = "fd.private-cloud-compute"

        /// `ConversationSystemPromptBuilder.contextPlacement(for:)` for the scope's models.
        var contextPlacement: ConversationSystemPromptBuilder.ContextPlacement { self == .mlx ? .finalUserMessage : .systemMessages }
    }

    /// `ProviderFailure.providerCode` of a Private Cloud Compute failure explained by `PrivateCloudComputeCenter.failureText`,
    /// which today shows as a hint rather than as an error reply.
    static let privateCloudComputeFailureCode = "flowdown.private-cloud-compute"

    /// One request: the model identifier, today's messages and tool definitions, and the chunks.
    typealias Infer = @Sendable (
        _ modelID: ModelManager.ModelIdentifier, _ messages: [ChatRequestBody.Message], _ tools: [ChatRequestBody.Tool]?,
    ) async throws -> AsyncThrowingStream<ChatResponseChunk, Error>

    private typealias StartedInference = (
        stream: AsyncThrowingStream<ChatResponseChunk, Error>,
        cancelAndDrain: @Sendable () async -> Void,
        waitUntilSettled: @Sendable () async -> Void,
    )

    private typealias StartInference = @Sendable (
        _ modelID: ModelManager.ModelIdentifier, _ messages: [ChatRequestBody.Message], _ tools: [ChatRequestBody.Tool]?,
    ) async throws -> StartedInference

    let api = Self.apiName
    let scope: Scope
    /// The request's tool definitions as FlowDown sends them; a kwwk tool of the same name is sent as its definition.
    let definitions: [ChatRequestBody.Tool]?
    private let startInference: StartInference

    init(scope: Scope, definitions: [ChatRequestBody.Tool]? = nil, infer: @escaping Infer) {
        self.scope = scope
        self.definitions = definitions
        startInference = { modelID, messages, tools in
            let stream = try await infer(modelID, messages, tools)
            return (stream, {}, {})
        }
    }

    /// Requests go through `manager.makeStreamingInference` without the UI throttle (the kwwk path renders from the events).
    init(scope: Scope, manager: ModelManager = .shared, definitions: [ChatRequestBody.Tool]? = nil) {
        let manager = UncheckedManager(manager: manager)
        self.scope = scope
        self.definitions = definitions
        startInference = { modelID, messages, tools in
            let handle = try await manager.manager.makeStreamingInference(with: modelID, input: messages, tools: tools, throttleForUI: false)
            return (handle.stream, { await handle.cancelAndDrain() }, { await handle.waitUntilSettled() })
        }
    }

    /// The kwwk model for a model the bridge runs: its identifier as `id`, the scope as `provider`, the bridge's api.
    static func model(identifier: ModelManager.ModelIdentifier, scope: Scope, capabilities: Set<ModelCapabilities>, contextWindow: Int) -> KWWKAI.Model {
        var input: [KWWKAI.InputModality] = [.text]
        if capabilities.contains(.visual) { input.append(.image) }
        if capabilities.contains(.auditory) { input.append(.audio) }
        // kwwk keeps 5 images for a provider it does not know before the provider sees the context; today sends them all.
        // Reserve proportional output headroom (window / 4) so 4k Apple Intelligence and 8k MLX compact cleanly.
        var compat = ModelCompat()
        compat.maxImagesPerRequest = Int.max
        compat.omitsAutomaticOutputLimit = true
        return KWWKAI.Model(id: identifier, name: identifier, api: apiName, provider: scope.rawValue, input: input, contextWindow: contextWindow, compat: compat)
    }

    func stream(model: KWWKAI.Model, context: KWWKAI.Context, options: StreamOptions?) -> AssistantMessageStream {
        let (stream, continuation) = AssistantMessageStream.makeStream()
        let messages = ChatServiceBridgeRequest.messages(context, input: model.input, placement: scope.contextPlacement)
        let tools = ChatServiceBridgeRequest.tools(context.tools, definitions: definitions)
        let cancellation = options?.cancellation
        Task.detached { [self] in
            let producing = Task { await run(model: model, messages: messages, tools: tools, cancellation: cancellation, out: continuation) }
            // kwwk's cancellation (the user stopping the run) cancels the request; its stream then ends and frees the queue.
            let registration = cancellation?.onCancel { _ in producing.cancel() }
            await producing.value
            registration?.cancel()
        }
        return stream
    }

    private func run(
        model: KWWKAI.Model, messages: [ChatRequestBody.Message], tools: [ChatRequestBody.Tool]?, cancellation: CancellationHandle?,
        out: AssistantMessageStream.Continuation,
    ) async {
        var mapper = ChatServiceBridgeEvents(model: model, definitions: tools)
        func isCancelled() -> Bool { Task.isCancelled || cancellation?.isCancelled == true }
        func settle(_ settled: (events: [AssistantMessageEvent], message: KWWKAI.AssistantMessage)) {
            settled.events.forEach(out.push)
            out.end(settled.message)
        }
        guard !isCancelled() else { return settle(mapper.abort()) }
        var cancelAndDrain: (@Sendable () async -> Void)?
        do {
            let started = try await startInference(model.id, messages, tools)
            cancelAndDrain = started.cancelAndDrain
            for try await chunk in started.stream {
                guard !isCancelled() else { break }
                mapper.map(chunk).forEach(out.push)
            }
            if isCancelled() {
                await started.cancelAndDrain()
                settle(mapper.abort())
            } else {
                await started.waitUntilSettled()
                settle(mapper.finish())
            }
        } catch {
            await cancelAndDrain?()
            let cancelled = isCancelled() || error is CancellationError || error is InferenceUserCancellationError
            settle(cancelled ? mapper.abort() : mapper.fail(failure(for: error)))
        }
    }

    /// What today's session shows for a failed request (`doInfereExecute`): for Private Cloud Compute its explanation when
    /// it has one, context-overflow classification for FoundationModels `exceededContextWindowSize`, otherwise the error's
    /// description, trimmed. Never retried.
    func failure(for error: any Error) -> ProviderFailure {
        if scope == .privateCloudCompute, let text = PrivateCloudComputeCenter.shared.failureText(from: error) {
            return ProviderFailure(message: text, providerCode: Self.privateCloudComputeFailureCode, shouldRetry: false)
        }
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isContextWindowOverflow(error, message: message) {
            return ProviderFailure(
                message: message.nilIfEmpty ?? KWWKContextPolicy.overflowErrorMessage,
                providerCode: KWWKContextPolicy.overflowProviderCode,
                shouldRetry: false,
            )
        }
        return ProviderFailure(message: message, shouldRetry: false)
    }

    private static func isContextWindowOverflow(_ error: any Error, message: String) -> Bool {
        #if canImport(FoundationModels)
            if #available(iOS 26.0, macCatalyst 26.0, *),
               let genError = error as? LanguageModelSession.GenerationError,
               case .exceededContextWindowSize = genError
            {
                return true
            }
        #endif
        let reflected = String(reflecting: error)
        if reflected.localizedCaseInsensitiveContains("exceededContextWindowSize")
            || reflected.localizedCaseInsensitiveContains("exceeded context window")
        {
            return true
        }
        return message.localizedCaseInsensitiveContains("exceededContextWindowSize")
            || message.localizedCaseInsensitiveContains("exceeded context window")
    }

    /// Whether a failed turn carries the Private Cloud Compute explanation (shown as a hint, as today).
    static func isPrivateCloudComputeFailureText(_ message: KWWKAI.AssistantMessage) -> Bool {
        message.stopReason == .error && message.failure?.providerCode == privateCloudComputeFailureCode
    }

    /// `ModelManager` is not `Sendable`; the bridge only calls `streamingInfer`, which today's callers use from any task.
    private struct UncheckedManager: @unchecked Sendable { let manager: ModelManager }
}

// MARK: - Events

/// Today's chunks as kwwk's events, as C3 lists them:
/// - the first chunk starts the message (`.start`);
/// - `.reasoning` opens or continues a thinking block (closing an open text block first), `.text` a text block (closing an
///   open thinking block first);
/// - `.tool` closes the open block and adds the call (start, the arguments as the delta, end). Arguments that are not a
///   JSON object are kept in `unparsedArguments` with `{}` as the arguments, and kwwk answers such a call with an error
///   instead of running it; empty arguments are repaired from the tool's schema first, as today
///   (`ToolCallArgumentRepair`);
/// - the end closes the open block and finishes with `.toolUse` when there are calls, `.stop` otherwise;
/// - a failure ends with `.error(.error)`, a cancellation with `.error(.aborted)`, both keeping what came so far;
/// - `.image` closes the open block and adds the image as kwwk's image block (`.image`, base64, its MIME type or the one its
///   bytes show), which the session keeps as a cloud model's (`KWWKGeneratedImages`).
/// Thinking is signed `reasoning_content`, as `KWWKProjectionBridge` signs it.
struct ChatServiceBridgeEvents {
    private(set) var partial: KWWKAI.AssistantMessage
    private let definitions: [ChatRequestBody.Tool]?
    private var open: (index: Int, thinking: Bool)?
    private var started = false

    init(model: KWWKAI.Model, definitions: [ChatRequestBody.Tool]? = nil) {
        partial = KWWKAI.AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id)
        self.definitions = definitions
    }

    mutating func map(_ chunk: ChatResponseChunk) -> [AssistantMessageEvent] {
        var events = starting()
        switch chunk {
        case let .reasoning(delta) where !delta.isEmpty: events += appending(delta, thinking: true)
        case let .text(delta) where !delta.isEmpty: events += appending(delta, thinking: false)
        case let .tool(request): events += closing() + calling(request)
        case let .image(image) where !image.data.isEmpty: events += closing() + imaging(image)
        case .reasoning, .text, .image: break
        }
        return events
    }

    mutating func finish() -> (events: [AssistantMessageEvent], message: KWWKAI.AssistantMessage) {
        let events = starting() + closing()
        var message = partial
        message.stopReason = message.content.contains { if case .toolCall = $0 { true } else { false } } ? .toolUse : .stop
        message.timestamp = Timestamp.now()
        return (events + [.done(reason: message.stopReason, message: message)], message)
    }

    func fail(_ failure: ProviderFailure) -> (events: [AssistantMessageEvent], message: KWWKAI.AssistantMessage) {
        var message = partial
        message.stopReason = .error
        message.errorMessage = failure.message
        message.failure = failure
        message.timestamp = Timestamp.now()
        return ([.error(reason: .error, error: message)], message)
    }

    /// The text today's session shows for a request the user stopped (`InferenceUserCancellationError`).
    func abort() -> (events: [AssistantMessageEvent], message: KWWKAI.AssistantMessage) {
        var message = partial
        message.stopReason = .aborted
        message.errorMessage = InferenceUserCancellationError().errorDescription
        message.timestamp = Timestamp.now()
        return ([.error(reason: .aborted, error: message)], message)
    }

    /// A call as kwwk keeps it: arguments that read as a JSON object, or `{}` and the text in `unparsedArguments`.
    static func toolCall(_ request: ToolRequest) -> KWWKAI.ToolCall {
        if let data = request.args.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data), case .object = value {
            return KWWKAI.ToolCall(id: request.id, name: request.name, arguments: value)
        }
        return KWWKAI.ToolCall(id: request.id, name: request.name, arguments: .object([:]), unparsedArguments: request.args)
    }

    private mutating func starting() -> [AssistantMessageEvent] {
        guard !started else { return [] }
        started = true
        return [.start(partial: partial)]
    }

    private mutating func appending(_ delta: String, thinking: Bool) -> [AssistantMessageEvent] {
        var events: [AssistantMessageEvent] = []
        if let open, open.thinking != thinking { events += closing() }
        let index: Int
        if let open {
            index = open.index
        } else {
            index = partial.content.count
            partial.content.append(thinking
                ? .thinking(KWWKAI.ThinkingContent(thinking: "", thinkingSignature: KWWKProjectionBridge.reasoningSignature))
                : .text(KWWKAI.TextContent(text: "")))
            open = (index, thinking)
            events.append(thinking ? .thinkingStart(contentIndex: index, partial: partial) : .textStart(contentIndex: index, partial: partial))
        }
        switch partial.content[index] {
        case var .thinking(block):
            block.thinking += delta
            partial.content[index] = .thinking(block)
        case var .text(block):
            block.text += delta
            partial.content[index] = .text(block)
        default:
            break
        }
        events.append(thinking ? .thinkingDelta(contentIndex: index, delta: delta, partial: partial) : .textDelta(contentIndex: index, delta: delta, partial: partial))
        return events
    }

    private mutating func closing() -> [AssistantMessageEvent] {
        guard let open else { return [] }
        self.open = nil
        switch partial.content[open.index] {
        case let .thinking(block): return [.thinkingEnd(contentIndex: open.index, content: block.thinking, partial: partial)]
        case let .text(block): return [.textEnd(contentIndex: open.index, content: block.text, partial: partial)]
        default: return []
        }
    }

    private mutating func imaging(_ image: ChatClientKit.ImageContent) -> [AssistantMessageEvent] {
        let mimeType = image.mimeType?.nilIfEmpty ?? ConversationAttachmentFile.detectType(image.data).mimeType
        let block = KWWKAI.ImageContent(data: image.data.base64EncodedString(), mimeType: mimeType)
        let index = partial.content.count
        partial.content.append(.image(block))
        return [.image(contentIndex: index, image: block, partial: partial)]
    }

    private mutating func calling(_ request: ToolRequest) -> [AssistantMessageEvent] {
        let repaired = ToolCallArgumentRepair.normalize(request: request, using: definitions)
        let call = Self.toolCall(repaired)
        let index = partial.content.count
        partial.content.append(.toolCall(KWWKAI.ToolCall(id: call.id, name: call.name, arguments: .object([:]))))
        var events: [AssistantMessageEvent] = [.toolCallStart(contentIndex: index, partial: partial)]
        events.append(.toolCallDelta(contentIndex: index, delta: repaired.args, partial: partial))
        partial.content[index] = .toolCall(call)
        events.append(.toolCallEnd(contentIndex: index, toolCall: call, partial: partial))
        return events
    }
}

// MARK: - Request

/// A kwwk context as the messages today's session sends the bridge's models (`buildInitialRequestMessages`):
/// - the system prompt as the first system message (the clients join system messages trimmed with a blank line, so one
///   message is the same as today's several: `AppleIntelligencePromptBuilder.makeInstructions`, `RequestSanitizer`);
/// - a user message as text, or as parts with its images (data URLs) and audio;
/// - an assistant as its text, its thinking as the reasoning and its calls (the arguments as JSON, or the text kwwk kept);
/// - a tool result as its text; the images and audio a call returned go after the results, one user message each, as
///   `performToolCalls` sends them (only those the model takes);
/// - with `.systemMessages` placement (Apple Intelligence, Private Cloud Compute), as `appendMessages` does: the context a
///   user message was written with (`<context>` … `</context>` before its text) is not sent in it, and the last user
///   message's goes in a system message after the leading system messages.
enum ChatServiceBridgeRequest {
    static func messages(
        _ context: KWWKAI.Context, input: [KWWKAI.InputModality], placement: ConversationSystemPromptBuilder.ContextPlacement,
    ) -> [ChatRequestBody.Message] {
        var messages: [ChatRequestBody.Message] = []
        if let prompt = context.systemPrompt, !prompt.isEmpty { messages.append(.system(content: .text(prompt))) }
        var media: [ChatRequestBody.Message] = []
        for message in context.messages {
            if case let .toolResult(result) = message {
                messages.append(.tool(content: .text(text(of: result.content)), toolCallID: result.toolCallId))
                media += result.content.compactMap { mediaMessage($0, input: input) }
                continue
            }
            messages += media
            media = []
            switch message {
            case let .user(user): messages.append(.user(content: userContent(user.content)))
            case let .assistant(turn): messages.append(assistant(turn))
            case .system, .toolResult: break
            }
        }
        messages += media
        if placement == .systemMessages { movingContextToSystemMessage(&messages) }
        return messages
    }

    /// The context's tools as FlowDown's definitions: the request's own definition of a tool when there is one (its
    /// `strict` included), otherwise the kwwk tool's name, description and schema.
    static func tools(_ tools: [KWWKAI.Tool]?, definitions: [ChatRequestBody.Tool]?) -> [ChatRequestBody.Tool]? {
        guard let tools, !tools.isEmpty else { return nil }
        return tools.map { tool in
            let known = definitions?.first { definition in
                if case let .function(name, _, _, _) = definition { name == tool.name } else { false }
            }
            guard case let .object(schema) = tool.parameters else {
                return known ?? .function(name: tool.name, description: tool.description.nilIfEmpty, parameters: nil, strict: nil)
            }
            return known ?? .function(name: tool.name, description: tool.description.nilIfEmpty, parameters: schema.mapValues(anyCodingValue), strict: nil)
        }
    }

    static func userContent(_ blocks: [KWWKAI.UserBlock]) -> ChatRequestBody.Message.MessageContent<String, [ChatRequestBody.Message.ContentPart]> {
        if blocks.count == 1, case let .text(text) = blocks[0] { return .text(text.text) }
        return .parts(blocks.compactMap { block -> ChatRequestBody.Message.ContentPart? in
            switch block {
            case let .text(text): .text(text.text)
            case let .image(image): imagePart(image)
            case let .audio(audio): audioPart(audio)
            }
        })
    }

    static func assistant(_ turn: KWWKAI.AssistantMessage) -> ChatRequestBody.Message {
        var text = ""
        var reasoning: [String] = []
        var calls: [ChatRequestBody.Message.ToolCall] = []
        for block in turn.content {
            switch block {
            case let .text(content): text += content.text
            case let .thinking(content): reasoning.append(content.thinking)
            case let .toolCall(call): calls.append(.init(id: call.id, function: .init(name: call.name, arguments: call.unparsedArguments ?? argumentsText(call.arguments))))
            // A generated image goes in its holder's messages after the reply (`KWWKRequestPasses.replacingGeneratedImages`).
            case .fallback, .image: break
            }
        }
        let thinking = reasoning.joined(separator: "\n")
        return .assistant(content: text.isEmpty ? nil : .text(text), toolCalls: calls.isEmpty ? nil : calls, reasoning: thinking.isEmpty ? nil : thinking)
    }

    /// The leading context section of a user message's text: its blocks and the text after it.
    static func contextSection(of text: String) -> (blocks: String, text: String)? {
        let opening = ConversationSystemPromptBuilder.contextSectionOpening + "\n"
        let closing = "\n" + ConversationSystemPromptBuilder.contextSectionClosing + "\n\n"
        guard text.hasPrefix(opening) else { return nil }
        let start = text.index(text.startIndex, offsetBy: opening.count)
        guard let end = text.range(of: closing, range: start ..< text.endIndex) else { return nil }
        return (String(text[start ..< end.lowerBound]), String(text[end.upperBound...]))
    }

    private static func movingContextToSystemMessage(_ messages: inout [ChatRequestBody.Message]) {
        let lastUser = messages.lastIndex { if case .user = $0 { true } else { false } }
        var moved: String?
        for index in messages.indices {
            guard case let .user(content, name) = messages[index], case let .text(text) = content, let section = contextSection(of: text) else { continue }
            messages[index] = .user(content: .text(section.text), name: name)
            if index == lastUser { moved = section.blocks }
        }
        guard let moved, !moved.isEmpty else { return }
        let leading = messages.prefix { if case .system = $0 { true } else { false } }.count
        messages.insert(.system(content: .text(moved)), at: leading)
    }

    private static func text(of blocks: [KWWKAI.ToolResultBlock]) -> String {
        blocks.compactMap { block -> String? in
            if case let .text(text) = block { return text.text }
            return nil
        }.joined(separator: "\n")
    }

    private static func mediaMessage(_ block: KWWKAI.ToolResultBlock, input: [KWWKAI.InputModality]) -> ChatRequestBody.Message? {
        switch block {
        case .text: nil
        case let .image(image): input.contains(.image) ? imagePart(image).map { ChatRequestBody.Message.user(content: .parts([$0])) } : nil
        case let .audio(audio): input.contains(.audio) ? ChatRequestBody.Message.user(content: .parts([audioPart(audio)])) : nil
        }
    }

    /// The data URL `ConversationAttachmentRenderer` sends an image as.
    private static func imagePart(_ image: KWWKAI.ImageContent) -> ChatRequestBody.Message.ContentPart? {
        URL(string: "data:\(image.mimeType);base64,\(image.data)").map { .imageURL($0) }
    }

    /// `KWWKProjectionBridge.userBlocks` names audio `audio/<format>`.
    private static func audioPart(_ audio: KWWKAI.AudioContent) -> ChatRequestBody.Message.ContentPart {
        let format = audio.mimeType.hasPrefix("audio/") ? String(audio.mimeType.dropFirst("audio/".count)) : audio.mimeType
        return .audioBase64(audio.data, format: format)
    }

    private static func argumentsText(_ arguments: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func anyCodingValue(_ value: JSONValue) -> AnyCodingValue {
        switch value {
        case .null: .null(NSNull())
        case let .bool(flag): .bool(flag)
        case let .int(number): .int(number)
        case let .double(number): .double(number)
        case let .string(text): .string(text)
        case let .array(items): .array(items.map(anyCodingValue))
        case let .object(members): .object(members.mapValues(anyCodingValue))
        }
    }
}
