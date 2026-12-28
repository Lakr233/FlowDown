import ChatClientKit
import CryptoKit
import Foundation
import GPTEncoder
import MLX
import Storage
import UIKit

actor LocalInferenceQueue {
    struct Permit: Hashable, Sendable { fileprivate let id = UUID() }
    typealias Offload = @Sendable () async -> Void
    static let shared = LocalInferenceQueue { await MLX.GPU.offloadRuntimeResources() }

    private let offload: Offload
    private var holder: Permit?
    private var waiters: [(permit: Permit, continuation: CheckedContinuation<Void, Error>)] = []
    private var isOffloading = false
    private var isOffloadPending = false

    init(offload: @escaping Offload) { self.offload = offload }

    var isBusy: Bool { holder != nil }
    var hasPendingOffload: Bool { isOffloadPending }
    var waitingCount: Int { waiters.count }

    func acquire() async throws -> Permit {
        try Task.checkCancellation()
        let permit = Permit()
        if holder == nil, waiters.isEmpty, !isOffloading, !isOffloadPending {
            holder = permit
            return permit
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in waiters.append((permit, cont)) }
        } onCancel: { Task { await self.cancelWaiter(permit) } }
        if Task.isCancelled {
            release(permit)
            throw CancellationError()
        }
        return permit
    }

    func release(_ permit: Permit) {
        guard holder == permit else { return }
        holder = nil
        advance()
    }

    nonisolated func run<T>(_ operation: () async throws -> T) async throws -> T {
        let permit = try await acquire()
        do {
            let value = try await operation()
            await release(permit)
            return value
        } catch {
            await release(permit)
            throw error
        }
    }

    func requestOffload() {
        isOffloadPending = true
        advance()
    }

    private func cancelWaiter(_ permit: Permit) {
        if let index = waiters.firstIndex(where: { $0.permit == permit }) {
            waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func advance() {
        guard holder == nil, !isOffloading else { return }
        if isOffloadPending {
            isOffloadPending = false
            isOffloading = true
            Task {
                await self.offload()
                self.isOffloading = false
                self.advance()
            }
            return
        }
        guard !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        holder = next.permit
        next.continuation.resume()
    }
}

actor BalancedEmitter {
    private var buffer = ""
    private var isRunning = false
    private var continuation: CheckedContinuation<Void, Never>?
    private let onEmit: @Sendable (String) -> Void
    private var duration: Double
    private var frequency: Int
    private var batchSize = 1

    init(duration: Double = 1, frequency: Int = 30, onEmit: @escaping @Sendable (String) -> Void) {
        self.duration = duration
        self.frequency = frequency
        self.onEmit = onEmit
    }

    func update(duration: Double? = nil, frequency: Int? = nil) {
        if let duration, duration > 0 { self.duration = duration }
        if let frequency, frequency > 0 { self.frequency = frequency }
        batchSize = max(1, Int(ceil(Double(buffer.count) / Double(self.frequency))))
    }

    func add(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        buffer += chunk
        batchSize = max(1, Int(ceil(Double(buffer.count) / Double(frequency))))
        dispatchLoopIfRequired()
    }

    func wait() async {
        if buffer.isEmpty, !isRunning { return }
        await withCheckedContinuation { cont in
            clean()
            dispatchLoopIfRequired()
            if buffer.isEmpty, !isRunning { cont.resume() } else { continuation = cont }
        }
    }

    func cancel() {
        buffer = ""
        clean()
    }

    private func dispatchLoopIfRequired() {
        guard !isRunning else { return }
        isRunning = true
        Task {
            let stepDelay = (duration * 1000) / Double(frequency)
            while !buffer.isEmpty {
                let emitText = String(buffer.prefix(min(batchSize, buffer.count)))
                buffer.removeFirst(emitText.count)
                onEmit(emitText)
                if buffer.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(Int(stepDelay)))
            }
            isRunning = false
            clean()
        }
    }

    private func clean() {
        continuation?.resume()
        continuation = nil
    }
}

extension ModelManager {
    static let streamingTimeout: TimeInterval = SubscriptionHTTPDefaults.streamingTimeout
    static let testImage: UIImage = .init(color: .accent, size: .init(width: 64, height: 64))
    private static let testImageDataURL: URL? = testImage.pngData().flatMap { URL(string: "data:image/png;base64,\($0.base64EncodedString())") }

