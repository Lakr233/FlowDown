//
//  ConversationSearchTests.swift
//  FlowDownUnitTests
//

@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

@Suite(.serialized)
struct ConversationSearchTests {
    @Test
    @MainActor
    func searchMessageWithLongerLowercaseForm_returnsPreview() async throws {
        try await withTemporarySession { conversation, session in
            // "İ" lowercases to two scalars, so a lowercased copy is longer.
            session.appendNewMessage(role: .user) {
                $0.update(\.document, to: "İstanbul'a gidiyorum")
            }
            session.save()

            for query in ["gidiyorum", "GIDIYORUM"] {
                let results = ConversationManager.shared
                    .searchConversations(query: query)
                    .filter { $0.conversation.id == conversation.id }
                #expect(results.count == 1)
                #expect(results.first?.matchType == .message)
                #expect(results.first?.messagePreview?.contains("gidiyorum") == true)
            }
        }
    }

    @Test
    func recentConversations_matchesSidebarOrderAndLatestNonSystemPreview() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let olderFavorite = makeConversation(
            id: "conv-fav-old",
            title: "Pinned Older",
            creation: baseDate.addingTimeInterval(-3600),
            isFavorite: true,
        )
        let newerFavorite = makeConversation(
            id: "conv-fav-new",
            title: "Pinned Newer",
            creation: baseDate.addingTimeInterval(-600),
            isFavorite: true,
        )
        let newestRegular = makeConversation(
            id: "conv-reg-new",
            title: "Newest Chat",
            creation: baseDate,
        )
        let tieA = makeConversation(
            id: "conv-tie-a",
            title: "Tie A",
            creation: baseDate.addingTimeInterval(-1200),
        )
        let tieB = makeConversation(
            id: "conv-tie-b",
            title: "Tie B",
            creation: baseDate.addingTimeInterval(-1200),
        )
        let emptyChat = makeConversation(
            id: "conv-empty",
            title: "Empty Chat",
            creation: baseDate.addingTimeInterval(-7200),
        )

        let messagesByID: [Conversation.ID: [Message]] = [
            newestRegular.id: [
                makeMessage(conversationID: newestRegular.id, role: .system, text: "Hidden system prompt"),
                makeMessage(conversationID: newestRegular.id, role: .user, text: "First line"),
                makeMessage(conversationID: newestRegular.id, role: .assistant, text: "Line one\n\nLine two\t  Line three"),
                makeMessage(conversationID: newestRegular.id, role: .system, text: "Trailing system note"),
            ],
            emptyChat.id: [
                makeMessage(conversationID: emptyChat.id, role: .system, text: "Only system message"),
            ],
        ]

        // Intentionally shuffled input order to verify deterministic sorting.
        let results = ConversationManager.buildRecentResults(
            conversations: [emptyChat, tieB, olderFavorite, newestRegular, tieA, newerFavorite],
            messagesProvider: { messagesByID[$0] ?? [] },
        )

