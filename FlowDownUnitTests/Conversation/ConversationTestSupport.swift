@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

enum ConvTest {
    final class Flag: @unchecked Sendable { var value = false }
    static let sampleTimestamp = "2026-12-09 22:52 Wednesday (Asia/Shanghai, GMT+08:00)"

    @MainActor
    static func withSession(
        title: String = "Test \(UUID().uuidString.prefix(8))",
        modelID: String? = nil,
        shouldAutoRename: Bool? = nil,
        scanAll: Bool = false,
        setChatModel: Bool = false,
        _ body: @MainActor (Conversation, ConversationSession) async throws -> Void
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let conversation = sdb.conversationMake { c in
            c.update(\.title, to: title)
            if let modelID { c.update(\.modelId, to: modelID) }
            if let shouldAutoRename { c.update(\.shouldAutoRename, to: shouldAutoRename) }
        }
        if scanAll { ConversationManager.shared.scanAll() }
        let session = ConversationSessionManager.shared.session(for: conversation.id)
        // The 6.0 path opens the file off the main thread (step 3, commit 3.5): the body starts once it is open.
        await session.waitUntilOpen()
        if setChatModel, let modelID { session.models.chat = modelID }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        try await body(conversation, session)
    }

    @MainActor
    static func withChatService(_ service: ChatServiceSpy, _ body: @MainActor () async throws -> Void) async throws {
        let manager = ModelManager.shared
        let original = manager.chatServiceFactory
        manager.chatServiceFactory = { _, _ in service }
        defer { manager.chatServiceFactory = original }
        try await body()
    }

    @MainActor
    static func waitUntil(timeout: Duration = .seconds(5), pollInterval: Duration = .milliseconds(20), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: pollInterval)
        }
        throw NSError(domain: "ConvTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for condition."])
    }

    static func runOffMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(with: .init(catching: work)) }
        }
    }

    @MainActor @discardableResult
    static func append(_ session: ConversationSession, _ role: Message.Role, _ text: String = "", reasoning: String? = nil, thinkingDuration: TimeInterval? = nil) -> Message {
        session.appendNewMessage(role: role) {
            if !text.isEmpty { $0.update(\.document, to: text) }
            if let reasoning { $0.update(\.reasoningContent, to: reasoning) }
            if let thinkingDuration { $0.update(\.thinkingDuration, to: thinkingDuration) }
        }
    }

    static func streamingSpy(_ chunks: [ChatResponseChunk]) -> ChatServiceSpy {
        ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream(chunks)) })
    }

    @MainActor
    static func replay(_ session: ConversationSession, placement: ConversationSystemPromptBuilder.ContextPlacement = .finalUserMessage, dynamicInfo: Bool? = nil) async -> [ChatRequestBody.Message] {
        var messages: [ChatRequestBody.Message] = []
        if let dynamicInfo {
            await session.buildInitialRequestMessages(&messages, [], contextPlacement: placement, includeDynamicSystemInfo: dynamicInfo)
        } else {
            await session.buildInitialRequestMessages(&messages, [], contextPlacement: placement)
        }
        return messages
    }

    static func textAttachment() -> RichEditorView.Object.Attachment {
        .init(type: .text, name: "notes.txt", previewImage: .init(), imageRepresentation: .init(), textRepresentation: "notes", storageSuffix: UUID().uuidString)
    }

    static func imageAttachment(text: String = "") -> RichEditorView.Object.Attachment {
        let data = ModelManager.testImage.pngData() ?? Data()
        return .init(type: .image, name: "square.png", previewImage: data, imageRepresentation: data, textRepresentation: text, storageSuffix: UUID().uuidString)
    }

    static func jsonObject(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

extension ConversationSession {
    /// Trims a list once, as a turn's first request is trimmed: the last message is the current turn, and the rest is cut to
    /// about 70% of the context when it does not fit.
    func removeOutOfContextContents(_ requestMessages: inout [ChatRequestBody.Message], _ tools: [ChatRequestBody.Tool]?, _ modelContextLength: Int, preservesReasoning: Bool) throws -> Bool {
        let historyCount = max(0, requestMessages.filter { !$0.isSystemMessage }.count - 1)
        let trimmed = try Self.trimmedRequest(requestMessages, historyCount: historyCount, tools: tools, contextLength: modelContextLength, preservesReasoning: preservesReasoning, reusing: nil)
        guard trimmed.cut != nil else { return false }
        requestMessages = trimmed.messages
        return true
    }
}
