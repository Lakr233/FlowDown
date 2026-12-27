@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing
import UIKit

/// Commit 9's fixes of the review of commit 8 (Ato): the base system prompt kept when every message is deleted (H1), a
/// conversation file removed at launch only when its conversation was deleted on purpose (H2), Rewrite changing its row
/// on the main thread (M1), the low items L1, L2, L4, L5 and L6, and the simulator retest's S1 (deleting versions down
/// to one after choosing another). On the 6.0 path with the development switch on unless a test says otherwise; where
/// today's path is compared, it runs with the switch off.
@Suite(.serialized, .globalAppState)
struct FDConvReviewEightTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias P = FDConvPromptCacheTests
    typealias St = FDConvStreamingTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness

    // MARK: H1: The Base System Prompt

    /// The user's additional prompt, written after the default one in the conversation's base prompt.
    static let additionalPrompt = "Answer as a lighthouse keeper would. \(UUID().uuidString.prefix(8))"

    @MainActor
    static func withAdditionalPrompt(_ body: () async throws -> Void) async throws {
        let manager = ModelManager.shared
        let original = manager.additionalPrompt
        manager.additionalPrompt = additionalPrompt
        defer { manager.additionalPrompt = original }
        try await body()
    }

    /// Writes the conversation's base prompt as `ConversationManager.createNewConversation` does, and returns it.
    @MainActor
    static func writeBasePrompt(_ session: ConversationSession) throws -> String {
        session.prepareSystemPrompt()
        let prompt = try #require(session.messages.first { $0.role == .system }?.document)
        #expect(prompt.contains(additionalPrompt))
        return prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The base prompt's records in the file that are not erased (its text holds the additional prompt).
    @MainActor
    static func basePromptRecords(_ h: Harness) -> Int {
        h.store.tree.entries.filter { entry in
            guard !entry.isErased, case let .message(.system(system)) = entry.body else { return false }
            return FDConvDisplayRows.texts(system.content.blocks).contains(additionalPrompt)
        }.count
    }

    /// Deletes the rows of messages and replies one by one, the last first, as the message menu's Delete does.
    @MainActor
    static func deleteFromTheBottom(_ h: Harness) async throws {
        for row in h.session.messages.reversed() where row.role == .user || row.role == .assistant {
            h.session.delete(messageIdentifier: row.objectId)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == row.objectId } }
            try await A.waitIdle(h)
        }
        #expect(!h.rows.contains { $0.hasPrefix("user") || $0.hasPrefix("assistant") }, "\(h.rows)")
    }

    /// Ato's H1: deleting the reply, then the message, of a conversation's only turn erased the base prompt above them
    /// (`recordsLeftBehind` took every system record with nothing below it), and every later request went out without
    /// it. The base prompt stays, and the next request carries it; the system record the turn wrote for itself (Dynamic
    /// System Info's sections) still goes with it (commit 7 retest, A1). The same for a conversation deleted from the
    /// bottom up, and after a reopen.
    @Test @MainActor
    func `deleting every message keeps the base system prompt, and the next request carries it`() async throws {
        try await Self.withAdditionalPrompt {
            try await S.run(dynamicInfo: true, script: Script([])) { h in
                let prompt = try Self.writeBasePrompt(h.session)
                try await h.sendAndWait("Hello.")
                #expect(P.systemText(try #require(h.script.bodies.last)).contains(prompt))
                #expect(FDConvRetestTests.systemRecords(h.store.tree) == 2, "the base prompt and the turn's sections: \(h.records)")

                h.session.delete(messageIdentifier: try A.row(h, "assistant Done.").objectId)
                try await ConvTest.waitUntil { !h.rows.contains("assistant Done.") }
                try await A.waitIdle(h)
                h.session.delete(messageIdentifier: try A.row(h, "user Hello.").objectId)
                try await ConvTest.waitUntil { !h.rows.contains("user Hello.") }
                try await A.waitIdle(h)
                #expect(Self.basePromptRecords(h) == 1, "\(A.liveRecords(h))")
                #expect(FDConvRetestTests.systemRecords(h.store.tree) == 1, "the turn's own system record goes: \(A.liveRecords(h))")
                try await h.sendAndWait("Hello again.")
                #expect(P.systemText(try #require(h.script.bodies.last)).contains(prompt), "the request after the deletes carries the base prompt")

                try await h.sendAndWait("One more.")
                try await Self.deleteFromTheBottom(h)
                #expect(Self.basePromptRecords(h) == 1, "\(A.liveRecords(h))")
                try await h.sendAndWait("After deleting it all.")
                #expect(P.systemText(try #require(h.script.bodies.last)).contains(prompt))

                await h.reopen()
                try await Self.deleteFromTheBottom(h)
                await h.reopen()
                #expect(Self.basePromptRecords(h) == 1, "\(A.liveRecords(h))")
                try await h.sendAndWait("After a reopen.")
                #expect(P.systemText(try #require(h.script.bodies.last)).contains(prompt))
                #expect(h.rows.filter { $0.hasPrefix("user") || $0.hasPrefix("assistant") } == ["user After a reopen.", "assistant Done."], "\(h.rows)")
            }
        }
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: M1: Rewrite On The Main Thread

    /// Ato's M1: Rewrite changed the row it streams into from the task it runs in, while the main thread copied the rows
    /// for the list (the crash of commit 7's A2). On the 6.0 path each chunk now changes the row on the main thread: while
    /// the main thread is busy the row stays as it was, and the main thread and the message list read the rows as the
    /// rest streams in (under Thread Sanitizer, a change from another thread is reported).
    @Test @MainActor
    func `rewrite changes the row it streams into on the main thread only`() async throws {
        try await S.run(script: Script([.stream(Script.text("Original reply."))])) { h in
            try await h.sendAndWait("Hello.")
            let list = MessageListView()
            list.session = h.session
            let reply = try A.row(h, "assistant Original reply.")
            let words = (0 ..< 1500).map { "word\($0) " }
            let (stream, continuation) = AsyncThrowingStream<ChatResponseChunk, Error>.makeStream()
            for word in words { continuation.yield(.text(word)) }
            continuation.finish()
            let session = h.session
            let done = St.Latch()
            let rewriting = Task.detached {
                defer { done.set() }
                return try await RewriteAction.show(stream, in: reply, of: session)
            }
            Thread.sleep(forTimeInterval: 0.5)
            #expect(reply.document == "Original reply.", "the row changed while the main thread was busy")
            var reads = 0
            while !done.value {
                for row in h.session.messages { reads += row.document.count }
                await Task.yield()
            }
            let rewritten = try await rewriting.value
            #expect(reads > 0)
            #expect(rewritten == words.joined() && reply.document == rewritten)
            try await Task.sleep(for: .milliseconds(200))
            withExtendedLifetime(list) {}
        }
    }

    // MARK: L1: Redo With Other Attachments

    /// Ato's L1: the prompt cache snapshot of the 6.0 path counted the attachments of the message it sends as history
    /// (they go before its text), so Redo (Edit) of the last message with other attachments wrote a hint today's path
    /// does not. Both paths: no hint, and the request sends the new attachment.
    @Test @MainActor
    func `redo of the last message with other attachments adds no hint, as on today's path`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            try await h.sendAndWait("Look at this.", attachments: [ConvTest.imageAttachment()])
            let message = try A.row(h, "user Look at this.")
            h.session.noteResending(message.objectId)
            h.session.deleteCurrentAndAfter(messageIdentifier: message.objectId)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == message.objectId } }
            try await h.sendAndWait("Look at this.", attachments: [ConvTest.textAttachment()])
            #expect(P.hints(h).isEmpty, "\(h.rows)")
            let body = String(decoding: try #require(h.script.bodies.last), as: UTF8.self)
            #expect(body.contains("notes") && !body.contains("data:image"), "the new attachment goes, the old one not")
            try await h.sendAndWait("Thanks.")
            #expect(P.hints(h).isEmpty, "\(h.rows)")
        }
    }

    /// The turn starts at its first user message, its attachments' included, whatever kwwk's `convertToLlm` merged or
    /// added before it.
    @Test
    func `the turn starts at the first of its user messages`() {
        let user = { (text: String) in KWWKAI.Message.user(KWWKAI.UserMessage(text: text)) }
        let messages = [user("Earlier."), user("Attachment one."), user("Attachment two."), user("Question.")]
        #expect(KWWKPromptCache.turnUserMessages(messages, historyCount: 1) == 3)
        #expect(KWWKPromptCache.turnStart(messages, turnUserMessages: 3) == 1)
        #expect(KWWKPromptCache.turnStart(messages, turnUserMessages: 1) == 3)
        #expect(KWWKPromptCache.turnStart(messages, turnUserMessages: 0) == messages.count)
    }

    // MARK: L2: A Crash Between The Draft And The Background Record

    /// Ato's L2: going to the background mid-reply wrote the stopped record, then the draft naming it; a crash in between
    /// left a draft naming the record before (or none), and the next open added the reply beside the one written. The
    /// draft now names the record about to be written, and the one it replaces, first. The app stops right after that
    /// draft, the first time it goes to the background (nothing written for the reply yet) or the second (the first
    /// record in the file): the next open keeps the reply once, with no second version.
    @Test(arguments: [1, 2]) @MainActor
    func `a crash between the draft and the background record keeps the reply once`(background: Int) async throws {
        try await St.withDraftOnEveryUpdate {
            try await S.run(script: Script([.stream(Script.text("Hi.")), .held(St.partial, then: St.rest)])) { h in
                try await h.sendAndWait("Hello.")
                let finished = h.send("Tell me more.")
                try await St.waitForPartial(h)
                let manager = FileManager.default
                let package = h.store.packageURL
                let crashed = manager.temporaryDirectory.appendingPathComponent("crashed-\(UUID().uuidString)", isDirectory: true)
                // The draft is kept beside the folder of conversations (`Local/ReplyDrafts`), not in the package.
                let draftURL = h.store.replyDraftURL
                let crashedDraft = manager.temporaryDirectory.appendingPathComponent("crashed-draft-\(UUID().uuidString).json", isDirectory: false)
                defer {
                    FDConvSession.afterBackgroundDraft = nil
                    try? manager.removeItem(at: crashed)
                    try? manager.removeItem(at: crashedDraft)
                }
                if background == 2 { S.goToBackgroundAndBack() }
                FDConvSession.afterBackgroundDraft = {
                    try? manager.copyItem(at: package, to: crashed)
                    try? manager.copyItem(at: draftURL, to: crashedDraft)
                }
                S.goToBackgroundAndBack()
                FDConvSession.afterBackgroundDraft = nil
                // The copy is made on the conversation's queue, between the draft and the record (step 3, commit 3.5).
                try await h.settle()
                try #require(manager.fileExists(atPath: crashed.path))
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }

                var draft = try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: crashedDraft))
                let crashedTree = try ConversationTree(data: Data(contentsOf: ConversationPackage.jsonlURL(package: crashed)))
                let named = try #require(draft.interruptedId)
                #expect(crashedTree.entry(id: named) == nil, "the record the draft names is not written yet")
                #expect((draft.previousInterruptedId != nil) == (background == 2))
                draft.launchId = "a-process-that-crashed"
                try JSONEncoder().encode(draft).write(to: draftURL)
                try manager.removeItem(at: package)
                try manager.copyItem(at: crashed, to: package)

                let expected = ["user Hello.", "assistant Hi.", "user Tell me more.", "assistant Partial"]
                await h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
                let replies = h.store.tree.entries.filter { !$0.isErased && S.reply($0) != nil }.map(S.describe)
                #expect(replies == ["assistant stop Hi.", "assistant aborted thinking[Let me think.] Partial"], "the reply is kept once: \(replies)")
                #expect(try A.versions(h, "assistant Partial").isEmpty)
                #expect(!manager.fileExists(atPath: h.store.replyDraftURL.path))
                await h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
            }
        }
    }

    // MARK: L5: Attachments Added At Once

    /// Ato's L5: attachment updates on `ConversationSession` are made in place under `attachmentsLock`:
    /// added from many threads at once, every one stays.
    @Test @MainActor
    func `attachments added from many threads at once all stay`() async throws {
        let session = ConversationSession.makeInMemoryForTesting()
        let message = ConvTest.append(session, .user, "Hello.")
        let objects = (0 ..< 64).map { _ in ConvTest.textAttachment() }
        try await ConvTest.runOffMain {
            DispatchQueue.concurrentPerform(iterations: objects.count) { index in session.addAttachments([objects[index]], to: message) }
        }
        let attachments = session.attachments(for: message.objectId)
        #expect(attachments.count == objects.count)
        #expect(Set(attachments.map(\.objectId)).count == objects.count)
    }

    // MARK: L6

    /// `KWWKContextPolicy.estimateTokens` with `.systemMessages` (Apple Intelligence, Private Cloud Compute) counts
    /// the request sent to those models: each user message without the context it was written with, and the last one's
    /// context in a system message of its own. With `.finalUserMessage`, messages are counted as they are.
    @Test
    func `context token estimation matches the shaped request for each placement`() async throws {
        let context = ConversationSystemPromptBuilder.contextSectionOpening + "\n" + String(repeating: "Current time is late afternoon. ", count: 30)
            + "\n" + ConversationSystemPromptBuilder.contextSectionClosing + "\n\n"
        let blocks = String(context.dropFirst(ConversationSystemPromptBuilder.contextSectionOpening.count + 1).prefix { $0 != "\n" })
        let messages = [KWWKAI.Message.user(KWWKAI.UserMessage(text: context + "Earlier question.")), .user(KWWKAI.UserMessage(text: context + "Question."))]
        let parts = ["You are a helpful assistant."]
        let result = try await ConvTest.runOffMain {
            let systemEstimate = KWWKContextPolicy.estimateTokens(messages: messages, systemParts: parts, tools: [], placement: .systemMessages, preservesThinking: false)
            let userEstimate = KWWKContextPolicy.estimateTokens(messages: messages, systemParts: parts, tools: [], placement: .finalUserMessage, preservesThinking: false)
            let todaySystem: [ChatRequestBody.Message] = [
                .system(content: .text(parts[0])), .system(content: .text(blocks)), .user(content: .text("Earlier question.")), .user(content: .text("Question.")),
            ]
            let todayUser: [ChatRequestBody.Message] = [
                .system(content: .text(parts[0])), .user(content: .text(context + "Earlier question.")), .user(content: .text(context + "Question.")),
            ]
            let expectedSystem = ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: todaySystem, tools: [], includingReasoning: false)
            let expectedUser = ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: todayUser, tools: [], includingReasoning: false)
            return (systemEstimate, expectedSystem, userEstimate, expectedUser)
        }
        #expect(result.0 == result.1)
        #expect(result.2 == result.3)
        #expect(result.0 < result.2, "deduplicating context across user turns reduces system-placement tokens")
    }

    /// A first open that fails removes the package folder it made, and the month and day folders made for it when
    /// nothing else is in them; another package made there meanwhile stays, as does the root.
    @Test
    func `a failed first open leaves no empty month or day folder`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-made-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let creation = Date(timeIntervalSince1970: 1_790_000_000)
        let package = FDConvStore.packageURL(conversationId: "first", creation: creation, root: root)
        let day = package.deletingLastPathComponent()
        let month = day.deletingLastPathComponent()

        var made = FDConvStore.MadeFolders(root: root)
        made.making(package)
        #expect(made.packages == [package] && made.parents.map(\.lastPathComponent) == [day.lastPathComponent, month.lastPathComponent])
        try FileManager.default.createDirectory(at: package.appendingPathComponent("attachments"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: ConversationPackage.jsonlURL(package: package))
        made.remove()
        #expect(!Self.exists(month) && Self.exists(root))

        var again = FDConvStore.MadeFolders(root: root)
        again.making(package)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let other = day.appendingPathComponent("00-00-00-other.fdconv", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        again.remove()
        #expect(!Self.exists(package) && Self.exists(other), "another package made there meanwhile stays")

        var existing = FDConvStore.MadeFolders(root: root)
        existing.making(other)
        #expect(existing.packages.isEmpty && existing.parents.isEmpty, "a folder that was there is not made")
    }

    /// `isSnapshot` detects changes to row fields such as document content and metadata.
    @Test
    func `a copy whose document or metadata changed is not a snapshot of the row`() {
        let row = FDConvDisplayRows.makeRow(id: "row", conversationId: "conversation", role: .assistant, creation: Date(timeIntervalSince1970: 0))
        row.document = "one"
        row.metadata = Data(#"{"k":"a"}"#.utf8)
        let copy = FDConvDisplayRows.snapshot(of: row)
        #expect(FDConvDisplayRows.isSnapshot(copy, of: row))
        row.document = "two"
        #expect(row.document.count == copy.document.count)
        #expect(!FDConvDisplayRows.isSnapshot(copy, of: row))
        row.document = "one"
        #expect(FDConvDisplayRows.isSnapshot(copy, of: row))
        row.metadata = Data(#"{"k":"b"}"#.utf8)
        #expect(!FDConvDisplayRows.isSnapshot(copy, of: row))
    }

    // MARK: S1: Deleting Versions Down To One After Choosing Another

    /// The records still live below `id` that are selects.
    @MainActor
    static func liveSelects(below id: String, _ h: Harness) -> [String] {
        h.store.tree.entries.filter { entry in
            FDConvStore.isSelect(entry) && !entry.isErased && entry.id != id && h.store.tree.path(to: entry.id).contains { $0.id == id }
        }.map(\.id)
    }

    /// The closest message of the user or reply above a record.
    @MainActor
    static func messageAbove(_ id: String, _ h: Harness) -> String? {
        h.store.tree.path(to: id).dropLast().last { entry in
            guard !entry.isErased else { return false }
            switch entry.body {
            case .message(.user), .message(.assistant): return true
            default: return false
            }
        }?.id
    }

    /// The simulator retest of commit 8 (S1), step by step: a reply A, retried as B, C and D; D deleted (C shows, A and
    /// B its versions); A chosen with "Use This Version", then deleted (C shows, B its version); then C deleted. B, the
    /// one left, shows without a switcher, in the session and after a reopen, and the next message goes on below B's
    /// reply: its turn has no switcher and B is no version of its reply. Choosing A wrote a select under A, and A's
    /// delete one under the select that had opened C (the active leaf was that select), so C's delete takes the whole
    /// chain of selects below C. With and without Dynamic System Info (with it, each retry writes a system record of its
    /// own, which goes with its reply; the base prompt stays, H1).
    @Test(arguments: [true, false]) @MainActor
    func `deleting versions down to one after choosing another shows the last one, and the next message goes below it`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .stream(Script.text("B.")), .stream(Script.text("C.")), .stream(Script.text("D.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            @MainActor func replies() -> [String] { h.rows.filter { $0.hasPrefix("assistant") } }
            @MainActor func conversation() -> [String] { h.rows.filter { $0.hasPrefix("user") || $0.hasPrefix("assistant") } }
            try await h.sendAndWait("Name a fruit.")
            for previous in ["A.", "B.", "C."] {
                h.session.retry(byClearAfter: try A.row(h, "assistant \(previous)").objectId)
                try await A.waitIdle(h)
            }
            #expect(replies() == ["assistant D."], "\(h.rows)")
            #expect(try A.versions(h, "assistant D.").sorted() == ["A.", "B.", "C."])

            h.session.delete(messageIdentifier: try A.row(h, "assistant D.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant D.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant C."], "\(h.rows)")
            #expect(try A.versions(h, "assistant C.").sorted() == ["A.", "B."])

            let shownC = try A.row(h, "assistant C.")
            let versionA = try #require(h.session.previousVersions(of: shownC).first { $0.document == "A." })
            h.session.restorePreviousVersion(id: versionA.id, for: shownC.objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant A.") }
            #expect(replies() == ["assistant A."], "\(h.rows)")
            #expect(try A.versions(h, "assistant A.").sorted() == ["B.", "C."])

            h.session.delete(messageIdentifier: try A.row(h, "assistant A.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant A.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant C."], "\(h.rows)")
            #expect(try A.versions(h, "assistant C.") == ["B."])

            let c = try A.row(h, "assistant C.").objectId
            h.session.delete(messageIdentifier: c)
            try await ConvTest.waitUntil { !h.rows.contains("assistant C.") }
            try await A.waitIdle(h)
            #expect(conversation() == ["user Name a fruit.", "assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.").isEmpty)
            #expect(Self.liveSelects(below: c, h).isEmpty, "no select is left below the deleted reply: \(S.records(h.store.tree))")
            let b = try A.row(h, "assistant B.").objectId
            #expect(h.store.tree.activePath.contains { $0.id == b })

            await h.reopen()
            #expect(conversation() == ["user Name a fruit.", "assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.").isEmpty)
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("And another.")
            #expect(conversation() == ["user Name a fruit.", "assistant B.", "user And another.", "assistant Next."], "\(h.rows)")
            let next = try A.row(h, "user And another.").objectId
            #expect(Self.messageAbove(next, h) == b, "the new message goes on below B's reply: \(S.records(h.store.tree))")
            #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty }, "no switcher: \(h.rows)")
            let body = try #require(h.script.bodies.last)
            let users = A.userTexts(body)
            #expect(users.count == 2 && users.first?.contains("Name a fruit.") == true && users.last?.contains("And another.") == true, "\(users)")
            #expect(FDConvCoverageTests.assistantTexts(body) == ["B."], "\(FDConvCoverageTests.assistantTexts(body))")
            await h.reopen()
            #expect(conversation() == ["user Name a fruit.", "assistant B.", "user And another.", "assistant Next."], "\(h.rows)")
            #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty }, "no switcher: \(h.rows)")
        }
    }
}
