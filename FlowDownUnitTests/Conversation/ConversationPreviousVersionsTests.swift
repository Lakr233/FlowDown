//
//  ConversationPreviousVersionsTests.swift
//  FlowDownUnitTests
//

@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct ConversationPreviousVersionsTests {
    @Test
    @MainActor
    func retryFromAssistantAndUser_capturesPreviousVersionAndSkipsEmptyReplies() async throws {
        try await withTemporarySession { _, session in
            let user = session.appendNewMessage(role: .user)
            user.update(\.document, to: "Explain gravity.")
            let assistant = session.appendNewMessage(role: .assistant)
            assistant.update(\.document, to: "First answer about gravity.")
            assistant.update(\.reasoningContent, to: "Thinking about Newton and Einstein.")
            assistant.update(\.thinkingDuration, to: 4)
            let originalCreation = assistant.creation

            let fromAssistant = session.capturedPreviousVersionsForRetry(
                triggeredBy: assistant.objectId,
                nearestUserMessage: user,
            )
            let fromUser = session.capturedPreviousVersionsForRetry(
                triggeredBy: user.objectId,
                nearestUserMessage: user,
            )

            #expect(fromAssistant.count == 1)
            #expect(fromAssistant.first?.document == "First answer about gravity.")
            #expect(fromAssistant.first?.reasoningContent == "Thinking about Newton and Einstein.")
            #expect(fromAssistant.first?.thinkingDuration == 4)
            #expect(abs((fromAssistant.first?.createdAt.timeIntervalSince1970 ?? 0) - originalCreation.timeIntervalSince1970) < 0.01)

            #expect(fromUser.count == 1)
            #expect(fromUser.first?.document == "First answer about gravity.")

            // Empty and placeholder replies are never recorded as history.
            assistant.update(\.document, to: "   \n  ")
            #expect(session.capturedPreviousVersionsForRetry(triggeredBy: assistant.objectId, nearestUserMessage: user).isEmpty)

            assistant.update(\.document, to: "Thinking finished without output any content.")
            #expect(session.capturedPreviousVersionsForRetry(triggeredBy: assistant.objectId, nearestUserMessage: user).isEmpty)
        }
    }

    @Test
    @MainActor
    func multipleRetries_accumulateNewestFirstAndEnforceLimits() async throws {
        try await withTemporarySession { _, session in
            let user = session.appendNewMessage(role: .user)
            user.update(\.document, to: "Draft a tagline.")
            let reply1 = session.appendNewMessage(role: .assistant)
            reply1.update(\.document, to: "Version 1")

            let carried1 = session.capturedPreviousVersionsForRetry(
                triggeredBy: reply1.objectId,
                nearestUserMessage: user,
            )
            #expect(carried1.map(\.document) == ["Version 1"])

            // Simulate turn 2 completing and attaching carried1.
            let user2 = session.appendNewMessage(role: .user)
            user2.update(\.document, to: "Draft a tagline.")
            let reply2 = session.appendNewMessage(role: .assistant)
            reply2.update(\.document, to: "Version 2")
            session.attachCarriedPreviousVersions(carried1, afterUserMessageID: user2.objectId)
            #expect(session.previousVersions(of: reply2).map(\.document) == ["Version 1"])

            // Simulate turn 3 retrying reply2: Version 2 should now be newest, then Version 1.
            let carried2 = session.capturedPreviousVersionsForRetry(
                triggeredBy: reply2.objectId,
                nearestUserMessage: user2,
            )
            #expect(carried2.map(\.document) == ["Version 2", "Version 1"])

            let user3 = session.appendNewMessage(role: .user)
            user3.update(\.document, to: "Draft a tagline.")
            let reply3 = session.appendNewMessage(role: .assistant)
            reply3.update(\.document, to: "Version 3")
            session.attachCarriedPreviousVersions(carried2, afterUserMessageID: user3.objectId)
            #expect(session.previousVersions(of: reply3).map(\.document) == ["Version 2", "Version 1"])

            // Count cap keeps the newest `maxCount` versions.
            let many = (1 ... 15).map { AssistantReplyVersion(document: "Reply \($0)") }
            let capped = AssistantReplyVersion.normalized(many)
            #expect(capped.count == AssistantReplyVersion.maxCount)
            #expect(capped.first?.document == "Reply 1")
            #expect(capped.last?.document == "Reply \(AssistantReplyVersion.maxCount)")

            // Byte ceiling drops oldest entries first.
            let largeChunk = String(repeating: "a", count: 1200)
            let oversized = (1 ... 5).map { AssistantReplyVersion(document: "V\($0)-" + largeChunk) }
            let byteCapped = AssistantReplyVersion.normalized(oversized, maxCount: 10, maxEncodedBytes: 3000)
            #expect(byteCapped.count < oversized.count)
            #expect(byteCapped.first?.document.hasPrefix("V1-") == true)
            #expect(AssistantReplyVersion.encodedByteCount(of: byteCapped) <= 3000)
        }
    }

    @Test
    @MainActor
    func restorePreviousVersion_swapsWithoutLosingEitherAndPreservesOrder() async throws {
        try await withTemporarySession { _, session in
            let user = session.appendNewMessage(role: .user)
            user.update(\.document, to: "Pick a color.")
            let assistant = session.appendNewMessage(role: .assistant)
            assistant.update(\.document, to: "Current blue answer")
            assistant.update(\.reasoningContent, to: "Blue reasoning")
            assistant.update(\.thinkingDuration, to: 3)
            let originalCreation = assistant.creation

            let olderDate = originalCreation.addingTimeInterval(-120)
            let olderVersion = AssistantReplyVersion(
                id: "older-v1",
                document: "Older green answer",
                reasoningContent: "Green reasoning",
                thinkingDuration: 7,
                createdAt: olderDate,
            )
            session.encodePreviousVersions([olderVersion], on: assistant)

            session.restorePreviousVersion(id: "older-v1", for: assistant.objectId)
            try await waitUntil { assistant.document == "Older green answer" }

            #expect(assistant.document == "Older green answer")
            #expect(assistant.reasoningContent == "Green reasoning")
            #expect(assistant.thinkingDuration == 7)
            // Message creation stays anchored so conversation sorting cannot shift.
            #expect(assistant.creation == originalCreation)
            #expect(abs(session.currentVersionCreatedAt(of: assistant).timeIntervalSince1970 - olderDate.timeIntervalSince1970) < 0.01)

            let updatedHistory = session.previousVersions(of: assistant)
            #expect(updatedHistory.count == 1)
            #expect(updatedHistory.first?.document == "Current blue answer")
            #expect(updatedHistory.first?.reasoningContent == "Blue reasoning")
            #expect(updatedHistory.first?.thinkingDuration == 3)
        }
    }

    @Test
    @MainActor
    func modelContext_onlySendsCurrentVersionNeverPreviousVersions() async throws {
        try await withTemporarySession { _, session in
            let user = session.appendNewMessage(role: .user)
            user.update(\.document, to: "Hello")
            let assistant = session.appendNewMessage(role: .assistant)
            assistant.update(\.document, to: "VISIBLE_CURRENT_ANSWER")
            assistant.update(\.reasoningContent, to: "VISIBLE_CURRENT_REASONING")
            session.encodePreviousVersions([
                AssistantReplyVersion(
                    document: "SECRET_OLD_VERSION_CONTENT",
                    reasoningContent: "SECRET_OLD_VERSION_REASONING",
                ),
            ], on: assistant)

            var requestMessages: [ChatRequestBody.Message] = []
            await session.buildInitialRequestMessages(&requestMessages, [])

            let assistantMessages = requestMessages.compactMap { message -> (String?, String?)? in
                guard case let .assistant(content, _, reasoning) = message else { return nil }
                if case let .text(text) = content {
                    return (text, reasoning)
                }
                return (nil, reasoning)
            }
            #expect(assistantMessages.count == 1)
            #expect(assistantMessages.first?.0 == "VISIBLE_CURRENT_ANSWER")
            #expect(assistantMessages.first?.1 == "VISIBLE_CURRENT_REASONING")
            let serialized = String(describing: requestMessages)
            #expect(!serialized.contains("SECRET_OLD_VERSION_CONTENT"))
            #expect(!serialized.contains("SECRET_OLD_VERSION_REASONING"))
        }
    }

    @Test
    @MainActor
    func listEntriesAndFooterHeight_showOnlyAfterStreamingWithHistory() async throws {
        try await withTemporarySession { _, session in
            let user = session.appendNewMessage(role: .user)
            user.update(\.document, to: "Hi")
            let assistant = session.appendNewMessage(role: .assistant)
            assistant.update(\.document, to: "Latest reply")
            session.encodePreviousVersions([
                AssistantReplyVersion(document: "Older reply 1"),
                AssistantReplyVersion(document: "Older reply 2"),
            ], on: assistant)

            let list = MessageListView()
            list.session = session

            let streamingEntries = list.entries(from: session.messages, isExecuting: true)
            let finishedEntries = list.entries(from: session.messages, isExecuting: false)

            guard case let .aiContent(_, streamingRep) = streamingEntries.last(where: {
                if case .aiContent = $0 { true } else { false }
            }), case let .aiContent(_, finishedRep) = finishedEntries.last(where: {
                if case .aiContent = $0 { true } else { false }
            }) else {
                Issue.record("expected assistant entries")
                return
            }

            #expect(streamingRep.isStreaming)
            #expect(streamingRep.previousVersionCount == 2)
            #expect(!finishedRep.isStreaming)
            #expect(finishedRep.previousVersionCount == 2)

            let font = UIFont.preferredFont(forTextStyle: .body)
            #expect(AiMessageView.previousVersionsFooterHeight(count: 2, isStreaming: true, font: font) == 0)
            #expect(AiMessageView.previousVersionsFooterHeight(count: 0, isStreaming: false, font: font) == 0)
            #expect(AiMessageView.previousVersionsFooterHeight(count: 2, isStreaming: false, font: font) > 0)
        }
    }
}

private extension ConversationPreviousVersionsTests {
    @MainActor
    func withTemporarySession(
        _ body: @MainActor (Conversation, ConversationSession) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let conversation = sdb.conversationMake { conversation in
            conversation.update(\.title, to: "Previous Versions Tests \(UUID().uuidString.prefix(8))")
        }
        let session = ConversationSessionManager.shared.session(for: conversation.id)

        do {
            try await body(conversation, session)
            ConversationManager.shared.deleteConversation(identifier: conversation.id)
        } catch {
            ConversationManager.shared.deleteConversation(identifier: conversation.id)
            throw error
        }
    }

    @MainActor
    func waitUntil(
        timeout: Duration = .seconds(5),
        pollInterval: Duration = .milliseconds(20),
        _ condition: @MainActor () -> Bool,
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: pollInterval)
        }

        throw NSError(
            domain: "ConversationPreviousVersionsTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for condition."],
        )
    }
}
