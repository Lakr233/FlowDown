@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import MarkdownParser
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

                h.reopen()
                try await Self.deleteFromTheBottom(h)
                h.reopen()
                #expect(Self.basePromptRecords(h) == 1, "\(A.liveRecords(h))")
                try await h.sendAndWait("After a reopen.")
                #expect(P.systemText(try #require(h.script.bodies.last)).contains(prompt))
                #expect(h.rows.filter { $0.hasPrefix("user") || $0.hasPrefix("assistant") } == ["user After a reopen.", "assistant Done."], "\(h.rows)")
            }
        }
    }

    /// Today's path, the same steps: its Delete never deletes the system prompt, so the request after deleting the only
    /// turn carries it, as the 6.0 path's now does.
    @Test @MainActor
    func `today's path keeps the base system prompt when every message is deleted`() async throws {
        try await Self.withAdditionalPrompt {
            try await PromptCacheHarness.run(dynamicInfo: true) { h in
                #expect(h.session.engine == nil, "today's path")
                h.session.prepareSystemPrompt()
                let prompt = try #require(h.session.messages.first { $0.role == .system }?.document).trimmingCharacters(in: .whitespacesAndNewlines)
                let first = try await h.send("Hello.", tools: false)
                #expect(P.systemText(try #require(first.last).wire).contains(prompt))
                let roles: [FDConvSession.Row.Role] = [.assistant, .user]
                for role in roles {
                    let row = try #require(h.session.messages.last { $0.role == role })
                    h.session.delete(messageIdentifier: row.objectId)
                    try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == row.objectId } }
                }
                let after = try await h.send("Hello again.", tools: false)
                #expect(P.systemText(try #require(after.last).wire).contains(prompt))
            }
        }
    }

    // MARK: H2: Files Removed Only When Deleted On Purpose

    /// A root and a database of the test's own.
    @MainActor
    static func withRootAndStorage(_ body: (URL, Storage) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-review-eight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("Conversations", isDirectory: true)
        let storage = try Storage.makeForTesting(name: "FDConvReviewEight", databaseDir: directory)
        let originalRoot = FDConvSession.packageRoot
        FDConvSession.packageRoot = { root }
        defer { FDConvSession.packageRoot = originalRoot }
        try await body(root, storage)
    }

    /// An empty database of the test's own: the app's after a sign-out, a restore, or rows purged.
    static func emptyStorage(in directory: URL) throws -> Storage {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try Storage.makeForTesting(name: "FDConvReviewEightEmpty", databaseDir: directory)
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// A conversation's creation time as the database gives it back, as the app reads it to name the package.
    static func creation(of conversation: Conversation) -> Date {
        sdb.conversationWith(identifier: conversation.id)?.creation ?? conversation.creation
    }

    /// Ato's H2: the launch clean-up removed every file whose conversation had no row, and a sign-out of iCloud or an
    /// account switch empties the synced tables (`SyncEngine.deleteLocalData`), so every conversation's file went, with
    /// the messages only it holds. Now a file without a row stays; one whose row is marked deleted (a delete on another
    /// device, Erase All Data) goes, as before.
    @Test @MainActor
    func `signing out keeps every conversation file, and a row marked deleted still loses its file`() async throws {
        try await Self.withRootAndStorage { root, storage in
            let conversations = (0 ..< 3).map { index in storage.conversationMake { $0.update(\.title, to: "Conversation \(index)") } }
            let packages = try conversations.map { try FDConvStore.open(conversationId: $0.id, creation: $0.creation, root: root).packageURL }
            #expect(packages.allSatisfy(Self.exists))

            storage.conversationRemove(conversationWith: conversations[2].id)
            let removed = FDConvSession.removeDeletedPackages(storage: storage)
            #expect(removed.map(\.lastPathComponent) == [packages[2].lastPathComponent], "\(removed)")
            #expect(Self.exists(packages[0]) && Self.exists(packages[1]))

            // Signing out of iCloud or switching accounts.
            try storage.clearLocalData(tables: SyncEngine.syncedTables)
            let rows = try storage.conversationIdentifiersByRemoval()
            #expect(rows.active.isEmpty && rows.removed.isEmpty)
            #expect(FDConvSession.removeDeletedPackages(storage: storage).isEmpty)
            #expect(Self.exists(packages[0]) && Self.exists(packages[1]), "the files of the conversations stay")
            #expect(FDConvStore.conversationId(ofPackage: packages[0]) == conversations[0].id.lowercased())
        }
    }

    /// A delete goes on the list of deletions in progress before it marks the row, and comes off it once the file is gone.
    /// The app killed after the mark (here, a file that cannot be removed) leaves the file listed; the next launch removes
    /// exactly it, even once the database has no row of it (rows deleted long ago are purged, a sign-out empties the
    /// tables): the list says it was deleted on purpose. Another conversation's file, and one without a row, stay.
    @Test @MainActor
    func `a delete stopped after the mark is finished at the next launch, even once the row is gone`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let id = h.conversation.id
            let package = h.store.packageURL
            let root = try FDConvSession.packageRoot()
            let list = FDConvSession.pendingDeletionsURL(root: root)
            let other = sdb.conversationMake { $0.update(\.title, to: "Kept \(UUID().uuidString.prefix(6))") }
            defer { ConversationManager.shared.deleteConversation(identifier: other.id) }
            let kept = try FDConvStore.open(conversationId: other.id, creation: Self.creation(of: other), root: root).packageURL
            let noRow = try FDConvStore.open(conversationId: UUID().uuidString, creation: Date(), root: root).packageURL

            let remove = FDConvSession.removePackage
            defer { FDConvSession.removePackage = remove }
            var listedFirst: Bool?
            FDConvSession.removePackage = { _ in
                listedFirst = FDConvStore.pendingDeletions(in: list).map(\.conversationId) == [id.lowercased()]
                throw CocoaError(.fileWriteUnknown)
            }
            ConversationManager.shared.deleteConversation(identifier: id)
            FDConvSession.removePackage = remove
            #expect(listedFirst == true, "listed before the file was removed")
            #expect(Self.exists(package) && Self.exists(list))
            let pending = FDConvStore.pendingDeletions(in: list)
            #expect(pending == [FDConvStore.PendingDeletion(conversationId: id, package: try #require(FDConvStore.relativePath(ofPackage: package, root: root)))])

            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-empty-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let empty = try Self.emptyStorage(in: directory)
            let removed = FDConvSession.removeDeletedPackages(storage: empty)
            #expect(removed.map(\.lastPathComponent) == [package.lastPathComponent], "\(removed)")
            #expect(!Self.exists(package) && Self.exists(kept) && Self.exists(noRow))
            #expect(!Self.exists(list), "the list is empty, and its file gone")
            #expect(FDConvSession.removeDeletedPackages(storage: empty).isEmpty)
            #expect(FDConvSession.removeDeletedPackages().isEmpty)
            #expect(Self.exists(kept) && Self.exists(noRow))
        }
    }

    /// A delete that goes through leaves nothing listed; a file listed for a conversation that is not deleted (the app
    /// killed before the mark) stays, and comes off the list.
    @Test @MainActor
    func `a listed conversation that is not deleted keeps its file, and a delete leaves nothing listed`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let root = try FDConvSession.packageRoot()
            let list = FDConvSession.pendingDeletionsURL(root: root)
            let package = h.store.packageURL
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            try FDConvStore.addPendingDeletion(.init(conversationId: h.conversation.id, package: path), in: list)
            #expect(FDConvSession.removeDeletedPackages().isEmpty)
            #expect(Self.exists(package) && !Self.exists(list))
            try await h.sendAndWait("Still here.")
            #expect(h.rows.suffix(2) == ["user Still here.", "assistant Done."], "\(h.rows)")

            let other = sdb.conversationMake { $0.update(\.title, to: "Deleted \(UUID().uuidString.prefix(6))") }
            let otherPackage = try FDConvStore.open(conversationId: other.id, creation: Self.creation(of: other), root: root).packageURL
            ConversationManager.shared.deleteConversation(identifier: other.id)
            #expect(!Self.exists(otherPackage) && !Self.exists(list))
            #expect(!(try sdb.conversationActiveIdentifiers().contains(other.id)))
        }
    }

    // MARK: L4: A Row That Cannot Be Marked Deleted

    /// Ato's L4: the mark's failure was ignored and the file removed, so the next open converted the conversation again
    /// from its old rows. Now the delete stops there: the conversation stays, with its file and its session, nothing is
    /// listed, and the next launch keeps it.
    @Test @MainActor
    func `a row that cannot be marked deleted keeps the conversation and its file`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let id = h.conversation.id
            let package = h.store.packageURL
            let list = FDConvSession.pendingDeletionsURL(root: try FDConvSession.packageRoot())
            let mark = FDConvSession.markConversationRemoved
            defer { FDConvSession.markConversationRemoved = mark }
            FDConvSession.markConversationRemoved = { _ in throw CocoaError(.fileWriteUnknown) }
            ConversationManager.shared.deleteConversation(identifier: id)
            FDConvSession.markConversationRemoved = mark

            #expect(Self.exists(package) && !Self.exists(list))
            #expect(try sdb.conversationActiveIdentifiers().contains(id))
            #expect(ConversationManager.shared.conversation(identifier: id) != nil)
            #expect(FDConvSession.removeDeletedPackages().isEmpty && Self.exists(package))
            try await h.sendAndWait("Still here?")
            #expect(h.rows == ["user Hello.", "assistant Done.", "user Still here?", "assistant Done."], "\(h.rows)")
            h.reopen()
            #expect(h.rows == ["user Hello.", "assistant Done.", "user Still here?", "assistant Done."], "\(h.rows)")
            #expect(h.databaseRows.messages == 0)
        }
    }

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
        try await PromptCacheHarness.run { h in
            #expect(h.session.engine == nil, "today's path")
            try await h.send("Hello.")
            try await h.send("Look at this.", attachments: [ConvTest.imageAttachment()])
            let message = try #require(h.session.messages.last { $0.role == .user && $0.document == "Look at this." })
            h.session.noteResending(message.objectId)
            let deleted = ConvTest.Flag()
            h.session.deleteCurrentAndAfter(messageIdentifier: message.objectId) { deleted.value = true }
            try await ConvTest.waitUntil { deleted.value }
            try await h.send("Look at this.", attachments: [ConvTest.textAttachment()])
            #expect(h.hints.isEmpty)
            try await h.send("Thanks.")
            #expect(h.hints.isEmpty)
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
                defer {
                    FDConvSession.afterBackgroundDraft = nil
                    try? manager.removeItem(at: crashed)
                }
                if background == 2 { S.goToBackgroundAndBack() }
                FDConvSession.afterBackgroundDraft = { try? manager.copyItem(at: package, to: crashed) }
                S.goToBackgroundAndBack()
                FDConvSession.afterBackgroundDraft = nil
                try #require(manager.fileExists(atPath: crashed.path))
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }

                let draftURL = crashed.appendingPathComponent(FDConvStore.replyDraftFileName)
                var draft = try JSONDecoder().decode(FDConvStore.ReplyDraft.self, from: Data(contentsOf: draftURL))
                let crashedTree = try ConversationTree(data: Data(contentsOf: ConversationPackage.jsonlURL(package: crashed)))
                let named = try #require(draft.interruptedId)
                #expect(crashedTree.entry(id: named) == nil, "the record the draft names is not written yet")
                #expect((draft.previousInterruptedId != nil) == (background == 2))
                draft.launchId = "a-process-that-crashed"
                try JSONEncoder().encode(draft).write(to: draftURL)
                try manager.removeItem(at: package)
                try manager.copyItem(at: crashed, to: package)

                let expected = ["user Hello.", "assistant Hi.", "user Tell me more.", "assistant Partial"]
                h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
                let replies = h.store.tree.entries.filter { !$0.isErased && S.reply($0) != nil }.map(S.describe)
                #expect(replies == ["assistant stop Hi.", "assistant aborted thinking[Let me think.] Partial"], "the reply is kept once: \(replies)")
                #expect(try A.versions(h, "assistant Partial").isEmpty)
                #expect(!manager.fileExists(atPath: h.store.replyDraftURL.path))
                h.reopen()
                #expect(h.rows == expected, "\(h.rows)")
            }
        }
    }

    // MARK: L5: Attachments Added At Once

    /// Ato's L5: the attachments of today's path are behind a lock since commit 8, but an attachment added was read whole
    /// and written back, so two added at once could lose one. Now each change is made in place under the lock: added
    /// from many threads at once, every one stays.
    @Test @MainActor
    func `attachments added from many threads at once all stay on today's path`() async throws {
        let originalSwitch = ConversationSessionManager.usesConversationFile
        ConversationSessionManager.usesConversationFile = { false }
        defer { ConversationSessionManager.usesConversationFile = originalSwitch }
        try await ConvTest.withSession { _, session in
            #expect(session.engine == nil, "today's path")
            let message = ConvTest.append(session, .user, "Hello.")
            let objects = (0 ..< 64).map { _ in ConvTest.textAttachment() }
            try await ConvTest.runOffMain {
                DispatchQueue.concurrentPerform(iterations: objects.count) { index in session.addAttachments([objects[index]], to: message) }
            }
            let attachments = session.attachments(for: message.objectId)
            #expect(attachments.count == objects.count)
            #expect(Set(attachments.map(\.objectId)).count == objects.count)
        }
    }

    // MARK: L6

    /// The estimate with the context in system messages (Apple Intelligence, Private Cloud Compute) counts the request
    /// today sends those models: each user message without the context it was written with, the last one's in a system
    /// message of its own. With the context in the user message, the messages as they are.
    @Test
    func `the context cut estimates the request as today shapes it for each placement`() {
        let context = ConversationSystemPromptBuilder.contextSectionOpening + "\n" + String(repeating: "Current time is late afternoon. ", count: 30)
            + "\n" + ConversationSystemPromptBuilder.contextSectionClosing + "\n\n"
        let blocks = String(context.dropFirst(ConversationSystemPromptBuilder.contextSectionOpening.count + 1).prefix { $0 != "\n" })
        let messages = [KWWKAI.Message.user(KWWKAI.UserMessage(text: context + "Earlier question.")), .user(KWWKAI.UserMessage(text: context + "Question."))]
        let parts = ["You are a helpful assistant."]
        func trim(_ placement: ConversationSystemPromptBuilder.ContextPlacement) -> KWWKContextTrim {
            KWWKContextTrim(contextLength: 4096, preservesThinking: false, historyCount: 1, systemParts: parts, tools: [], placement: placement, reusing: nil) { _ in }
        }
        func estimate(_ request: [ChatRequestBody.Message]) -> Int {
            ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: request, tools: [], includingReasoning: false)
        }
        let system = trim(.systemMessages)
        let todaySystem: [ChatRequestBody.Message] = [
            .system(content: .text(parts[0])), .system(content: .text(blocks)), .user(content: .text("Earlier question.")), .user(content: .text("Question.")),
        ]
        #expect(system.estimate(messages, note: nil) == estimate(todaySystem))
        #expect(system.cost(messages[0]) == trim(.finalUserMessage).cost(.user(KWWKAI.UserMessage(text: "Earlier question."))))
        #expect(system.movedContextCost(messages) > 0 && trim(.finalUserMessage).movedContextCost(messages) == 0)

        let user = trim(.finalUserMessage)
        let todayUser: [ChatRequestBody.Message] = [
            .system(content: .text(parts[0])), .user(content: .text(context + "Earlier question.")), .user(content: .text(context + "Question.")),
        ]
        #expect(user.estimate(messages, note: nil) == estimate(todayUser))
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

    /// A reply draft a process that is gone left in a conversation not opened for more than `staleDraftAge` goes at
    /// launch; a newer one, and one of this process (a reply still streaming), stay.
    @Test @MainActor
    func `a draft left in a conversation not opened for days goes at launch`() async throws {
        try await Self.withRootAndStorage { root, storage in
            let conversations = (0 ..< 3).map { index in storage.conversationMake { $0.update(\.title, to: "Draft \(index)") } }
            let stores = try conversations.map { try FDConvStore.open(conversationId: $0.id, creation: $0.creation, root: root) }
            let reply = PIAssistantMessage(
                content: [.text(PITextContent(text: "Partial"))], api: "openai-completions", provider: "openai", model: "gpt-4.1",
                stopReason: FDConvStore.interruptedStopReason, timestamp: 0,
            )
            let now = Date()
            let old = now.addingTimeInterval(-FDConvSession.staleDraftAge - 3600)
            for (index, store) in stores.enumerated() {
                let launch = index == 2 ? FDConvStore.launchId : "a-process-that-crashed"
                try store.writeReplyDraft(.init(parentId: nil, id: FDConvStore.newId(), interruptedId: nil, reply: reply, launchId: launch))
                let date = index == 1 ? now.addingTimeInterval(-60) : old
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: store.replyDraftURL.path)
            }
            #expect(FDConvSession.removeDeletedPackages(storage: storage, now: now).isEmpty)
            #expect(!Self.exists(stores[0].replyDraftURL), "the old draft of a process that is gone goes")
            #expect(Self.exists(stores[1].replyDraftURL) && Self.exists(stores[2].replyDraftURL))
            #expect(stores.allSatisfy { Self.exists($0.packageURL) })
        }
    }

    /// `isSnapshot` compares the copy's document nodes with the row's, not only how many there are.
    @Test
    func `a copy whose document nodes changed is not a snapshot of the row`() {
        let row = FDConvDisplayRows.makeRow(id: "row", conversationId: "conversation", role: .assistant, creation: Date(timeIntervalSince1970: 0))
        row.documentNodes = [.codeBlock(fenceInfo: nil, content: "one")]
        let copy = FDConvDisplayRows.snapshot(of: row)
        #expect(FDConvDisplayRows.isSnapshot(copy, of: row))
        row.documentNodes = [.codeBlock(fenceInfo: nil, content: "two")]
        #expect(row.documentNodes.count == copy.documentNodes.count)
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

            h.reopen()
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
            h.reopen()
            #expect(conversation() == ["user Name a fruit.", "assistant B.", "user And another.", "assistant Next."], "\(h.rows)")
            #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty }, "no switcher: \(h.rows)")
        }
    }
}
