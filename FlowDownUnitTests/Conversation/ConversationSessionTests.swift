@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct ConversationSessionTests {
    private typealias MCPError = FlowDown.MCPError

    @Test @MainActor
    func `request link content index stores urls with incrementing references`() async throws {
        try await ConvTest.withSession { _, session in
            let (firstURL, secondURL) = (URL(string: "https://example.com/one")!, URL(string: "https://example.com/two")!)
            let (i1, i2) = try await ConvTest.runOffMain { (session.requestLinkContentIndex(firstURL), session.requestLinkContentIndex(secondURL)) }
            #expect(i1 == 1 && i2 == 2 && session.linkedContents[i1] == firstURL && session.linkedContents[i2] == secondURL)
        }
    }

    @Test @MainActor
    func `cancelCurrentTask waits for task teardown and clears executing state`() async throws {
        try await ConvTest.withSession { _, session in
            ConversationSessionManager.shared.markSessionExecuting(session.id)
            session.currentTask = Task { [weak session] in
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
                session?.currentTask = nil
            }
            await withCheckedContinuation { cont in session.cancelCurrentTask { cont.resume() } }
            #expect(session.currentTask == nil && !ConversationSessionManager.shared.isSessionExecuting(session.id))
        }
    }

    @Test @MainActor
    func `activity indicator drives the loading row and requestUpdate republishes messages`() async throws {
        try await ConvTest.withSession { _, session in
            let message = ConvTest.append(session, .user, "Hello FlowDown")
            session.save()
            session.notifyMessagesDidChange()
            let listView = MessageListView()
            listView.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
            listView.session = session
            listView.layoutIfNeeded()

            @MainActor
            func hasUser() -> Bool {
                listView.entries.contains {
                    if case let .userContent(id, _, _) = $0 { return id == message.id }
                    return false
                }
            }
            @MainActor
            func hasActivity(_ expected: String? = nil) -> Bool {
                listView.entries.contains {
                    if case let .activityReporting(content) = $0 { return expected == nil || content == expected }
                    return false
                }
            }
            try await ConvTest.waitUntil(timeout: .seconds(2)) { hasUser() }
            var emissions = 0
            let cancellable = session.messagesDidChange.dropFirst().sink { _ in emissions += 1 }
            defer { cancellable.cancel() }

            session.showActivity("Working")
            try await ConvTest.waitUntil(timeout: .seconds(2)) { hasActivity("Working") }
            await session.requestUpdate()
            try await ConvTest.waitUntil(timeout: .seconds(2)) { emissions >= 1 }
            #expect(hasActivity())

            session.endActivity()
            try await ConvTest.waitUntil(timeout: .seconds(2)) { hasUser() && !hasActivity() }
        }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func releaseOffMainThread_marksSessionCompletedOnMainThread() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let identifier = sdb.conversationMake { $0.update(\.title, to: "Deinit Tests \(UUID().uuidString.prefix(8))") }.id
        defer { ConversationManager.shared.deleteConversation(identifier: identifier) }

        let holder = SessionHolder()
        holder.session = ConversationSessionManager.shared.session(for: identifier)
        ConversationSessionManager.shared.invalidateSession(for: identifier)
        ConversationSessionManager.shared.markSessionExecuting(identifier)

        let completedOnMainThread: Bool = await withCheckedContinuation { continuation in
            holder.cancellable = ConversationSessionManager.shared.executingSessionsPublisher
                .first { !$0.contains(identifier) }
                .sink { _ in continuation.resume(returning: Thread.isMainThread) }
            Task.detached { holder.session = nil }
        }
        #expect(completedOnMainThread && !ConversationSessionManager.shared.isSessionExecuting(identifier))
    }

    @Test @MainActor
    func discardAndDeleteMessage_preserveAndCleanSupplementRows() async throws {
        try await ConvTest.withSession { conversation, session in
            try await appendSpaced(session, .user, "First question")
            let firstSearch = try await appendSpaced(session, .webSearch)
            try await appendSpaced(session, .assistant, "First answer")
            try await appendSpaced(session, .user, "Second question")
            let secondSearch = try await appendSpaced(session, .webSearch)
            let followUp = try await appendSpaced(session, .assistant)
            session.save()
            session.discard(messageIdentifier: followUp.objectId)
            let stored = sdb.listMessages(within: conversation.id).map(\.objectId)
            #expect(!stored.contains(followUp.objectId) && stored.contains(firstSearch.objectId) && stored.contains(secondSearch.objectId))
        }
        try await ConvTest.withSession { conversation, session in
            try await appendSpaced(session, .user, "First question")
            let earlierHint = try await appendSpaced(session, .hint, "Earlier hint")
            let firstAnswer = try await appendSpaced(session, .assistant, "First answer")
            try await appendSpaced(session, .user, "Second question")
            let search = try await appendSpaced(session, .webSearch)
            let hint = try await appendSpaced(session, .hint, "Attached hint")
            let secondAnswer = try await appendSpaced(session, .assistant, "Second answer")
            session.save()
            session.delete(messageIdentifier: secondAnswer.objectId)
            try await ConvTest.waitUntil(timeout: .seconds(2)) { !sdb.listMessages(within: conversation.id).contains { $0.objectId == secondAnswer.objectId } }
            let stored = sdb.listMessages(within: conversation.id).map(\.objectId)
            #expect(stored.contains(earlierHint.objectId) && stored.contains(firstAnswer.objectId) && !stored.contains(search.objectId) && !stored.contains(hint.objectId))
        }
    }

    @Test @MainActor
    func interruptedReasoningAndMCPSignInHints() async throws {
        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .user, "Hello")
            let interrupted = ConvTest.append(session, .assistant, reasoning: "abc")
            let answered = ConvTest.append(session, .assistant, "Answer", reasoning: "abc")
            let withoutReasoning = ConvTest.append(session, .assistant)
            session.finalizeInterruptedReasoning()
            #expect(interrupted.reasoningContent == "abc" && interrupted.document == String(localized: "Thinking finished without output any content."))
            #expect(answered.document == "Answer" && withoutReasoning.document.isEmpty)
        }
        try await ConvTest.withSession { _, session in
            @MainActor func hints() -> [String] { session.messages.filter { $0.role == .hint }.map(\.document) }
            await session.noteMCPAuthorizationProblems([MCPError.signInRequired("Alpha"), MCPError.connectionFailed, MCPError.clientIDRequired("Beta"), MCPError.signInRequired("Alpha"), CancellationError()])
            let first = hints()
            #expect(first == [MCPError.signInRequired("Alpha").localizedDescription, MCPError.clientIDRequired("Beta").localizedDescription])
            await session.noteMCPAuthorizationProblems([MCPError.signInRequired("Alpha"), MCPError.clientIDRequired("Beta")])
            #expect(hints() == first)
            await session.noteMCPAuthorizationProblems([MCPError.signInRequired("Alpha"), MCPError.authorizationUnsupported("Gamma")])
            #expect(hints() == first + [MCPError.authorizationUnsupported("Gamma").localizedDescription])
            await session.noteMCPAuthorizationProblems([])
            #expect(hints().count == 3)
            try await ConvTest.withSession { _, second in
                await second.noteMCPAuthorizationProblems([MCPError.signInRequired("Alpha")])
                #expect(second.messages.filter { $0.role == .hint }.count == 1)
            }
        }
    }

    @Test @MainActor
    func previousVersions_captureAccumulateLimitAndRestore() async throws {
        try await ConvTest.withSession { _, session in
            let user = ConvTest.append(session, .user, "Explain gravity.")
            let assistant = ConvTest.append(session, .assistant, "First answer about gravity.", reasoning: "Thinking about Newton and Einstein.", thinkingDuration: 4)
            let originalCreation = assistant.creation
            let fromAssistant = session.capturedPreviousVersionsForRetry(triggeredBy: assistant.objectId, nearestUserMessage: user)
            let fromUser = session.capturedPreviousVersionsForRetry(triggeredBy: user.objectId, nearestUserMessage: user)
            #expect(fromAssistant.count == 1 && fromAssistant.first?.document == "First answer about gravity.")
            #expect(fromAssistant.first?.reasoningContent == "Thinking about Newton and Einstein." && fromAssistant.first?.thinkingDuration == 4)
            #expect(abs((fromAssistant.first?.createdAt.timeIntervalSince1970 ?? 0) - originalCreation.timeIntervalSince1970) < 0.01)
            #expect(fromUser.count == 1 && fromUser.first?.document == "First answer about gravity.")
            for ignored in ["   \n  ", "Thinking finished without output any content."] {
                assistant.update(\.document, to: ignored)
                #expect(session.capturedPreviousVersionsForRetry(triggeredBy: assistant.objectId, nearestUserMessage: user).isEmpty)
            }
        }
        try await ConvTest.withSession { _, session in
            let u1 = ConvTest.append(session, .user, "Draft a tagline.")
            let r1 = ConvTest.append(session, .assistant, "Version 1")
            let carried1 = session.capturedPreviousVersionsForRetry(triggeredBy: r1.objectId, nearestUserMessage: u1)
            #expect(carried1.map(\.document) == ["Version 1"])
            let u2 = ConvTest.append(session, .user, "Draft a tagline.")
            let r2 = ConvTest.append(session, .assistant, "Version 2")
            session.attachCarriedPreviousVersions(carried1, afterUserMessageID: u2.objectId)
            #expect(session.previousVersions(of: r2).map(\.document) == ["Version 1"])
            let carried2 = session.capturedPreviousVersionsForRetry(triggeredBy: r2.objectId, nearestUserMessage: u2)
            #expect(carried2.map(\.document) == ["Version 2", "Version 1"])
            let u3 = ConvTest.append(session, .user, "Draft a tagline.")
            let r3 = ConvTest.append(session, .assistant, "Version 3")
            session.attachCarriedPreviousVersions(carried2, afterUserMessageID: u3.objectId)
            #expect(session.previousVersions(of: r3).map(\.document) == ["Version 2", "Version 1"])

            let capped = AssistantReplyVersion.normalized((1 ... 15).map { AssistantReplyVersion(document: "Reply \($0)") })
            #expect(capped.count == AssistantReplyVersion.maxCount && capped.first?.document == "Reply 1" && capped.last?.document == "Reply \(AssistantReplyVersion.maxCount)")
            let oversized = (1 ... 5).map { AssistantReplyVersion(document: "V\($0)-" + String(repeating: "a", count: 1200)) }
            let byteCapped = AssistantReplyVersion.normalized(oversized, maxCount: 10, maxEncodedBytes: 3000)
            #expect(byteCapped.count < oversized.count && byteCapped.first?.document.hasPrefix("V1-") == true && AssistantReplyVersion.encodedByteCount(of: byteCapped) <= 3000)
        }
        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .user, "Pick a color.")
            let assistant = ConvTest.append(session, .assistant, "Current blue answer", reasoning: "Blue reasoning", thinkingDuration: 3)
            let originalCreation = assistant.creation
            let olderDate = originalCreation.addingTimeInterval(-120)
            session.encodePreviousVersions([AssistantReplyVersion(id: "older-v1", document: "Older green answer", reasoningContent: "Green reasoning", thinkingDuration: 7, createdAt: olderDate)], on: assistant)
            session.restorePreviousVersion(id: "older-v1", for: assistant.objectId)
            try await ConvTest.waitUntil { assistant.document == "Older green answer" }
            #expect(assistant.document == "Older green answer" && assistant.reasoningContent == "Green reasoning" && assistant.thinkingDuration == 7)
            #expect(assistant.creation == originalCreation && abs(session.currentVersionCreatedAt(of: assistant).timeIntervalSince1970 - olderDate.timeIntervalSince1970) < 0.01)
            let history = session.previousVersions(of: assistant)
            #expect(history.count == 1 && history.first?.document == "Current blue answer" && history.first?.reasoningContent == "Blue reasoning" && history.first?.thinkingDuration == 3)
        }
    }

    @Test @MainActor
    func previousVersions_excludedFromModelContextAndShownInListFooterAfterStreaming() async throws {
        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .user, "Hello")
            let assistant = ConvTest.append(session, .assistant, "VISIBLE_CURRENT_ANSWER", reasoning: "VISIBLE_CURRENT_REASONING")
            session.encodePreviousVersions([
                AssistantReplyVersion(document: "SECRET_OLD_VERSION_CONTENT", reasoningContent: "SECRET_OLD_VERSION_REASONING"),
                AssistantReplyVersion(document: "Older reply 2"),
            ], on: assistant)

            let requestMessages = await ConvTest.replay(session)
            let assistantMessages = requestMessages.compactMap { message -> (String?, String?)? in
                guard case let .assistant(content, _, reasoning) = message else { return nil }
                if case let .text(text) = content { return (text, reasoning) }
                return (nil, reasoning)
            }
            #expect(assistantMessages.count == 1 && assistantMessages.first?.0 == "VISIBLE_CURRENT_ANSWER" && assistantMessages.first?.1 == "VISIBLE_CURRENT_REASONING")
            let serialized = String(describing: requestMessages)
            #expect(!serialized.contains("SECRET_OLD_VERSION_CONTENT") && !serialized.contains("SECRET_OLD_VERSION_REASONING"))

            let list = MessageListView()
            list.session = session
            @MainActor
            func lastAIRep(isExecuting: Bool) -> MessageListView.MessageRepresentation? {
                for entry in list.entries(from: session.messages, isExecuting: isExecuting).reversed() {
                    if case let .aiContent(_, rep, _) = entry { return rep }
                }
                return nil
            }
            let streamingRep = try #require(lastAIRep(isExecuting: true))
            let finishedRep = try #require(lastAIRep(isExecuting: false))
            #expect(streamingRep.isStreaming && streamingRep.previousVersionCount == 2 && !finishedRep.isStreaming && finishedRep.previousVersionCount == 2)

            let font = UIFont.preferredFont(forTextStyle: .body)
            #expect(AiMessageView.previousVersionsFooterHeight(count: 2, isStreaming: true, font: font) == 0)
            #expect(AiMessageView.previousVersionsFooterHeight(count: 0, isStreaming: false, font: font) == 0)
            #expect(AiMessageView.previousVersionsFooterHeight(count: 2, isStreaming: false, font: font) > 0)
        }
    }

    @MainActor @discardableResult
    private func appendSpaced(_ session: ConversationSession, _ role: Message.Role, _ text: String = "") async throws -> Message {
        let message = ConvTest.append(session, role, text)
        try await Task.sleep(for: .milliseconds(5))
        return message
    }
}

private final class SessionHolder: @unchecked Sendable {
    var session: ConversationSession?
    var cancellable: AnyCancellable?
}