    static var remoteChatClientDependencies: RemoteClientDependencies {
        var dependencies = RemoteClientDependencies.live
        dependencies.eventSourceFactory = StreamingEventSourceFactory(timeoutInterval: streamingTimeout)
        return dependencies
    }

    func testLocalModel(_ model: LocalModel, completion: @escaping (Result<Void, Error>) -> Void) {
        guard gpuSupportProvider() else {
            return completion(.failure(NSError.localized(String(localized: "Your device does not support MLX."), domain: "GPU")))
        }
        Task.detached {
            assert(!Thread.isMainThread)
            do {
                try await self.localInferenceQueue.run {
                    let client = try self.chatService(for: model.id, additionalBodyField: [:])
                    await client.errorCollector.clear()
                    let userContent: ChatRequestBody.Message.MessageContent<String, [ChatRequestBody.Message.ContentPart]> =
                        (model.capabilities.contains(.visual) ? Self.testImageDataURL : nil).map { .parts([.text("YES or NO"), .imageURL($0, detail: .low)]) }
                            ?? .text("YES or NO")
                    let stream = try await client.streamingChat(body: .init(messages: [.system(content: .text("Reply YES to every query.")), .user(content: userContent)], maxCompletionTokens: 32))
                    var reasoning = ""
                    var response = ""
                    var hasToolCall = false
                    for try await chunk in stream {
                        switch chunk {
                        case let .reasoning(v): reasoning += v
                        case let .text(v): response += v
                        case .tool: hasToolCall = true
                        case .image: break
                        }
                    }
                    var trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
                    for term in ChatClientConstants.additionalTerminatingTokens {
                        while trimmed.hasSuffix(term) { trimmed.removeLast(term.count) }
                    }
                    trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty, reasoning.nilIfEmpty == nil, !hasToolCall {
                        if let error = client.collectedErrors, !error.isEmpty { throw NSError.localized(error) }
                        completion(.failure(NSError.localized(String(localized: "Failed to generate text."))))
                    } else {
                        Logger.model.debugFile("model \(model.model_identifier) generates output for test case: \(trimmed.count) characters")
                        completion(.success(()))
                    }
                }
            } catch {
                Logger.model.errorFile("local model test failed: \(error.logCode)")
                completion(.failure(error))
            }
        }
    }

    func testCloudModel(_ model: CloudModel, completion: @escaping (Result<Void, Error>) -> Void) {
        Task.detached { [weak self] in
            guard let self else { return }
            do {
                let res = try await infer(with: model.id, maxCompletionTokens: 512, input: [.system(content: .text("Reply YES to every query.")), .user(content: .text("YES or NO"))])
                let empty = res.text.nilIfEmpty == nil && res.reasoning.nilIfEmpty == nil && res.tools.isEmpty && res.images.isEmpty
                completion(empty ? .failure(NSError.localized(String(localized: "Model did not produce any textual output."))) : .success(()))
            } catch { completion(.failure(error)) }
        }
    }

    public func modelBodyFields(for identifier: ModelIdentifier) -> [String: Any] {
        guard let model = cloudModel(identifier: identifier), !model.bodyFields.isEmpty,
              let data = model.bodyFields.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return json
    }