        #expect(results.map(\.conversation.id) == [
            newerFavorite.id,
            olderFavorite.id,
            newestRegular.id,
            tieA.id,
            tieB.id,
            emptyChat.id,
        ])
        #expect(results.allSatisfy { $0.matchType == .recent })

        let newestResult = results.first { $0.conversation.id == newestRegular.id }
        #expect(newestResult?.messagePreview == "Line one Line two Line three")

        let emptyResult = results.first { $0.conversation.id == emptyChat.id }
        #expect(emptyResult?.messagePreview == nil)
    }

    @Test
    func searchConversations_sortsTitleBeforeMessageByMostRecentDeterministically() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let titleOlder = makeConversation(
            id: "title-old",
            title: "Spotlight Roadmap",
            creation: baseDate.addingTimeInterval(-3600),
        )
        let titleNewer = makeConversation(
            id: "title-new",
            title: "Spotlight Shortcuts",
            creation: baseDate.addingTimeInterval(-600),
        )
        let titleTieA = makeConversation(
            id: "title-tie-a",
            title: "Spotlight Alpha",
            creation: baseDate.addingTimeInterval(-1800),
        )
        let titleTieB = makeConversation(
            id: "title-tie-b",
            title: "Spotlight Beta",
            creation: baseDate.addingTimeInterval(-1800),
        )
        let messageNewest = makeConversation(
            id: "msg-newest",
            title: "General Notes",
            creation: baseDate,
        )
        let messageOlder = makeConversation(
            id: "msg-older",
            title: "Architecture",
            creation: baseDate.addingTimeInterval(-7200),
        )
        let unrelated = makeConversation(
            id: "unrelated",
            title: "Groceries",
            creation: baseDate.addingTimeInterval(600),
        )

        let messagesByID: [Conversation.ID: [Message]] = [
            titleNewer.id: [
                makeMessage(conversationID: titleNewer.id, role: .assistant, text: "Latest\npreview for title match"),
            ],
            messageNewest.id: [
                makeMessage(conversationID: messageNewest.id, role: .user, text: "Mentioning spotlight\nin a message body"),
            ],
            messageOlder.id: [
                makeMessage(conversationID: messageOlder.id, role: .assistant, text: "Earlier spotlight reference here"),
            ],
            unrelated.id: [
                makeMessage(conversationID: unrelated.id, role: .system, text: "spotlight inside system prompt should not match"),
            ],
        ]

        let results = ConversationManager.buildSearchResults(
            query: "spotlight",
            conversations: [messageOlder, unrelated, titleTieB, titleOlder, messageNewest, titleTieA, titleNewer],
            messagesProvider: { messagesByID[$0] ?? [] },
        )

        #expect(results.map(\.conversation.id) == [
            titleNewer.id,
            titleTieA.id,
            titleTieB.id,
            titleOlder.id,
            messageNewest.id,
            messageOlder.id,
        ])
        #expect(results.map(\.matchType) == [.title, .title, .title, .title, .message, .message])
        #expect(results[0].messagePreview == "Latest preview for title match")
        #expect(results[4].messagePreview?.contains("Mentioning spotlight in a message body") == true)
    }

    @Test
    func searchConversations_emptyOrWhitespaceQuery_returnsEmpty() {
        let conv = makeConversation(id: "c1", title: "Hello", creation: Date())
        #expect(ConversationManager.buildSearchResults(query: "", conversations: [conv], messagesProvider: { _ in [] }).isEmpty)
        #expect(ConversationManager.buildSearchResults(query: "   \n ", conversations: [conv], messagesProvider: { _ in [] }).isEmpty)
    }

    @Test
    func collapsedSingleLinePreview_handlesNewlinesAndEmptyInput() {
        #expect(ConversationManager.collapsedSingleLinePreview(from: "  Hello\n\nWorld\t!  ") == "Hello World !")
        #expect(ConversationManager.collapsedSingleLinePreview(from: "   \n\t  ") == nil)
        #expect(ConversationManager.collapsedSingleLinePreview(from: "") == nil)
    }
}

private extension ConversationSearchTests {
    func makeConversation(
        id: String,
        title: String,
        creation: Date,
        isFavorite: Bool = false,
    ) -> Conversation {
        let conversation = Conversation(deviceId: Storage.deviceId)
        conversation.update(\.objectId, to: id)
        conversation.update(\.title, to: title)
        conversation.update(\.creation, to: creation)
        conversation.update(\.isFavorite, to: isFavorite)
        return conversation
    }

    func makeMessage(
        conversationID: Conversation.ID,
        role: Message.Role,
        text: String,
    ) -> Message {
        let message = Message(deviceId: Storage.deviceId)
        message.update(\.conversationId, to: conversationID)
        message.update(\.role, to: role)
        message.update(\.document, to: text)
        return message
    }

    @MainActor
    func withTemporarySession(
        _ body: @MainActor (Conversation, ConversationSession) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let conversation = sdb.conversationMake { conversation in
            conversation.update(\.title, to: "Search Tests \(UUID().uuidString.prefix(8))")
        }
        // Search walks the manager's cached list, so load the new row into it.
        ConversationManager.shared.scanAll()
        let session = ConversationSessionManager.shared.session(for: conversation.id)

        do {
            try await body(conversation, session)
            ConversationManager.shared.deleteConversation(identifier: conversation.id)
        } catch {
            ConversationManager.shared.deleteConversation(identifier: conversation.id)
            throw error
        }
    }
}
