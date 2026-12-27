@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// What the PM's simulator retest of commit 7 against DeepSeek found (commit 8 addendum): Compress to New Chat from the
/// menu's background task, deleting the version shown, the overflow decision of both paths for a small context with
/// tools, and a reply cut short by a crash.
@Suite(.serialized, .globalAppState)
struct FDConvRetestTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias Script = FDConvSessionTests.Script

    // MARK: A3: Compress To New Chat

    /// The menu runs Compress to New Chat in a background task. The new conversation, its session (on the 6.0 path its
    /// file) and its rows are made on the main thread, the summary streams into its row there, and it is written once,
    /// whole: on the 6.0 path to the file, with the switch off to the database as today.
    @Test @MainActor
    func `compress from a background task makes the conversation on the main thread and writes the summary once`() async throws {
        final class Box: @unchecked Sendable {
            var continuation: AsyncThrowingStream<ChatResponseChunk, Error>.Continuation?
            var created: Conversation.ID?
            var createdOnMain: Bool?
            var outcome: Result<Conversation.ID, Error>?
        }
        let box = Box()
        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { box.continuation = $0 })
        })
        let guide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = guide }
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let source = h.conversation.id
            let model = h.modelID
            /// Compresses as the menu does, from a detached task, and streams `summary` into the new conversation.
            @MainActor func compress(_ summary: [String]) async throws -> (id: Conversation.ID, session: ConversationSession) {
                box.continuation = nil
                box.created = nil
                box.outcome = nil
                Task.detached {
                    ConversationManager.shared.compressConversation(identifier: source, model: model, onConversationCreated: { id in
                        box.createdOnMain = Thread.isMainThread
                        box.created = id
                    }, completion: { box.outcome = $0 })
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { box.created != nil && box.continuation != nil }
                let id = try #require(box.created)
                let session = try #require(ConversationSessionManager.shared.cachedSession(for: id))
                for part in summary {
                    box.continuation?.yield(.text(part))
                    try await Task.sleep(for: .milliseconds(20))
                }
                box.continuation?.finish()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { box.outcome != nil }
                #expect((try? box.outcome?.get()) == id)
                #expect(box.createdOnMain == true)
                return (id, session)
            }

            try await ConvTest.withChatService(spy) {
                let file = try await compress(["Summary", " of the chat."])
                defer { ConversationManager.shared.deleteConversation(identifier: file.id) }
                let store = try #require(file.session.engine?.store)
                #expect(S.records(store.tree).filter { $0.hasPrefix("assistant") } == ["assistant stop Summary of the chat."], "\(S.records(store.tree))")
                #expect(S.records(store.tree).contains { $0.hasPrefix("hint ") })
                #expect(legacyDB.listMessages(within: file.id).isEmpty)
            }
        }
    }

    // MARK: A1: Deleting The Version Shown

    /// The system records of the active branch's file that are not erased.
    static func systemRecords(_ tree: ConversationTree) -> Int {
        tree.entries.filter { entry in
            guard !entry.isErased, case .message(.system(_)) = entry.body else { return false }
            return true
        }.count
    }

    /// Three versions of a reply with Dynamic System Info on: each retry writes a system record of its own under the
    /// message (the branch up to the message records no sections), and its reply below it. Deleting the version shown
    /// opens the newest remaining one with the switcher (2 versions), in the session and from the file after a reopen;
    /// deleting down to one leaves no switcher; the next turn's request is valid.
    @Test @MainActor
    func `deleting the version shown opens a remaining one, with the switcher, also after a reopen`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: true, script: script) { h in
            try await h.sendAndWait("Hello.")
            h.session.retry(byClearAfter: try A.row(h, "assistant First.").objectId)
            try await A.waitIdle(h)
            h.session.retry(byClearAfter: try A.row(h, "assistant Second.").objectId)
            try await A.waitIdle(h)
            #expect(try A.versions(h, "assistant Third.").sorted() == ["First.", "Second."])
            #expect(Self.systemRecords(h.store.tree) == 3, "each retry wrote a system record: \(S.records(h.store.tree))")

            @MainActor func replies() -> [String] { h.rows.filter { $0.hasPrefix("assistant") } }
            h.session.delete(messageIdentifier: try A.row(h, "assistant Third.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant Third.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.") == ["First."])
            #expect(Self.systemRecords(h.store.tree) == 2, "the deleted version's system record goes with it: \(S.records(h.store.tree))")
            await h.reopen()
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.") == ["First."])
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            // The other version chosen, then deleted: the one left shows, without a switcher.
            let first = try #require(h.session.previousVersions(of: try A.row(h, "assistant Second.")).first)
            h.session.restorePreviousVersion(id: first.id, for: try A.row(h, "assistant Second.").objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant First.") }
            h.session.delete(messageIdentifier: try A.row(h, "assistant First.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant First.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.").isEmpty)
            await h.reopen()
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.").isEmpty)
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("Go on.")
            let body = try #require(h.script.bodies.last)
            #expect(FDConvReviewTests.wireProblems(body).isEmpty, "\(FDConvReviewTests.wireProblems(body))")
            #expect(A.userTexts(body).count == 2 && FDConvCoverageTests.assistantTexts(body) == ["Second."], "\(FDConvCoverageTests.assistantTexts(body))")
        }
    }

    // MARK: A4: Overflow Behavior on a 4k Context

    typealias P = FDConvPromptCacheTests

    /// What the 6.0 path did with the last message of a conversation on a 4k model with tools.
    struct Outcome: Equatable, CustomStringConvertible {
        /// The last message's request went out.
        var sent = false
        /// The error its turn ended with.
        var error: String?
        /// The hints written in the conversation.
        var hints: [String] = []
        var compactions: [String] = []
        /// Its request left out the raw earlier first message (replaced by a compaction summary).
        var leftOutFirst = false
        /// Its request held the attached file.
        var sentFile = false
        var description: String { "sent \(sent), error \(error ?? "none"), hints \(hints), compactions \(compactions), left out the first \(leftOutFirst), file \(sentFile)" }
    }

    static let fileText = "Quarterly report."

    /// One tool set for every request of these tests.
    static let toolSet = ModelToolSet(tools: PromptCacheTools.all)

    /// A text file of `words` words.
    static func file(words: Int) -> RichEditorView.Object.Attachment {
        RichEditorView.Object.Attachment(
            type: .text, name: "report.txt", previewImage: .init(), imageRepresentation: .init(),
            textRepresentation: fileText + "\n" + String(repeating: "word ", count: words), storageSuffix: UUID().uuidString,
        )
    }

    /// "Fill" and `words` more words: each " word" is one token of the estimate.
    static func fill(_ words: Int) -> String { "Fill" + String(repeating: " word", count: words) }

    static func outcome(_ wire: Data?, earlier: [String], error: String?, hints: [String], compactions: [String]) -> Outcome {
        let texts = wire.map(A.userTexts) ?? []
        return Outcome(
            sent: wire != nil, error: error, hints: hints, compactions: compactions,
            leftOutFirst: wire != nil && !earlier.isEmpty && !texts.contains { $0.contains(earlier[0]) },
            sentFile: texts.contains { $0.contains(fileText) },
        )
    }

    /// The 6.0 path on a 4k model.
    @MainActor
    static func onFile(_ earlier: [String], _ last: String, attachments: [RichEditorView.Object.Attachment] = [], tools: Bool = true) async throws -> Outcome {
        var result = Outcome()
        let script = Script(
            earlier.map { Script.Reply.stream(Script.text("Answer to \($0)")) } + [.stream(Script.text("OK"))],
            defaultCompactionReply: .stream(Script.text("Summary of earlier turns.")),
        )
        try await S.run(tools: PromptCacheTools.all, capabilities: [.tool], context: .short_4k, script: script) { h in
            ModelToolsManager.shared.toolSetProvider = { Self.toolSet }
            for text in earlier { try await h.sendAndWait(text, tools: tools) }
            let beforeLive = P.liveBodies(h).count
            try await h.sendAndWait(last, attachments: attachments, tools: tools)
            let live = P.liveBodies(h)
            let wire = live.count > beforeLive ? live.last : nil
            let row = h.session.messages.last { $0.role == .assistant }
            let error = row.flatMap { ReplyErrorDocument.description(in: $0.document) }
            result = Self.outcome(wire, earlier: earlier, error: error, hints: P.hints(h), compactions: P.compactions(h))
        }
        return result
    }

    /// A first message that fits within the 4k context is sent; one over the 4k limit fails directly with the overflow error.
    @Test @MainActor
    func `a first message within 4k context is sent and an oversized first message fails`() async throws {
        let error = KWWKContextPolicy.overflowErrorMessage
        #expect(try await Self.onFile([], Self.fill(500), tools: false) == Outcome(sent: true))
        #expect(try await Self.onFile([], Self.fill(4500), tools: false) == Outcome(error: error))
        #expect(try await Self.onFile([], Self.fill(500), tools: true) == Outcome(sent: true))
        #expect(try await Self.onFile([], Self.fill(4000), tools: true) == Outcome(error: error))
    }

    /// A second message that fits under 80% keeps the earlier turn; one crossing 80% auto-compacts the earlier turn cleanly.
    @Test @MainActor
    func `a second message on a 4k context auto-compacts earlier turns when crossing the threshold`() async throws {
        let earlier = [P.long("Earlier question.", words: 300)]
        let compacted = Outcome(sent: true, hints: [], compactions: [KWWKContextPolicy.compactedHintText], leftOutFirst: true)
        #expect(try await Self.onFile(earlier, Self.fill(200), tools: false) == Outcome(sent: true))
        #expect(try await Self.onFile(earlier, Self.fill(3600), tools: false) == compacted)
        #expect(try await Self.onFile(earlier, Self.fill(200), tools: true) == Outcome(sent: true))
        #expect(try await Self.onFile(earlier, Self.fill(3200), tools: true) == compacted)
    }

    /// A file attached to the message is part of its turn, never an earlier message compaction may drop:
    /// a first message with a file over the context fails directly; a later one keeps the file and compacts the earlier turn.
    @Test @MainActor
    func `a large file in the current turn counts as the turn`() async throws {
        let error = KWWKContextPolicy.overflowErrorMessage
        #expect(try await Self.onFile([], "Summarize the attached file.", attachments: [Self.file(words: 5000)]) == Outcome(error: error))

        let earlier = [P.long("Topic A")]
        let later = try await Self.onFile(earlier, "Summarize the attached file.", attachments: [Self.file(words: 2500)])
        #expect(later == Outcome(sent: true, hints: [], compactions: [KWWKContextPolicy.compactedHintText], leftOutFirst: true, sentFile: true), "\(later)")
    }
}