    private func chatService(for identifier: ModelIdentifier, additionalBodyField: [String: Any]) throws -> any ChatService {
        if let chatServiceFactory { return try chatServiceFactory(identifier, additionalBodyField) }
        if #available(iOS 26.0, macCatalyst 26.0, *), identifier == AppleIntelligenceModel.shared.modelIdentifier { return AppleIntelligenceChatClient() }
        if identifier == PrivateCloudComputeCenter.modelIdentifier {
            let log = PrivateCloudComputeRequestLog()
            do { return PrivateCloudComputeLoggingChatService(inner: try PrivateCloudComputeCenter.shared.makeChatService(log: log), log: log) } catch {
                log.error("could not create the client: \(PrivateCloudComputeRequestLog.describe(error)); \(PrivateCloudComputeRequestLog.stateDescription())")
                throw error
            }
        }
        if let model = cloudModel(identifier: identifier) {
            try ensureCloudModelSecretAvailable(for: model.id)
            let sessionID = UUID().uuidString.lowercased()
            if let native = kwwkNativeSubscriptionProvider(forModel: model.id, sessionID: sessionID) {
                return KWWKChatServiceAdapter(model: native.model, provider: native.provider, sessionID: sessionID)
            }
            let endpoint = Self.resolveEndpointComponents(from: model.endpoint)
            var deps = Self.remoteChatClientDependencies
            if let client = subscriptionRequestClient(forModel: model.id, sessionID: sessionID) {
                deps.eventSourceFactory = SubscriptionEventSourceFactory(client: client)
            }
            return switch model.response_format {
            case .chatCompletions: RemoteCompletionsChatClient(model: model.model_identifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: model.token, additionalHeaders: model.headers, additionalBodyField: additionalBodyField, dependencies: deps)
            case .responses: RemoteResponsesChatClient(model: model.model_identifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: model.token, additionalHeaders: model.headers, additionalBodyField: additionalBodyField, dependencies: deps)
            }
        }
        if let model = localModel(identifier: identifier), let content = modelContent(for: model) { return MLXChatClient(url: content, preferredKind: model.capabilities.contains(.visual) ? .vlm : .llm) }
        throw NSError.localized(String(localized: "Model not found."))
    }

    /// The endpoint split the way `RemoteRequestBuilder` joins it again: the URL a cloud model's request goes to.
    static func resolveEndpointComponents(from endpoint: String) -> (baseURL: String?, path: String?) {
        guard !endpoint.isEmpty, let c = URLComponents(string: endpoint), c.host != nil else {
            return (endpoint.isEmpty ? nil : endpoint, endpoint.isEmpty ? nil : "/")
        }
        var base = c
        base.path = ""
        base.query = nil
        base.fragment = nil
        var path = URLComponents()
        path.path = c.path.isEmpty ? "/" : c.path
        path.queryItems = c.queryItems
        path.fragment = c.fragment
        return (base.string, path.string ?? path.path)
    }

    func prepareRequestBody(modelID: ModelIdentifier, messages: [ChatRequestBody.Message]) -> [ChatRequestBody.Message] {
        guard let model = cloudModel(identifier: modelID), model.capabilities.contains(.developerRole) else { return messages }
        return messages.map {
            if case let .system(content, name) = $0 { return .developer(content: content, name: name) }
            return $0
        }
    }

    private func makeRequest(modelID: ModelIdentifier, maxCompletionTokens: Int?, input: [ChatRequestBody.Message], tools: [ChatRequestBody.Tool]?, toolChoice: ChatRequestBody.ToolChoice?) throws -> (any ChatService, ChatRequestBody) {
        let client = try chatService(for: modelID, additionalBodyField: modelBodyFields(for: modelID))
        var body = ChatRequestBody(messages: prepareRequestBody(modelID: modelID, messages: input), maxCompletionTokens: maxCompletionTokens, temperature: nil, tools: tools, toolChoice: toolChoice)
        body.preservesReasoningContent = modelCapabilities(identifier: modelID).contains(.preservedThinking)
        return (client, body)
    }

    func infer(with modelID: ModelIdentifier, maxCompletionTokens: Int? = nil, input: [ChatRequestBody.Message], tools: [ChatRequestBody.Tool]? = nil, toolChoice: ChatRequestBody.ToolChoice? = nil) async throws -> ChatResponse {
        let (client, body) = try makeRequest(modelID: modelID, maxCompletionTokens: maxCompletionTokens, input: input, tools: tools, toolChoice: toolChoice)
        let response = try await withOnDeviceQueue(for: modelID) { try await client.chat(body: body) }
        if let error = client.collectedErrors, !error.isEmpty {
            Logger.model.errorFile("model \(modelID) inference collected errors: \(error.count) characters")
            // The only error a subscription's request collects is the one that ended it, whatever text came before.
            if SubscriptionModels.isSubscriptionModel(modelID) { throw NSError.localized(error) }
        }
        return response
    }

