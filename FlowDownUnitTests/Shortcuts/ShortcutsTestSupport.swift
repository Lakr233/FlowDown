import AppIntents
@testable import ChatClientKit
@testable import FlowDown
import Foundation
import Storage
import Testing

enum STTest {
    final class Recorder: @unchecked Sendable {
        struct PersistInvocation {
            let modelIdentifier, userMessage, response, reasoning: String
            let attachments: [RichEditorView.Object.Attachment]
            let titleSource: String?
        }

        var resolvedModel: ShortcutsEntities.ModelEntity?
        var streamedMessages: [[ChatRequestBody.Message]] = []
        var persisted: [PersistInvocation] = []
        var preparePromptCallCount = 0
    }

    static func make<I>(_ value: I, _ configure: (I) -> Void) -> I {
        configure(value)
        return value
    }

    @MainActor
    static func withDependencies(_ dependencies: InferenceIntentHandler.Dependencies, body: () async throws -> Void) async throws {
        let original = InferenceIntentHandler.defaultDependencies
        InferenceIntentHandler.defaultDependencies = dependencies
        defer { InferenceIntentHandler.defaultDependencies = original }
        try await body()
    }

    @MainActor
    static func withSnapshot(_ snapshot: ShortcutsModelCatalog.Snapshot, body: () async throws -> Void) async throws {
        let original = ShortcutsModelCatalog.snapshotProvider
        ShortcutsModelCatalog.snapshotProvider = { snapshot }
        defer { ShortcutsModelCatalog.snapshotProvider = original }
        try await body()
    }

