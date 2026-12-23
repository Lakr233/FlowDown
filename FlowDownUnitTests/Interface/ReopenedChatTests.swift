@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import OrderedCollections
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

/// An opened chat whose session was closed and made again.
@Suite(.serialized, .globalAppState)
struct ReopenedChatTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Call = FDConvSessionTests.Call
    typealias Streaming = FDConvStreamingTests
    typealias F = DataAreaFixtures

    @MainActor
    static func nextMainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// Waits until the store has written, or given up on, what it was handed, and has read its file again if it had to.
    @MainActor
    static func quiet(_ store: FDConvStore) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(15)) { !store.hasAsyncWritesInFlight }
        for _ in 0 ..< 3 {
            try await DataAreaQueue.conversation(store.conversationId).perform {}
            await nextMainTurn()
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    // MARK: Sessions Closed and Made Again

    // Today: false; the list still holds the closed session.
    @Test @MainActor
    func `an opened chat shows the new session after all sessions were closed`() async throws {
        let conversation = FlowDownTestContext.makeConversation(title: "Audit \(UUID().uuidString.prefix(8))")
        ConversationManager.shared.scanAll()
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        let sessions = ConversationSessionManager.shared
        let controller = UIViewController()
        let chatView = ChatView()
        chatView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.addSubview(chatView)
        chatView.use(conversation: conversation.id)
        let list = try #require(chatView.currentMessageListView)
        let old = try #require(list.session)
        chatView.prepareForReuse()
        chatView.use(conversation: conversation.id)
        #expect(chatView.currentMessageListView?.session === sessions.session(for: conversation.id), "control: left and opened again, without closing the sessions")

        chatView.prepareForReuse()
        sessions.closeAndInvalidateAllSessions()
        chatView.use(conversation: conversation.id)
        let new = sessions.session(for: conversation.id)
        #expect(new !== old, "a new session was made")
        let shown = chatView.currentMessageListView?.session
        FDConv.report("after closing all sessions the list holds the new session: \(shown === new), the closed one: \(shown === old)")
        #expect(shown === new, "the list holds the closed session: \(shown === old)")
        await new.waitUntilOpen()
    }

    static func texts(_ list: MessageListView?) -> [String] {
        (list?.entries ?? []).compactMap { entry in
            switch entry {
            case let .userContent(_, message, _): "user \(message.content)"
            case let .aiContent(_, message, _): "assistant \(message.content)"
            default: nil
            }
        }
    }

    /// A chat opened, left, and opened again (its sessions closed in between, or not), then a message sent in it.
    @MainActor
    static func sendAfterReopening(_ name: String, closesSessions: Bool) async throws {
        try await S.run(script: Script([.stream(Script.text("Hi.")), .stream(Script.text("I am."))])) { h in
            try await h.sendAndWait("Hello.")
            try await withAsyncWindow { _, controller in
                let chatView = ChatView()
                chatView.frame = controller.view.bounds
                controller.view.addSubview(chatView)
                chatView.use(conversation: h.conversation.id)
                try await ConvTest.waitUntil(timeout: .seconds(10)) { texts(chatView.currentMessageListView) == ["user Hello.", "assistant Hi."] }
                chatView.prepareForReuse()
                if closesSessions {
                    ConversationSessionManager.shared.closeAndInvalidateAllSessions()
                    // The new session, with the scripted model.
                    await h.reopen()
                }
                chatView.use(conversation: h.conversation.id)
                try await h.sendAndWait("Are you there?")
                let all = ["user Hello.", "assistant Hi.", "user Are you there?", "assistant I am."]
                #expect(h.rows == all, "sent, answered and saved: \(h.rows)")
                try? await ConvTest.waitUntil(timeout: .seconds(5)) { texts(chatView.currentMessageListView) == all }
                let shown = texts(chatView.currentMessageListView)
                FDConv.report("\(name): saved \(h.rows), on screen \(shown)")
                #expect(shown == all, "on screen: \(shown)")
            }
        }
    }

    // Today: on screen are only "Hello." and "Hi."; the new message and its reply are saved but not shown.
    @Test @MainActor
    func `a message sent in an opened chat after all sessions were closed is shown with its reply`() async throws {
        try await Self.sendAfterReopening("send after closing all sessions", closesSessions: true)
    }

    @Test @MainActor
    func `control: a message sent in a chat left and opened again is shown with its reply`() async throws {
        try await Self.sendAfterReopening("control, send", closesSessions: false)
    }
}