    struct StreamingInferenceHandle: Sendable {
        let stream: AsyncThrowingStream<ChatResponseChunk, Error>
        private let producer: Task<Void, Never>
        private let awaitsDrain: Bool

        init(stream: AsyncThrowingStream<ChatResponseChunk, Error>, producer: Task<Void, Never>, awaitsDrain: Bool) {
            self.stream = stream
            self.producer = producer
            self.awaitsDrain = awaitsDrain
        }

        func cancelAndDrain() async {
            producer.cancel()
            if awaitsDrain {
                await producer.value
            }
        }

        func waitUntilSettled() async {
            if awaitsDrain {
                await producer.value
            }
        }
    }

    func streamingInfer(
        with modelID: ModelIdentifier,
        maxCompletionTokens: Int? = nil,
        input: [ChatRequestBody.Message],
        tools: [ChatRequestBody.Tool]? = nil,
        toolChoice: ChatRequestBody.ToolChoice? = nil,
        failsOnCollectedErrors: Bool = false,
        throttleForUI: Bool = true,
    ) async throws -> AsyncThrowingStream<ChatResponseChunk, Error> {
        try await makeStreamingInference(
            with: modelID,
            maxCompletionTokens: maxCompletionTokens,
            input: input,
            tools: tools,
            toolChoice: toolChoice,
            failsOnCollectedErrors: failsOnCollectedErrors,
            throttleForUI: throttleForUI,
        ).stream
    }

    func makeStreamingInference(
        with modelID: ModelIdentifier,
        maxCompletionTokens: Int? = nil,
        input: [ChatRequestBody.Message],
        tools: [ChatRequestBody.Tool]? = nil,
        toolChoice: ChatRequestBody.ToolChoice? = nil,
        failsOnCollectedErrors: Bool = false,
        throttleForUI: Bool = true,
    ) async throws -> StreamingInferenceHandle {
        let (client, body) = try makeRequest(modelID: modelID, maxCompletionTokens: maxCompletionTokens, input: input, tools: tools, toolChoice: toolChoice)
        let failsOnCollectedErrors = failsOnCollectedErrors || SubscriptionModels.isSubscriptionModel(modelID)
        let onDeviceQueue = runsOnDevice(modelID) ? localInferenceQueue : nil
        let (stream, cont) = AsyncThrowingStream.makeStream(of: ChatResponseChunk.self, bufferingPolicy: .unbounded)
        let emitters: (reasoning: BalancedEmitter, text: BalancedEmitter)? = throttleForUI
            ? (BalancedEmitter(duration: 1.0, frequency: 30) { cont.yield(.reasoning($0)) }, BalancedEmitter(duration: 0.5, frequency: 20) { cont.yield(.text($0)) })
            : nil

        func drainEmitters() async {
            guard let emitters else { return }
            await emitters.reasoning.wait()
            await emitters.text.wait()
        }

        func cancelEmitters() async {
            guard let emitters else { return }
            await emitters.reasoning.cancel()
            await emitters.text.cancel()
        }

        func produce() async {
            var emittedTextCount = 0
            do {
                let upstream = try await client.streamingChat(body: body)
                for try await chunk in upstream {
                    if Task.isCancelled { continue }
                    switch chunk {
                    case let .reasoning(s) where s.isEmpty, let .text(s) where s.isEmpty: break
                    case let .reasoning(s):
                        if let emitters {
                            await emitters.text.wait()
                            if Task.isCancelled { continue }
                            await emitters.reasoning.add(s)
                        } else { cont.yield(.reasoning(s)) }
                    case let .text(s):
                        if let emitters {
                            await emitters.reasoning.wait()
                            if Task.isCancelled { continue }
                            let rate: (Double, Int)? = emittedTextCount >= 5000 ? (1.0, 3) : emittedTextCount >= 2000 ? (1.0, 9) : emittedTextCount >= 1000 ? (0.5, 15) : nil
                            if let rate { await emitters.text.update(duration: rate.0, frequency: rate.1) }
                            await emitters.text.add(s)
                        } else { cont.yield(.text(s)) }
                        emittedTextCount += s.count
                    default:
                        await drainEmitters()
                        if Task.isCancelled { continue }
                        cont.yield(chunk)
                    }
                }
                if Task.isCancelled {
                    await cancelEmitters()
                    cont.finish()
                    return
                }
                await drainEmitters()
                if emittedTextCount == 0 { Logger.model.debugFile("model \(modelID) generated no text output in streaming inference") }
                if emittedTextCount == 0 || failsOnCollectedErrors, let error = client.collectedErrors { cont.finish(throwing: NSError.localized(error)) } else { cont.finish() }
            } catch {
                await cancelEmitters()
                cont.finish(throwing: error)
            }
        }

        let producer = Task.detached {
            if let onDeviceQueue {
                do { try await onDeviceQueue.run { await produce() } } catch {
                    await cancelEmitters()
                    cont.finish(throwing: error)
                }
            } else { await produce() }
        }
        cont.onTermination = { _ in
            producer.cancel()
            if let emitters {
                Task.detached {
                    await emitters.reasoning.cancel()
                    await emitters.text.cancel()
                }
            }
        }
        return StreamingInferenceHandle(stream: stream, producer: producer, awaitsDrain: onDeviceQueue != nil)
    }

