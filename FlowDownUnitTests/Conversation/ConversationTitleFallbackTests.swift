@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct ConversationTitleFallbackTests {
    private static let fallbackTitleCases: [(input: String, expected: String?)] = {
        let a49 = String(repeating: "a", count: 49)
        let a50 = String(repeating: "a", count: 50)
        let a51 = String(repeating: "a", count: 51)
        let spacedWords = Array(repeating: "abcd", count: 10).joined(separator: "     ")
        let collapsedWords = Array(repeating: "abcd", count: 10).joined(separator: " ")
        let family60 = String(repeating: "👨‍👩‍👧‍👦", count: 60)
        let family50 = String(repeating: "👨‍👩‍👧‍👦", count: 50)
        let flag50 = String(repeating: "🇯🇵", count: 50)
        let chinese = String(repeating: "京都旅行计划", count: 10)
        let chinese50 = String(chinese.prefix(50))
        return [
            ("Plan a trip to Kyoto", "Plan a trip to Kyoto"),
            ("  Plan a\n\n  trip\tto \r\n  Kyoto \n", "Plan a trip to Kyoto"),
            ("Plan a three-day trip to Kyoto in spring with temples, gardens and food", "Plan a three-day trip to Kyoto in spring with temp…"),
            (a50, a50),
            (a51, "\(a50)…"),
            (spacedWords, collapsedWords),
            ("\(a49) tail", "\(a49)…"),
            (family60, "\(family50)…"),
            (flag50, flag50),
            (chinese, "\(chinese50)…"),
            ("東京の天気は？", "東京の天気は？"),
            ("", nil),
            (" \n\t \r\n ", nil),
        ]
    }()

    @Test(arguments: Self.fallbackTitleCases)
    func `fallback title normalizes whitespace truncates and counts grapheme clusters`(sample: (input: String, expected: String?)) {
        #expect(ConversationFallbackTitle.make(from: sample.input) == sample.expected)
    }

    @Test
    func `fallback title length limits and boundary counts hold`() throws {
        let longTitle = try #require(ConversationFallbackTitle.make(from: "Plan a three-day trip to Kyoto in spring with temples, gardens and food"))
        #expect(longTitle.count == ConversationFallbackTitle.lengthLimit + 1 && Array(repeating: "abcd", count: 10).joined(separator: " ").count == 49 && "👨‍👩‍👧‍👦".count == 1)
        #expect(ConversationFallbackTitle.lengthLimit == 50 && ConversationMetadataToolCall.titleLengthLimit == 32)
    }

    @Test(arguments: [
        (String(localized: "Conversation"), true), ("Conversation", true), ("对话", true), ("Unterhaltung", true),
        ("", true), ("  ", true), ("My trip", false),
    ])
    func `default name is recognized in every language and when blank`(title: String, expected: Bool) {
        #expect(ConversationFallbackTitle.isDefault(title) == expected)
    }

    @Test(arguments: [
        (String(localized: "Attached \(3) Documents"), true), ("Attached 12 Documents", true),
        ("Attached many Documents", false), ("Attached  Documents", false), ("Plan a trip", false),
    ])
    func `attachment caption is recognized`(text: String, expected: Bool) {
        #expect(ConversationFallbackTitle.isAttachmentCaption(text) == expected)
    }

    @Test @MainActor
    func `first send applies fallback immediately and replaces only when auto rename succeeds`() async throws {
        try await withAppleIntelligence { id, session, modelID in
            let (reply, continuation) = AsyncStream<ChatResponseChunk>.makeStream()
            let service = ChatServiceSpy(chatHandler: { _ in Self.metadataResponse("Kyoto Spring Trip") }, streamHandler: { _ in AnyAsyncSequence(reply) })
            try await ConvTest.withChatService(service) {
                let finished = ConvTest.Flag()
                session.doInfere(modelID: modelID, inputObject: .init(text: "Plan a three-day trip\nto Kyoto in spring")) { finished.value = true }
                try await ConvTest.waitUntil { Self.conversation(id)?.title == "Plan a three-day trip to Kyoto in spring" }
                #expect(!finished.value && Self.conversation(id)?.shouldAutoRename == true)
                continuation.yield(.text("Day one: Fushimi Inari."))
                continuation.finish()
                try await ConvTest.waitUntil(timeout: .seconds(15)) { finished.value }
                try expectState(id, title: "Kyoto Spring Trip", autoRename: false, hasIcon: true)
            }
        }
        try await withConversation(shouldAutoRename: false) { id, session in
            try await ConvTest.withChatService(ConvTest.streamingSpy([.text("Sure.")])) {
                let finished = ConvTest.Flag()
                session.doInfere(modelID: Self.noToolsModel, inputObject: .init(text: "Compare two rice cookers")) { finished.value = true }
                try await ConvTest.waitUntil(timeout: .seconds(15)) { finished.value }
                try expectState(id, title: "Compare two rice cookers", autoRename: false)
            }
        }
    }

    @Test @MainActor
    func `title generation outcomes for tool and non-tool models`() async throws {
        try await withConversation { id, session in
            ConvTest.append(session, .user, "Plan a three-day trip\nto Kyoto in spring with temples, gardens and food")
            ConvTest.append(session, .assistant, "Day one: Fushimi Inari.")
            ConvTest.append(session, .user, "Add a day in Nara")
            ConvTest.append(session, .assistant, "Day four: Nara Park.")
            await session.updateTitleAndIcon()
            try expectState(id, title: "Plan a three-day trip to Kyoto in spring with temp…", autoRename: false, hasIcon: false)
        }
        try await withAppleIntelligence { id, session, _ in
            ConvTest.append(session, .user, "Compare two rice cookers")
            session.applyFallbackTitleIfNeeded()
            ConvTest.append(session, .assistant, "Here is a comparison.")
            let service = ChatServiceSpy()
            try await ConvTest.withChatService(service) { await session.updateTitleAndIcon() }
            #expect(service.receivedBodies.count == 1)
            try expectState(id, title: "Compare two rice cookers", autoRename: false)
        }
        try await withAppleIntelligence { id, session, _ in
            ConvTest.append(session, .user, "Compare two rice cookers")
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "Compare two rice cookers", autoRename: true)
            ConvTest.append(session, .assistant, "Here is a comparison.")
            try await ConvTest.withChatService(ChatServiceSpy(chatHandler: { _ in Self.metadataResponse("Rice Cooker Comparison") })) {
                await session.updateTitleAndIcon()
            }
            try expectState(id, title: "Rice Cooker Comparison", autoRename: false)
            session.applyFallbackTitleIfNeeded()
            #expect(Self.conversation(id)?.title == "Rice Cooker Comparison")
        }
    }

    @Test @MainActor
    func `attachments only and assistant-only conversations keep default name until user text arrives`() async throws {
        try await withConversation { id, session in
            let attachmentOnly = ConvTest.append(session, .user, String(localized: "Attached \(1) Documents"))
            session.addAttachments([ConvTest.textAttachment()], to: attachmentOnly)
            let holder = ConvTest.append(session, .user, "Received an image")
            session.markAsAttachmentHolder(holder)
            ConvTest.append(session, .assistant, "A note about cats.")
            session.applyFallbackTitleIfNeeded()
            await session.updateTitleAndIcon()
            try expectState(id, title: Self.defaultTitle, autoRename: true)

            ConvTest.append(session, .user, "What breed is it?")
            session.applyFallbackTitleIfNeeded()
            #expect(Self.conversation(id)?.title == "What breed is it?")
            ConvTest.append(session, .assistant, "A Maine Coon.")
            await session.updateTitleAndIcon()
            try expectState(id, title: "What breed is it?", autoRename: false)
        }
        try await withConversation { id, session in
            ConvTest.append(session, .assistant, "Welcome.")
            session.applyFallbackTitleIfNeeded()
            await session.updateTitleAndIcon()
            #expect(Self.conversation(id)?.title == Self.defaultTitle)
        }
    }

    @Test @MainActor
    func `stuck default name takes first message and explicit titles are never overwritten`() async throws {
        try await withConversation(shouldAutoRename: false) { id, session in
            ConvTest.append(session, .user, "Explain\nmonads   simply")
            ConvTest.append(session, .assistant, "A monad is…")
            session.save()
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "Explain monads simply", autoRename: false)
        }
        try await withAppleIntelligence { id, session, _ in
            ConvTest.append(session, .user, "Plan a trip")
            session.applyFallbackTitleIfNeeded()
            #expect(Self.conversation(id)?.title == "Plan a trip")
            ConvTest.append(session, .assistant, "Sure.")
            rename(id, to: "My trip")
            try await ConvTest.withChatService(ChatServiceSpy(chatHandler: { _ in Self.metadataResponse("Trip Planning") })) {
                await session.updateTitleAndIcon()
            }
            ConvTest.append(session, .user, "Add a day")
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "My trip", autoRename: false)
        }
        try await withConversation { id, session in
            ConvTest.append(session, .user, "Plan a trip")
            ConvTest.append(session, .assistant, "Sure.")
            rename(id, to: "My trip")
            await session.updateTitleAndIcon()
            #expect(Self.conversation(id)?.title == "My trip")
        }
        try await withConversation { id, session in
            ConvTest.append(session, .user, "Plan a trip")
            session.applyFallbackTitleIfNeeded()
            ConversationManager.shared.applyMetadata(ConversationMetadata(title: "Trip Planning", icon: nil), to: id, isAutomatic: false)
            session.applyFallbackTitleIfNeeded()
            try expectState(id, title: "Trip Planning", autoRename: false)
        }
    }

    private static let noToolsModel = "unit-test-model-without-tools"
    private static var defaultTitle: String { String(localized: "Conversation") }
    private static func conversation(_ id: Conversation.ID) -> Conversation? { ConversationManager.shared.conversation(identifier: id) }
    private static func metadataResponse(_ title: String) -> ChatResponse {
        ChatResponse(reasoning: "", text: "", images: [], tools: [ToolRequest(name: ConversationMetadataToolCall.name, args: #"{"title":"\#(title)","icon":"🗾"}"#)])
    }

    private func expectState(_ id: Conversation.ID, title: String, autoRename: Bool, hasIcon: Bool? = nil) throws {
        let conversation = try #require(Self.conversation(id))
        #expect(conversation.title == title && conversation.shouldAutoRename == autoRename)
        if let hasIcon { #expect(!conversation.icon.isEmpty == hasIcon) }
    }

    @MainActor
    private func rename(_ id: Conversation.ID, to title: String) {
        ConversationManager.shared.editConversation(identifier: id) {
            $0.update(\.title, to: title)
            $0.update(\.shouldAutoRename, to: false)
        }
    }

    @MainActor
    private func withConversation(modelID: ModelManager.ModelIdentifier = noToolsModel, shouldAutoRename: Bool = true, _ body: @MainActor (Conversation.ID, ConversationSession) async throws -> Void) async throws {
        try await ConvTest.withSession(title: Self.defaultTitle, modelID: modelID, shouldAutoRename: shouldAutoRename, scanAll: true, setChatModel: true) { try await body($0.id, $1) }
    }

    @MainActor
    private func withAppleIntelligence(_ body: @MainActor (Conversation.ID, ConversationSession, ModelManager.ModelIdentifier) async throws -> Void) async throws {
        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return }
        let modelID = AppleIntelligenceModel.shared.modelIdentifier
        try await withConversation(modelID: modelID) { try await body($0, $1, modelID) }
    }
}