    @MainActor
    static func withNoGuideMessage(_ body: () async throws -> Void) async throws {
        let original = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = original }
        try await body()
    }

    @MainActor
    static func withConversation(title: String, messages: [(Message.Role, String, String)] = [], body: (Conversation) async throws -> Void) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let conversation = FlowDownTestContext.makeConversation(title: title) {
            $0.update(\.shouldAutoRename, to: false)
        }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        if !messages.isEmpty {
            let session = ConversationSessionManager.shared.session(for: conversation.id)
            await session.waitUntilOpen()
            for (role, doc, reasoning) in messages {
                session.appendNewMessage(role: role) {
                    $0.update(\.document, to: doc)
                    if !reasoning.isEmpty { $0.update(\.reasoningContent, to: reasoning) }
                }
            }
            session.save()
            await FlowDownTestContext.flushConversation(conversation.id)
        } else {
            await FlowDownTestContext.flushConversation(conversation.id)
        }
        try await body(conversation)
    }

    static func execute(_ message: String = "Hello", options: InferenceIntentHandler.Options = .init(allowsImages: false), deps: InferenceIntentHandler.Dependencies) async throws -> String {
        try await InferenceIntentHandler.execute(model: nil, message: message, image: nil, audio: nil, options: options, dependencies: deps)
    }

    typealias StreamHandler = (ModelManager.ModelIdentifier, [ChatRequestBody.Message], [ChatRequestBody.Tool]?, ChatRequestBody.ToolChoice?) async throws -> AsyncThrowingStream<ChatResponseChunk, Error>

    static func dependencies(
        capabilities: Set<ModelCapabilities> = [], appPrompt: String = "", defaultModelID: String = "shortcut-test-model",
        responseText: String? = nil, recorder: Recorder? = nil, onStream: StreamHandler? = nil,
    ) -> InferenceIntentHandler.Dependencies {
        var deps = InferenceIntentHandler.Dependencies.live
        deps.ensureModelsLoaded = {}
        deps.resolveModelIdentifier = { model in
            recorder?.resolvedModel = model
            return model?.id ?? defaultModelID
        }
        deps.modelCapabilities = { _ in capabilities }
        deps.preparePrompt = {
            recorder?.preparePromptCallCount += 1
            return appPrompt
        }
        let fallback: StreamHandler? = responseText.map { text in
            { _, _, _, _ in makeResponseStream([.text(text)]) }
        }
        if let handler = onStream ?? fallback {
            deps.streamingInfer = { id, messages, tools, choice in
                recorder?.streamedMessages.append(messages)
                return try await handler(id, messages, tools, choice)
            }
        }
        if let recorder {
            deps.persistConversation = { id, userMessage, attachments, response, reasoning, _, titleSource in
                recorder.persisted.append(.init(modelIdentifier: id, userMessage: userMessage, response: response, reasoning: reasoning, attachments: attachments, titleSource: titleSource))
            }
        }
        return deps
    }

    static func cloudModel(id: String, identifier: String = "fast-model", endpoint: String = "https://example.com", token: String = "tok", name: String) -> CloudModel {
        CloudModel(deviceId: "test", objectId: id, model_identifier: identifier, endpoint: endpoint, token: token, name: name)
    }

    static func snapshot(
        localModels: [LocalModel] = [], cloudModels: [CloudModel] = [], defaultModel: String = "",
        appleIntelligence: Bool = false, onDeviceAvailable: Bool = false, onDeviceID: String? = nil, onDeviceName: String? = nil,
        pccEnabled: Bool = false, pccAvailable: Bool = false, nameResolver: @escaping (ModelManager.ModelIdentifier) -> String = { $0 },
    ) -> ShortcutsModelCatalog.Snapshot {
        .init(
            localModels: localModels, cloudModels: cloudModels, defaultModelForConversation: defaultModel,
            appleIntelligenceEnabled: appleIntelligence, isOnDeviceAppleIntelligenceAvailable: onDeviceAvailable,
            onDeviceAppleIntelligenceIdentifier: onDeviceID, onDeviceAppleIntelligenceDisplayName: onDeviceName,
            privateCloudComputeEnabled: pccEnabled, isPrivateCloudComputeAvailable: pccAvailable, modelNameResolver: nameResolver,
        )
    }

    static func systemText(in messages: [ChatRequestBody.Message]) -> String {
        messages.compactMap { message -> String? in
            guard case let .system(content, _) = message else { return nil }
            switch content {
            case let .text(text): return text
            case let .parts(parts): return parts.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    static func userText(in messages: [ChatRequestBody.Message]) -> String? {
        guard case let .user(content, _) = messages.last else { return nil }
        switch content {
        case let .text(text): return text
        case let .parts(parts):
            return parts.compactMap {
                if case let .text(text) = $0 { return text }
                return nil
            }.joined(separator: "\n")
        }
    }

    static func userContentParts(in messages: [ChatRequestBody.Message]) -> [ChatRequestBody.Message.ContentPart]? {
        guard case let .user(.parts(parts), _) = messages.last else { return nil }
        return parts
    }

    static func wavData(sampleRate: Int = 16000, channelCount: Int = 1, duration: Double = 0.1) -> Data {
        func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let frames = max(Int(Double(sampleRate) * duration), 1)
        let blockAlign = channelCount * 2
        var pcm = Data(capacity: frames * blockAlign)
        for frame in 0 ..< frames {
            let sample = Int16((sin((2 * .pi * Double(frame) * 440.0) / Double(sampleRate)) * Double(Int16.max) * 0.25).rounded())
            for _ in 0 ..< channelCount { appendLE(UInt16(bitPattern: sample), to: &pcm) }
        }
        var data = Data(capacity: 44 + pcm.count)
        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + pcm.count), to: &data)
        data.append(contentsOf: "WAVEfmt ".utf8)
        for v: UInt32 in [16] { appendLE(v, to: &data) }
        for v: UInt16 in [1, UInt16(channelCount)] { appendLE(v, to: &data) }
        for v: UInt32 in [UInt32(sampleRate), UInt32(sampleRate * blockAlign)] { appendLE(v, to: &data) }
        for v: UInt16 in [UInt16(blockAlign), 16] { appendLE(v, to: &data) }
        data.append(contentsOf: "data".utf8)
        appendLE(UInt32(pcm.count), to: &data)
        data.append(pcm)
        return data
    }
}