    func runsOnDevice(_ modelID: ModelIdentifier) -> Bool {
        if let onDeviceModelPredicate { return onDeviceModelPredicate(modelID) }
        if localModel(identifier: modelID) != nil { return true }
        if #available(iOS 26.0, macCatalyst 26.0, *), modelID == AppleIntelligenceModel.shared.modelIdentifier { return true }
        return false
    }

    private func withOnDeviceQueue<T: Sendable>(for modelID: ModelIdentifier, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard runsOnDevice(modelID) else { return try await operation() }
        return try await localInferenceQueue.run {
            let task = Task.detached(operation: operation)
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        }
    }

    func calculateEstimateTokensUsingCommonEncoder(input: [ChatRequestBody.Message], tools: [ChatRequestBody.Tool], includingReasoning: Bool = true) -> Int {
        assert(!Thread.isMainThread)
        func text(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
            switch content {
            case let .text(value): value
            case let .parts(strings): strings.joined(separator: "\n")
            }
        }
        var estimatedText = ""
        var additionalTokens = 0
        for message in input {
            switch message {
            case let .assistant(content, toolCalls, reasoning):
                estimatedText += "role: assistant\n" + (content.map(text) ?? "")
                if includingReasoning, let reasoning, !reasoning.isEmpty { estimatedText += "reasoning: \(reasoning)\n" }
                if let toolCalls, !toolCalls.isEmpty { estimatedText += "calls: \(toolCalls)\n" }
            case let .system(content, name): estimatedText += "role: assistant\n" + text(content) + (name.map { "name: \($0)\n" } ?? "")
            case let .developer(content, name): estimatedText += "role: developer\n" + text(content) + (name.map { "name: \($0)\n" } ?? "")
            case let .tool(content, id): estimatedText += "role: tool \(id)\n" + text(content)
            case let .user(content, name):
                estimatedText += "role: user\n" + (name.map { "name: \($0)\n" } ?? "")
                switch content {
                case let .text(value): estimatedText += value
                case let .parts(parts):
                    for part in parts {
                        switch part {
                        case let .text(value): estimatedText += value
                        case .imageURL: additionalTokens += 512
                        case .audioBase64: additionalTokens += 1024
                        }
                    }
                }
            }
        }
        if !tools.isEmpty {
            if let data = try? JSONEncoder().encode(tools), let toolString = String(data: data, encoding: .utf8) { estimatedText += "tools: \(toolString)\n" } else { assertionFailure() }
        }
        return CommonTokenEncoder.shared.count(estimatedText) + additionalTokens
    }

