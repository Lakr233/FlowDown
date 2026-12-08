//
//  ModelManager+Inference.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/29/25.
//

import ChatClientKit
import Foundation
import FoundationModels
import GPTEncoder
import MLX
import Storage
import UIKit

extension ModelManager {
    /// - imageProcessingFailure : "height: 1 must be larger than factor: 28"
    static let testImage: UIImage = .init(
        color: .accent,
        size: .init(width: 64, height: 64),
    )

    private static let testImageDataURL: URL? = {
        guard let data = testImage.pngData() else { return nil }
        let base64 = data.base64EncodedString()
        return URL(string: "data:image/png;base64,\(base64)")
    }()

    func testLocalModel(_ model: LocalModel, completion: @escaping (Result<Void, Error>) -> Void) {
        guard gpuSupportProvider() else {
            completion(.failure(NSError(domain: "GPU", code: -1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Your device does not support MLX."),
            ])))
            return
        }
        Task.detached {
            assert(!Thread.isMainThread)

            do {
                // Shares the one on-device queue with chats, so a test never
                // runs beside a generation or a memory-pressure offload.
                try await self.localInferenceQueue.run {
                    let client = try self.chatService(
                        for: model.id,
                        additionalBodyField: [:],
                    )
                    await client.errorCollector.clear()

                    let userContent: ChatRequestBody.Message.MessageContent<String, [ChatRequestBody.Message.ContentPart]> = {
                        guard model.capabilities.contains(.visual),
                              let imageURL = Self.testImageDataURL
                        else {
                            return .text("YES or NO")
                        }
                        return .parts([
                            .text("YES or NO"),
                            .imageURL(imageURL, detail: .low),
                        ])
                    }()

                    let stream = try await client.streamingChat(
                        body: .init(
                            messages: [
                                .system(content: .text("Reply YES to every query.")),
                                .user(content: userContent),
                            ],
                            maxCompletionTokens: 32,
                        ),
                    )

                    var reasoningContent = ""
                    var responseContent = ""
                    var collectedToolCalls: [ToolRequest] = []

                    for try await object in stream {
                        switch object {
                        case let .reasoning(value):
                            reasoningContent += value
                        case let .text(value):
                            responseContent += value
                        case let .tool(call):
                            collectedToolCalls.append(call)
                        case let .image(url):
                            // MARK: TODO

                            print(url)
                        }
                    }

                    var trimmedContent = responseContent
                        .trimmingCharacters(in: .whitespacesAndNewlines)

                    for terminator in ChatClientConstants.additionalTerminatingTokens {
                        while trimmedContent.hasSuffix(terminator) {
                            trimmedContent.removeLast(terminator.count)
                        }
                    }

                    trimmedContent = trimmedContent.trimmingCharacters(in: .whitespacesAndNewlines)

                    if trimmedContent.isEmpty,
                       reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       collectedToolCalls.isEmpty
                    {
                        if let error = client.collectedErrors, !error.isEmpty {
                            throw NSError(
                                domain: "Model",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: error],
                            )
                        }

                        completion(
                            .failure(
                                NSError(
                                    domain: "Model",
                                    code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: String(localized: "Failed to generate text.")],
                                ),
                            ),
                        )
                    } else {
                        Logger.model.debugFile(
                            "model \(model.model_identifier) generates output for test case: \(trimmedContent)"
                        )
                        completion(.success(()))
                    }
                }
            } catch {
                Logger.model.errorFile("local model test failed: \(error.localizedDescription)")
                completion(.failure(error))
            }
        }
    }

    func testCloudModel(_ model: CloudModel, completion: @escaping (Result<Void, Error>) -> Void) {
        Task.detached { [weak self] in
            guard let self else { return }
            do {
                let inference = try await infer(
                    with: model.id,
                    maxCompletionTokens: 512,
                    input: [
                        .system(content: .text("Reply YES to every query.")),
                        .user(content: .text("YES or NO")),
                    ],
                )
                if !isEmptyResponse(inference) {
                    completion(.success(()))
                } else {
                    completion(
                        .failure(
                            NSError(
                                domain: "Model",
                                code: -1,
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        String(localized: "Model did not produce any textual output.")
                                ],
                            ),
                        ),
                    )
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

}

extension ModelManager {
    /// Get the body fields configured for a cloud model
    /// - Parameter identifier: The model identifier
    /// - Returns: A dictionary of body fields, or empty dictionary if not found or empty
    public func modelBodyFields(for identifier: ModelIdentifier) -> [String: Any] {
        guard let model = cloudModel(identifier: identifier),
              !model.bodyFields.isEmpty,
              let data = model.bodyFields.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return [:]
        }
        return jsonObject
    }

    private static func hasNonEmptyText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isEmptyResponse(_ response: ChatResponse) -> Bool {
        !Self.hasNonEmptyText(response.text)
            && !Self.hasNonEmptyText(response.reasoning)
            && response.tools.isEmpty
            && response.images.isEmpty
    }

    private func chatService(
        for identifier: ModelIdentifier,
        additionalBodyField: [String: Any],
    ) throws -> any ChatService {
        if let chatServiceFactory {
            return try chatServiceFactory(identifier, additionalBodyField)
        }
        return try makeDefaultChatService(
            for: identifier,
            additionalBodyField: additionalBodyField,
        )
    }

    private func makeDefaultChatService(
        for identifier: ModelIdentifier,
        additionalBodyField: [String: Any],
    ) throws -> any ChatService {
        if #available(iOS 26.0, macCatalyst 26.0, *), identifier == AppleIntelligenceModel.shared.modelIdentifier {
            return AppleIntelligenceChatClient()
        }
        if identifier == PrivateCloudComputeCenter.modelIdentifier {
            // Every stage of a cloud request goes to the in-app log; the
            // framework's own failures would otherwise leave no trace there.
            let log = PrivateCloudComputeRequestLog()
            do {
                let client = try PrivateCloudComputeCenter.shared.makeChatService(log: log)
                return PrivateCloudComputeLoggingChatService(inner: client, log: log)
            } catch {
                log.error("could not create the client: \(PrivateCloudComputeRequestLog.describe(error)); \(PrivateCloudComputeRequestLog.stateDescription())")
                throw error
            }
        }
        if let model = cloudModel(identifier: identifier) {
            let endpoint = resolveEndpointComponents(from: model.endpoint)
            // Use additionalBodyField directly without merging model's bodyFields
            // Callers should explicitly merge bodyFields if needed
            switch model.response_format {
            case .chatCompletions:
                return RemoteCompletionsChatClient(
                    model: model.model_identifier,
                    baseURL: endpoint.baseURL,
                    path: endpoint.path,
                    apiKey: model.token,
                    additionalHeaders: model.headers,
                    additionalBodyField: additionalBodyField,
                    dependencies: Self.remoteChatClientDependencies,
                )
            case .responses:
                return RemoteResponsesChatClient(
                    model: model.model_identifier,
                    baseURL: endpoint.baseURL,
                    path: endpoint.path,
                    apiKey: model.token,
                    additionalHeaders: model.headers,
                    additionalBodyField: additionalBodyField,
                    dependencies: Self.remoteChatClientDependencies,
                )
            }
        } else if let model = localModel(identifier: identifier) {
            let preferredKind: MLXModelKind = model.capabilities.contains(.visual) ? .vlm : .llm
            return MLXChatClient(
                url: modelContent(for: model),
                preferredKind: preferredKind,
            )
        } else {
            throw NSError(
                domain: "Model",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Model not found.")],
            )
        }
    }

    private func resolveEndpointComponents(from endpoint: String) -> (baseURL: String?, path: String?) {
        guard !endpoint.isEmpty,
              let components = URLComponents(string: endpoint),
              components.host != nil
        else {
            return (endpoint.isEmpty ? nil : endpoint, endpoint.isEmpty ? nil : "/")
        }

        var baseComponents = URLComponents()
        baseComponents.scheme = components.scheme
        baseComponents.user = components.user
        baseComponents.password = components.password
        baseComponents.host = components.host
        baseComponents.port = components.port
        let baseURL = baseComponents.string

        var pathComponents = URLComponents()
        let pathValue = components.path.isEmpty ? "/" : components.path
        pathComponents.path = pathValue
        pathComponents.queryItems = components.queryItems
        pathComponents.fragment = components.fragment
        let normalizedPath = pathComponents.string ?? pathValue

        return (baseURL, normalizedPath)
    }

    func prepareRequestBody(
        modelID: ModelIdentifier,
        messages: [ChatRequestBody.Message],
    ) -> [ChatRequestBody.Message] {
        // this model requires developer mode to work
        guard let model = cloudModel(identifier: modelID), model.capabilities.contains(.developerRole) else {
            return messages
        }
        return messages.map { message in
            switch message {
            case let .system(content, name):
                .developer(content: content, name: name)
            default:
                message
            }
        }
    }

    func infer(
        with modelID: ModelIdentifier,
        maxCompletionTokens: Int? = nil,
        input: [ChatRequestBody.Message],
        tools: [ChatRequestBody.Tool]? = nil,
        toolChoice: ChatRequestBody.ToolChoice? = nil,
    ) async throws -> ChatResponse {
        let (client, body) = try makeRequest(
            modelID: modelID,
            maxCompletionTokens: maxCompletionTokens,
            input: input,
            tools: tools,
            toolChoice: toolChoice,
        )
        let response = try await withOnDeviceQueue(for: modelID) {
            try await client.chat(body: body)
        }
        // Remote clients collect HTTP and provider errors instead of throwing
        // them, so an empty response would otherwise leave no trace.
        if let error = client.collectedErrors, !error.isEmpty {
            Logger.model.errorFile("model \(modelID) inference collected errors: \(error)")
        }
        return response
    }

    /// Builds the client and the request body shared by the buffered and the
    /// streaming entry points.
    private func makeRequest(
        modelID: ModelIdentifier,
        maxCompletionTokens: Int?,
        input: [ChatRequestBody.Message],
        tools: [ChatRequestBody.Tool]?,
        toolChoice: ChatRequestBody.ToolChoice?,
    ) throws -> (any ChatService, ChatRequestBody) {
        let client = try chatService(
            for: modelID,
            additionalBodyField: modelBodyFields(for: modelID),
        )
        var body = ChatRequestBody(
            messages: prepareRequestBody(modelID: modelID, messages: input),
            maxCompletionTokens: maxCompletionTokens,
            // No app-wide temperature: a model's own `temperature` in its
            // Extra Body is merged by the client, otherwise the provider default applies.
            temperature: nil,
            tools: tools,
            toolChoice: toolChoice,
        )
        body.preservesReasoningContent = modelCapabilities(identifier: modelID).contains(.preservedThinking)
        return (client, body)
    }

    /// - Parameter failsOnCollectedErrors: Remote clients record a dropped
    ///   connection in `collectedErrors` and still end their stream normally.
    ///   By default such an error is surfaced only when no text arrived, so
    ///   callers keep partial output. Pass `true` when a truncated result must
    ///   not be accepted; the stream then throws whenever an error was
    ///   collected, even after text.
    /// - Parameter throttleForUI: Smooths streaming deltas through
    ///   `BalancedEmitter` for Markdown UI layout. Pass `false` for headless
    ///   callers such as App Intents / Shortcuts that do not render tokens
    ///   incrementally and must finish within strict execution budgets (~30s).
    func streamingInfer(
        with modelID: ModelIdentifier,
        maxCompletionTokens: Int? = nil,
        input: [ChatRequestBody.Message],
        tools: [ChatRequestBody.Tool]? = nil,
        toolChoice: ChatRequestBody.ToolChoice? = nil,
        failsOnCollectedErrors: Bool = false,
        throttleForUI: Bool = true,
    ) async throws -> AsyncThrowingStream<ChatResponseChunk, Error> {
        let (client, body) = try makeRequest(
            modelID: modelID,
            maxCompletionTokens: maxCompletionTokens,
            input: input,
            tools: tools,
            toolChoice: toolChoice,
        )
        let onDeviceQueue = runsOnDevice(modelID) ? localInferenceQueue : nil
        return AsyncThrowingStream(ChatResponseChunk.self, bufferingPolicy: .unbounded) { cont in
            let reasoningEmitter: BalancedEmitter? = throttleForUI
                ? BalancedEmitter(
                    duration: 1.0,
                    frequency: 30,
                ) { chunk in
                    cont.yield(.reasoning(chunk))
                }
                : nil
            let textEmitter: BalancedEmitter? = throttleForUI
                ? BalancedEmitter(
                    duration: 0.5,
                    frequency: 20,
                ) { chunk in
                    cont.yield(.text(chunk))
                }
                : nil

            func produce() async {
                // Large outputs make each Markdown layout pass slow (~0.1s), so throttle the text emitter
                // as the emitted text grows. Only text is throttled because only text drives Markdown layout.
                var emittedTextCount = 0

                do {
                    let sequence = try await client.streamingChat(body: body)

                    for try await chunk in sequence {
                        switch chunk {
                        case let .reasoning(string) where string.isEmpty,
                             let .text(string) where string.isEmpty:
                            // Some Chat Completions providers (Ollama among them) send
                            // `"content": ""` beside every reasoning delta. Waiting on the
                            // other emitter for such a chunk would drain it one character
                            // per step, pacing the whole stream to about 30 characters a second.
                            break
                        case let .reasoning(string):
                            if let reasoningEmitter, let textEmitter {
                                await textEmitter.wait()
                                await reasoningEmitter.add(string)
                            } else {
                                cont.yield(.reasoning(string))
                            }
                        case let .text(string):
                            if let reasoningEmitter, let textEmitter {
                                await reasoningEmitter.wait()
                                if emittedTextCount >= 5000 {
                                    await textEmitter.update(duration: 1.0, frequency: 3)
                                } else if emittedTextCount >= 2000 {
                                    await textEmitter.update(duration: 1.0, frequency: 9)
                                } else if emittedTextCount >= 1000 {
                                    await textEmitter.update(duration: 0.5, frequency: 15)
                                }
                                await textEmitter.add(string)
                            } else {
                                cont.yield(.text(string))
                            }
                            emittedTextCount += string.count
                        default:
                            if let reasoningEmitter, let textEmitter {
                                await reasoningEmitter.wait()
                                await textEmitter.wait()
                            }
                            cont.yield(chunk)
                        }
                    }
                    if let reasoningEmitter, let textEmitter {
                        await reasoningEmitter.wait()
                        await textEmitter.wait()
                    }
                    if emittedTextCount == 0 {
                        Logger.model.debugFile("model \(modelID) generated no text output in streaming inference")
                    }
                    if emittedTextCount == 0 || failsOnCollectedErrors,
                       let error = client.collectedErrors
                    {
                        cont.finish(throwing: NSError(
                            domain: "Model",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: error],
                        ))
                        return
                    }
                    cont.finish()
                    return
                } catch {
                    cont.finish(throwing: error)
                    return
                }
            }

            let producer = Task.detached {
                // On-device models run one request at a time. The turn is held
                // from model load until the model's stream ends, and is given
                // back on every exit, cancellation included.
                var permit: LocalInferenceQueue.Permit?
                if let onDeviceQueue {
                    do {
                        permit = try await onDeviceQueue.acquire()
                    } catch {
                        cont.finish(throwing: error)
                        return
                    }
                }
                await produce()
                if let onDeviceQueue, let permit {
                    await onDeviceQueue.release(permit)
                }
            }

            // Stopping the consumer must stop the model too: the inner stream
            // only releases its work (such as the MLX queue permit or the
            // Apple Intelligence session) when its own consumer, the producer,
            // is cancelled. Cancelling the emitters resumes a producer parked
            // in wait() so it can observe that cancellation.
            cont.onTermination = { _ in
                producer.cancel()
                if let reasoningEmitter, let textEmitter {
                    Task.detached {
                        await reasoningEmitter.cancel()
                        await textEmitter.cancel()
                    }
                }
            }
        }
    }

    /// Whether `modelID` runs on this device (MLX or the Apple Foundation
    /// Model) and so must go through `localInferenceQueue`.
    func runsOnDevice(_ modelID: ModelIdentifier) -> Bool {
        if let onDeviceModelPredicate { return onDeviceModelPredicate(modelID) }
        if localModel(identifier: modelID) != nil { return true }
        if #available(iOS 26.0, macCatalyst 26.0, *), modelID == AppleIntelligenceModel.shared.modelIdentifier {
            return true
        }
        return false
    }

    private func withOnDeviceQueue<T: Sendable>(
        for modelID: ModelIdentifier,
        _ operation: @escaping @Sendable () async throws -> T,
    ) async throws -> T {
        guard runsOnDevice(modelID) else { return try await operation() }
        return try await localInferenceQueue.run {
            // The MLX client still takes a blocking semaphore when it starts.
            // Run it off the caller's executor, which may be the main actor,
            // so that wait can never stall the main thread.
            let task = Task.detached(operation: operation)
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }
    }

    func calculateEstimateTokensUsingCommonEncoder(
        input: [ChatRequestBody.Message],
        tools: [ChatRequestBody.Tool],
        includingReasoning: Bool = true,
    ) -> Int {
        assert(!Thread.isMainThread)

        func text(
            _ content: ChatRequestBody.Message.MessageContent<String, [String]>,
        ) -> String {
            switch content {
            case let .text(text):
                text
            case let .parts(strings):
                strings.joined(separator: "\n")
            }
        }

        // will pass to encoder later
        var estimatedInferenceText = ""

        // when processing images, assume 1 image = 512 tokens
        var estimatedAdditionalTokens = 0

        for message in input {
            switch message {
            case let .assistant(content, toolCalls, reasoning):
                estimatedInferenceText += "role: assistant\n"
                if let content { estimatedInferenceText += text(content) }
                // Reasoning only reaches the wire for preserved-thinking
                // models; counting it otherwise inflates the estimate and
                // triggers evictions the provider would never ask for.
                if includingReasoning, let reasoning, !reasoning.isEmpty {
                    estimatedInferenceText += "reasoning: \(reasoning)\n"
                }
                if let toolCalls, !toolCalls.isEmpty {
                    estimatedInferenceText += "calls: \(toolCalls)\n"
                }
            case let .system(content, name):
                estimatedInferenceText += "role: assistant\n"
                estimatedInferenceText += text(content)
                if let name { estimatedInferenceText += "name: \(name)\n" }
            case let .user(content, name):
                estimatedInferenceText += "role: user\n"
                if let name { estimatedInferenceText += "name: \(name)\n" }
                switch content {
                case let .text(text):
                    estimatedInferenceText += text
                case let .parts(contentParts):
                    for part in contentParts {
                        switch part {
                        case let .text(text): estimatedInferenceText += text
                        case .imageURL: estimatedAdditionalTokens += 512
                        case .audioBase64: estimatedAdditionalTokens += 1024
                        }
                    }
                }
            case let .developer(content, name):
                estimatedInferenceText += "role: developer\n"
                estimatedInferenceText += text(content)
                if let name { estimatedInferenceText += "name: \(name)\n" }
            case let .tool(content, id):
                estimatedInferenceText += "role: tool \(id)\n"
                estimatedInferenceText += text(content)
            }
        }

        if !tools.isEmpty {
            let encoder = JSONEncoder()
            if let toolText = try? encoder.encode(tools),
               let toolString = String(data: toolText, encoding: .utf8)
            {
                estimatedInferenceText += "tools: \(toolString)\n"
            } else { assertionFailure() }
        }

        let encoder = GPTEncoder()
        let tokens = encoder.encode(text: estimatedInferenceText)

        return tokens.count + estimatedAdditionalTokens
    }
}