    /// `calculateEstimateTokensUsingCommonEncoder` of one message on its own, kept by a digest of the message so a cut and
    /// later requests count each message once. `encoder` encodes the message for the digest; pass
    /// `CommonTokenEncoder.digestEncoder()`, made once per batch.
    func estimateTokensUsingCommonEncoder(message: ChatRequestBody.Message, includingReasoning: Bool, digestEncoder encoder: JSONEncoder) -> Int {
        guard let encoded = try? encoder.encode(message) else {
            return calculateEstimateTokensUsingCommonEncoder(input: [message], tools: [], includingReasoning: includingReasoning)
        }
        var key = Data(SHA256.hash(data: encoded))
        key.append(includingReasoning ? 1 : 0)
        if let known = CommonTokenEncoder.shared.messageCounts.object(forKey: key as NSData) { return known.intValue }
        let count = calculateEstimateTokensUsingCommonEncoder(input: [message], tools: [], includingReasoning: includingReasoning)
        CommonTokenEncoder.shared.messageCounts.setObject(NSNumber(value: count), forKey: key as NSData)
        return count
    }
}

/// The tokenizer behind every token estimate, made once. Making a `GPTEncoder` reads and parses its vocabulary, about
/// 130 ms each time, and one instance is not safe to share between threads (its merge tables are lazy properties), so
/// each count takes a lock. The counts are the ones a new encoder gives: its word cache only saves work.
final class CommonTokenEncoder: @unchecked Sendable {
    static let shared = CommonTokenEncoder()

    /// Token counts of single messages by digest, see `ModelManager.estimateTokensUsingCommonEncoder(message:includingReasoning:digestEncoder:)`.
    let messageCounts: NSCache<NSData, NSNumber> = {
        let cache = NSCache<NSData, NSNumber>()
        cache.countLimit = 20000
        return cache
    }()

    /// The encoder's word cache keeps every new word; it is dropped after this much text so it cannot grow without bound.
    private static let wordCacheLimit = 2_000_000
    private let lock = NSLock()
    private var encoder: GPTEncoder?
    private var textSinceWordCacheReset = 0

    func count(_ text: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let encoder = encoder ?? GPTEncoder()
        self.encoder = encoder
        textSinceWordCacheReset += text.utf16.count
        if textSinceWordCacheReset > Self.wordCacheLimit {
            encoder.clearCache()
            textSinceWordCacheReset = text.utf16.count
        }
        return encoder.encode(text: text).count
    }

    /// Encodes a message for its digest: sorted keys, and reasoning included, so every field the estimate reads is part of it.
    static func digestEncoder() -> JSONEncoder { PromptCacheSnapshot.encoder(preservesReasoning: true) }
}

struct StreamingEventSourceFactory: EventSourceProducing {
    let timeoutInterval: TimeInterval
    func makeEventSource() -> EventSource { EventSource(timeoutInterval: timeoutInterval) }
    func makeDataTask(for request: URLRequest) -> EventStreamTask { StreamingEventStreamTask(dataTask: makeEventSource().dataTask(for: request)) }
}

struct StreamingEventStreamTask: EventStreamTask, @unchecked Sendable {
    let dataTask: EventSource.DataTask
    func events() -> AsyncStream<EventSource.EventType> {
        let upstream = dataTask.events()
        return AsyncStream { continuation in
            let forwarding = Task {
                for await event in upstream {
                    if case let .event(payload) = event { PromptCacheUsage.log(payload.data) }
                    continuation.yield(event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in forwarding.cancel() }
        }
    }
}

/// Logs the cached prompt tokens a provider reports in a streamed usage block (debug log only).
enum PromptCacheUsage {
    static func log(_ raw: String?) {
        guard let raw, raw.contains("\"usage\""), let counts = cachedTokens(in: raw) else { return }
        Logger.model.debugFile("prompt cache usage: prompt_tokens=\(counts.prompt.map(String.init) ?? "-") cached_tokens=\(counts.cached)")
    }

    static func cachedTokens(in raw: String) -> (prompt: Int?, cached: Int)? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return nil }
        let usage = (object["usage"] as? [String: Any]) ?? ((object["response"] as? [String: Any])?["usage"] as? [String: Any])
        guard let usage else { return nil }
        let details = (usage["prompt_tokens_details"] as? [String: Any]) ?? (usage["input_tokens_details"] as? [String: Any])
        let cached = (details?["cached_tokens"] as? NSNumber) ?? (usage["prompt_cache_hit_tokens"] as? NSNumber)
        guard let cached else { return nil }
        let prompt = (usage["prompt_tokens"] as? NSNumber) ?? (usage["input_tokens"] as? NSNumber)
        return (prompt?.intValue, cached.intValue)
    }
}
