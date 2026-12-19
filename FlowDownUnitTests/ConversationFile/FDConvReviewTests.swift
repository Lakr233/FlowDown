@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing
import UIKit

/// Commit 8's fixes of the review of commit 7 (Ato, section 1 items 2 to 10) and the tests its section 3 asks for, on the
/// 6.0 path with the development switch on unless a test says otherwise. Item 1 (a request over the context) is in
/// `FDConvPromptCacheTests`.
@Suite(.serialized, .globalAppState)
struct FDConvReviewTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias P = FDConvPromptCacheTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness
    typealias Call = KWWKToolBridgeTests.Call

    // MARK: Helpers

    /// What makes a request invalid for a provider: an assistant message with nothing in it, a call without its result
    /// (before the next assistant message), a result without its call.
    static func wireProblems(_ body: Data) -> [String] {
        var problems: [String] = []
        var open: Set<String> = []
        var answered: Set<String> = []
        for message in KWWKBridgeTests.messages(body) {
            switch message["role"] as? String {
            case "assistant":
                for id in open.subtracting(answered) { problems.append("call \(id) has no result") }
                let calls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                let text = message["content"] as? String ?? (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
                let reasoning = message["reasoning_content"] as? String ?? ""
                if calls.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    problems.append("an empty assistant message")
                }
                open = Set(calls)
                answered = []
            case "tool":
                let id = message["tool_call_id"] as? String ?? ""
                if open.contains(id) { answered.insert(id) } else { problems.append("result \(id) has no call") }
            default:
                continue
            }
        }
        for id in open.subtracting(answered) { problems.append("call \(id) has no result") }
        return problems
    }

    static func toolNames(_ body: Data) -> [String] {
        (KWWKBridgeTests.object(body)["tools"] as? [[String: Any]] ?? []).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
    }

    /// The tools each system record of the active branch adds, by count.
    @MainActor
    static func systemToolCounts(_ h: Harness) -> [Int] {
        h.store.tree.activePath.compactMap { entry -> Int? in
            guard !entry.isErased, case let .message(.system(system)) = entry.body else { return nil }
            return system.toolsAdded?.count ?? 0
        }
    }

    /// A conversation of `factory`'s database rows opened on the 6.0 path (converted as it opens), sending to `h`'s
    /// script. Deleted when the body ends.
    @MainActor
    static func withConverted(_ factory: LegacyFactory, _ h: Harness, _ body: @MainActor (ConversationSession) async throws -> Void) async throws {
        let conversation = sdb.conversationMake { $0.update(\.title, to: "Converted \(UUID().uuidString.prefix(6))") }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        ConversationRequestParityTests.insert(factory.snapshot, into: conversation.id)
        let session = ConversationSessionManager.shared.session(for: conversation.id)
        await session.waitUntilOpen()
        let engine = try #require(session.engine, "a conversation opened with the switch on runs on the 6.0 path")
        #expect(engine.openError == nil)
        engine.httpClient = h.script
        session.models.chat = h.modelID
        try await body(session)
    }

    @MainActor
    static func send(_ session: ConversationSession, _ text: String, model: ModelManager.ModelIdentifier) async throws {
        let finished = ConvTest.Flag()
        session.doInfere(modelID: model, inputObject: .init(text: text, options: [.tools: .bool(false)])) { finished.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
        try await DataAreaQueue.conversation(session.id).perform {}
    }

    @MainActor
    static func rows(_ session: ConversationSession) -> [String] { session.messages.map(S.describe) }

    /// The copies Duplicate made of a conversation titled `title`.
    @MainActor
    static func copies(of title: String) -> Int {
        ConversationManager.shared.scanAll()
        let name = String(localized: "\(title) Copy")
        return ConversationManager.shared.conversations.value.lazy.map(\.value).filter { $0.title == name }.count
    }

    // MARK: Item 2: Redo (Edit) After an Edit

    /// Redo (Edit) of a message after an earlier reply was edited: the new branch starts with the edit carried to it, and
    /// both branches still show the switcher (`turnReply` starts the turn at the first message, not the first record).
    @Test @MainActor
    func `redo (edit) after an earlier reply was edited: both branches show the switcher`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            try await h.sendAndWait("Question.")
            let first = try A.row(h, "assistant First.")
            h.session.update(messageIdentifier: first.objectId, content: "First, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant First, edited.") }
            let question = try A.row(h, "user Question.")
            h.session.noteResending(question.objectId)
            h.session.deleteCurrentAndAfter(messageIdentifier: question.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First, edited."] }
            try await h.sendAndWait("Edited question.")
            // The edit of the earlier reply changed what goes before the message, so today's hint comes first.
            #expect(h.rows == ["user Hello.", "assistant First, edited.", "user Edited question.", "hint \(P.earlierMessagesChanged)", "assistant Third."], "\(h.rows)")
            let fork = try #require(h.store.tree.entry(id: first.objectId))
            let branches = h.store.tree.branches(at: fork.id)
            #expect(branches.count == 2)
            let carried = try #require(h.store.tree.activePath.first { $0.parentId == fork.id })
            if case .contextEdit = carried.body {} else { Issue.record("the new branch starts with the edit carried to it: \(S.describe(carried))") }
            #expect(try A.versions(h, "assistant Third.") == ["Second."])

            let third = try A.row(h, "assistant Third.")
            let old = try #require(h.session.previousVersions(of: third).first)
            h.session.restorePreviousVersion(id: old.id, for: third.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First, edited.", "user Question.", "assistant Second."] }
            #expect(try A.versions(h, "assistant Second.") == ["Third."])
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First, edited.", "user Question.", "assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.") == ["Third."])
        }
    }

    /// Redo (Edit) of the conversation's first message: a second root, the switcher on both sides.
    @Test @MainActor
    func `redo (edit) of the first message: a branch beside it from the root, the switcher on both sides`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            try await h.sendAndWait("Question.")
            let hello = try A.row(h, "user Hello.")
            h.session.noteResending(hello.objectId)
            h.session.deleteCurrentAndAfter(messageIdentifier: hello.objectId)
            try await ConvTest.waitUntil { h.rows.isEmpty }
            try await h.sendAndWait("Hi.")
            // Not the last message sent: today's hint, as today shows it.
            #expect(h.rows == ["user Hi.", "hint \(P.earlierMessagesChanged)", "assistant Third."], "\(h.rows)")
            #expect(h.store.tree.rootBranches().count == 2)
            #expect(try A.versions(h, "assistant Third.") == ["First."])
            #expect(A.userTexts(h.script.bodies[2]).count == 1, "the new branch sends the edited message alone")

            let third = try A.row(h, "assistant Third.")
            let old = try #require(h.session.previousVersions(of: third).first)
            h.session.restorePreviousVersion(id: old.id, for: third.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First.", "user Question.", "assistant Second."] }
            #expect(try A.versions(h, "assistant First.") == ["Third."])
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First.", "user Question.", "assistant Second."], "\(h.rows)")
        }
    }

    // MARK: Item 3: Rewrite and Thinking Edits

    /// Rewrite on the 6.0 path (what the message menu's Rewrite hands over when the rewritten text is in): a context
    /// edit, shown, kept after a reopen, and sent; the record stays as written.
    @Test @MainActor
    func `rewrite on the 6.0 path: an edit the rows, a reopen and the next request show`() async throws {
        try await S.run(script: Script([.stream(Script.text("First."))])) { h in
            try await h.sendAndWait("Hello.")
            let reply = try A.row(h, "assistant First.")
            h.engine.applyRewrite(reply.objectId, text: "Rewritten.")
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant Rewritten."] }
            #expect(S.replies(h.store.tree).map { FDConvDisplayRows.texts($0.content) } == ["First."], "the record is as written")
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant Rewritten."], "\(h.rows)")
            try await h.sendAndWait("Next.")
            let assistant = KWWKBridgeTests.messages(try #require(h.script.bodies.last)).first { $0["role"] as? String == "assistant" }
            #expect("\(assistant?["content"] ?? "")".contains("Rewritten."))
        }
    }

    /// A rewrite while a retry runs stops the retry first, then goes on the branch shown (the retry's), where it stays:
    /// it is not written on the old branch to vanish when the retry ends.
    @Test @MainActor
    func `a rewrite during a retry stops it first and stays on the branch shown`() async throws {
        let script = Script([.stream(Script.text("First.")), A.heldText("Sec", then: "ond.")])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            h.session.retry(byClearAfter: try A.row(h, "assistant First.").objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows == ["user Hello.", "assistant Sec"] }
            h.engine.applyRewrite(try A.row(h, "user Hello.").objectId, text: "Hi.")
            #expect(h.session.currentTask != nil, "the rewrite waits for the retry to stop")
            try await A.waitIdle(h)
            let cancelled = InferenceUserCancellationError().localizedDescription
            #expect(h.rows == ["user Hi.", "assistant Sec", "hint \(cancelled)"], "\(h.rows)")
            #expect(h.store.tree.activeLeafId == h.store.tree.activePath.last { if case .contextEdit = $0.body { true } else { false } }?.id)
            await h.reopen()
            #expect(h.rows == ["user Hi.", "assistant Sec", "hint \(cancelled)"], "\(h.rows)")
            #expect(try A.versions(h, "assistant Sec") == ["First."])
        }
    }

    /// A thinking edit while a reply comes in stops the send first, then is written after what the send wrote, so it
    /// stays shown.
    @Test @MainActor
    func `a thinking edit during a send stops it first and stays`() async throws {
        let thinking = [Script.chunk(["role": "assistant", "reasoning_content": "Thinking."]), Script.chunk(["content": "First."]), Script.chunk([:], finish: "stop"), Script.done]
        let script = Script([.stream(thinking), A.heldText("Hel", then: "lo.")])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let first = try A.row(h, "assistant First.")
            let sending = h.send("Next.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Hel") }
            h.session.update(messageIdentifier: first.objectId, reasoningContent: "New thinking.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { sending.value }
            try await A.waitIdle(h)
            #expect(h.session.message(for: first.objectId)?.reasoningContent == "New thinking.")
            #expect(h.rows.contains("assistant Hel") && h.rows.last == "hint \(InferenceUserCancellationError().localizedDescription)", "\(h.rows)")
            await h.reopen()
            #expect(h.session.message(for: first.objectId)?.reasoningContent == "New thinking.", "\(h.rows)")
        }
    }

    // MARK: Item 4: One Queue for Actions and Sends

    /// Actions and sends share one queue: an action asked for while a send stops runs once it has stopped and before a
    /// send asked for right after it, so it never erases what that send writes. Redo (Edit) during a reply, then Send at
    /// once; Delete and after during a reply, then Send at once.
    @Test @MainActor
    func `an action queued while a send stops runs before a quick send after it and erases nothing it writes`() async throws {
        let script = Script([
            .stream(Script.text("First.")), A.heldText("Sec", then: "ond."), .stream(Script.text("Third.")), A.heldText("Fou", then: "rth."),
            .stream(Script.text("Fifth.")),
        ])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let cancelled = InferenceUserCancellationError().localizedDescription

            // Redo (Edit) of the message being answered, then Send at once.
            let asking = h.send("Question.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Sec") }
            let question = try A.row(h, "user Question.")
            h.session.noteResending(question.objectId)
            h.session.deleteCurrentAndAfter(messageIdentifier: question.objectId)
            let resent = h.send("Edited question.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { asking.value && resent.value }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Hello.", "assistant First.", "user Edited question.", "assistant Third."], "\(h.rows)")
            let first = try A.row(h, "assistant First.")
            #expect(h.store.tree.branches(at: first.objectId).count == 2, "the edited message went beside the old one")
            #expect(A.liveRecords(h).contains("user Question.") && A.liveRecords(h).contains("hint \(cancelled)"), "\(A.liveRecords(h))")
            #expect(try A.versions(h, "assistant Third.") == ["Sec"])

            // Delete and after during a reply, then Send at once.
            let another = h.send("Another.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Fou") }
            h.session.deleteCurrentAndAfter(messageIdentifier: try A.row(h, "user Another.").objectId)
            let instead = h.send("Instead.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { another.value && instead.value }
            try await A.waitIdle(h)
            // The request no longer starts with the stopped one: today's hint.
            let expected = ["user Hello.", "assistant First.", "user Edited question.", "assistant Third.", "user Instead.", "hint \(P.earlierMessagesChanged)", "assistant Fifth."]
            #expect(h.rows == expected, "\(h.rows)")
            #expect(!A.liveRecords(h).contains { $0.contains("Another.") || $0.contains("Fou") }, "\(A.liveRecords(h))")
            await h.reopen()
            #expect(h.rows == expected, "\(h.rows)")
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// Review item 10: a send followed by another leaves the session running in between (no Stop or "in progress"
    /// flicker): it stops running once, when the last send ends.
    @Test @MainActor
    func `a send followed by another keeps the session running until the last ends`() async throws {
        final class Watch: @unchecked Sendable {
            var running = false
            var stops = 0
        }
        let script = Script([A.heldText("Hel", then: "lo."), .stream(Script.text("Second."))])
        try await S.run(script: script) { h in
            let id = h.conversation.id
            let watch = Watch()
            let subscription = ConversationSessionManager.shared.executingSessionsPublisher.sink { sessions in
                let running = sessions.contains(id)
                if watch.running, !running { watch.stops += 1 }
                watch.running = running
            }
            defer { subscription.cancel() }
            let first = h.send("One.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Hel") }
            let second = h.send("Two.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { first.value && second.value }
            try await A.waitIdle(h)
            #expect(watch.stops == 1 && !watch.running, "stopped running \(watch.stops) times")
            #expect(h.rows.last == "assistant Second.", "\(h.rows)")
        }
    }

    // MARK: Item 5: Deleting a Conversation

    /// The conversation row is marked deleted before its file goes: an app killed in between (here, a file that cannot
    /// be removed) leaves a file of a deleted conversation, on the list of deletions in progress, never a conversation
    /// without its file (which would be converted again from its old rows). The next launch removes that file and keeps
    /// the others: one of a conversation that is not deleted, and one whose header cannot be read.
    @Test @MainActor
    func `delete marks the conversation deleted before its file goes, and the next launch removes a file left behind`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let id = h.conversation.id
            let package = h.store.packageURL
            let root = try FDConvSession.packageRoot()
            let other = sdb.conversationMake { $0.update(\.title, to: "Kept \(UUID().uuidString.prefix(6))") }
            defer { ConversationManager.shared.deleteConversation(identifier: other.id) }
            let kept = try FDConvStore.open(conversationId: other.id, creation: other.creation, root: root).packageURL
            let unreadable = root.appendingPathComponent("2026-01/2026-01-01/00-00-00-unknown.fdconv", isDirectory: true)
            try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)

            let remove = FDConvSession.removePackage
            defer { FDConvSession.removePackage = remove }
            var markedFirst: Bool?
            FDConvSession.removePackage = { _ in
                markedFirst = try? !sdb.conversationActiveIdentifiers().contains(id)
                throw CocoaError(.fileWriteUnknown)
            }
            ConversationManager.shared.deleteConversation(identifier: id)
            #expect(markedFirst == true, "the row was marked deleted before the file was removed")
            #expect(FileManager.default.fileExists(atPath: package.path), "the file is left behind")
            #expect(ConversationManager.shared.conversation(identifier: id) == nil)
            let list = FDConvSession.pendingDeletionsURL(root: root)
            #expect(FDConvStore.pendingDeletions(in: list).map(\.conversationId) == [id.lowercased()], "it stays listed")
            FDConvSession.removePackage = remove

            let removed = FDConvSession.removeDeletedPackages()
            #expect(removed.map(\.lastPathComponent) == [package.lastPathComponent], "\(removed)")
            #expect(!FileManager.default.fileExists(atPath: package.path))
            #expect(FileManager.default.fileExists(atPath: kept.path) && FileManager.default.fileExists(atPath: unreadable.path))
            #expect(!FileManager.default.fileExists(atPath: list.path), "the list is empty, and its file gone")
            #expect(FDConvSession.removeDeletedPackages().isEmpty)
        }
    }

    // MARK: Item 6: Retry Settings

    /// Today's retry takes the composer's settings at the time of the retry (`retry(byClearAfter:)`); so does the 6.0
    /// path: a retry after the tools were switched sends the tools of now with the message as it was sent, today's tools
    /// hint before it, and the system record for those tools on the retry's branch only.
    @Test @MainActor
    func `retry after the tools were switched sends the tools of now, as today`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second."))])
        try await S.run(tools: [PromptCacheTools.lookup], script: script) { h in
            try await h.sendAndWait("Hello.", tools: true)
            #expect(Self.systemToolCounts(h) == [1])
            ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: [PromptCacheTools.lookup, PromptCacheTools.ping]) }
            try await P.retry(h, try A.row(h, "assistant First."))
            #expect(h.rows.last == "assistant Second.", "\(h.rows)")
            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            #expect(Self.toolNames(bodies[0]) == ["lookup"] && Self.toolNames(bodies[1]) == ["lookup", "ping"], "\(Self.toolNames(bodies[1]))")
            #expect(A.userTexts(bodies[1]) == A.userTexts(bodies[0]), "the message goes out as it was sent")
            #expect(P.hints(h) == [P.toolsChanged], "\(h.rows)")
            #expect(Self.systemToolCounts(h) == [2], "the retry's branch declares both tools")

            let second = try A.row(h, "assistant Second.")
            let old = try #require(h.session.previousVersions(of: second).first)
            h.session.restorePreviousVersion(id: old.id, for: second.objectId)
            try await ConvTest.waitUntil { h.rows.last == "assistant First." }
            #expect(Self.systemToolCounts(h) == [1], "the first branch keeps its own")
        }
    }

    // MARK: Item 7: Duplicate

    /// The folder of conversation files cannot be found: no copy at all, rather than one of the database rows.
    @Test @MainActor
    func `duplicate without the folder of conversation files makes no copy`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let root = FDConvSession.packageRoot
            defer { FDConvSession.packageRoot = root }
            FDConvSession.packageRoot = { throw CocoaError(.fileNoSuchFile) }
            #expect(ConversationManager.shared.duplicateConversation(identifier: h.conversation.id) == nil)
            #expect(Self.copies(of: h.conversation.title) == 0)
        }
    }

    /// Duplicate while a reply comes in copies what is written so far; the copy opens and the send goes on in the
    /// original only.
    @Test @MainActor
    func `duplicate during a send copies what is written, and the copy opens`() async throws {
        let script = Script([A.heldText("Hel", then: "lo.")])
        try await S.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Hel") }
            let copyId = try #require(ConversationManager.shared.duplicateConversation(identifier: h.conversation.id))
            defer { ConversationManager.shared.deleteConversation(identifier: copyId) }
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(h.records == ["user Say hello.", "assistant stop Hello."], "\(h.records)")
            let copy = ConversationSessionManager.shared.session(for: copyId)
            await copy.waitUntilOpen()
            #expect(copy.engine?.openError == nil)
            #expect(Self.rows(copy) == ["user Say hello."], "\(Self.rows(copy))")
            #expect(sdb.listMessages(within: copyId).isEmpty)
        }
    }

    /// A conversation whose file exists but cannot be opened: Duplicate makes no copy (from its open session or not),
    /// Delete removes the file and the conversation.
    @Test @MainActor
    func `duplicate or delete of a conversation whose file cannot be opened`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let id = h.conversation.id
            let package = h.store.packageURL
            let file = h.store.jsonlURL
            var lines = String(decoding: try Data(contentsOf: file), as: UTF8.self).components(separatedBy: "\n")
            lines[0] = lines[0].replacingOccurrences(of: h.store.conversationId, with: "another-conversation")
            try Data(lines.joined(separator: "\n").utf8).write(to: file)
            await h.reopen()
            #expect(h.engine.openError != nil)
            #expect(ConversationManager.shared.duplicateConversation(identifier: id) == nil)
            ConversationSessionManager.shared.invalidateSession(for: id)
            #expect(ConversationManager.shared.duplicateConversation(identifier: id) == nil)
            #expect(Self.copies(of: h.conversation.title) == 0)
            #expect(ConversationSessionManager.shared.cachedSession(for: id) == nil, "duplicate opened no session")

            ConversationManager.shared.deleteConversation(identifier: id)
            #expect(!FileManager.default.fileExists(atPath: package.path))
            #expect(ConversationManager.shared.conversation(identifier: id) == nil)
        }
    }

    // MARK: Item 8: Delete After a Web Search

    /// Deleting the reply that followed a web search (a converted conversation; the 6.0 path makes none) erases the
    /// search with it, as today deletes the step rows before a reply; the call left without its result goes out of the
    /// view and the request, so no request holds an empty assistant message or a call without its result.
    @Test @MainActor
    func `deleting the reply after a web search leaves no empty reply and no call without its result`() async throws {
        var factory = LegacyFactory(title: "Web Search")
        factory.add("user", "What is new?")
        factory.add("webSearch", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_web", name: "web_search", args: #"{"query":"flowdown news"}"#),
        ], webSearch: LegacyScenarios.webSearchStatus)
        factory.add("assistant", "Here is the news.", metadata: ["model_id": "cloud-model"])
        factory.add("user", "Thanks.")
        factory.add("assistant", "You are welcome.")
        try await S.run(script: Script([.stream(Script.text("Before.")), .stream(Script.text("After."))])) { h in
            try await Self.withConverted(factory, h) { session in
                #expect(session.messages.map(\.role) == [.user, .webSearch, .assistant, .user, .assistant], "\(Self.rows(session))")
                try await Self.send(session, "Before the delete.", model: h.modelID)
                let before = try #require(h.script.bodies.last)
                #expect(Self.wireProblems(before).isEmpty, "\(Self.wireProblems(before))")
                #expect(KWWKToolBridgeTests.toolTexts(before).count == 1, "the search is sent with its call")

                let reply = try #require(session.messages.first { $0.document == "Here is the news." })
                session.delete(messageIdentifier: reply.objectId)
                try await ConvTest.waitUntil { !session.messages.contains { $0.objectId == reply.objectId } }
                #expect(!session.messages.contains { $0.role == .webSearch }, "the search goes with the reply, as today")
                #expect(Self.rows(session).prefix(3) == ["user What is new?", "user Thanks.", "assistant You are welcome."], "\(Self.rows(session))")

                try await Self.send(session, "After the delete.", model: h.modelID)
                let after = try #require(h.script.bodies.last)
                #expect(Self.wireProblems(after).isEmpty, "\(Self.wireProblems(after))")
                #expect(KWWKToolBridgeTests.toolTexts(after).isEmpty && !String(decoding: after, as: UTF8.self).contains("tool_calls"))
                #expect(KWWKBridgeTests.messages(after).filter { $0["role"] as? String == "assistant" }.count == 2, "You are welcome. and Before.")
                let projection = try #require(session.engine?.store.tree.projection())
                #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty && projection.hollowAssistantIds.count == 1)
            }
        }
    }

    // MARK: Item 9: Compression

    /// A compression that fails writes no part of the summary: the new conversation's file holds its hint and the error.
    @Test @MainActor
    func `a compression that fails writes no part of the summary`() async throws {
        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                continuation.yield(.text("Half a summ"))
                continuation.finish(throwing: URLError(.networkConnectionLost))
            })
        })
        let guide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = guide }
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            try await ConvTest.withChatService(spy) {
                var created: Conversation.ID?
                var outcome: Result<Conversation.ID, Error>?
                ConversationManager.shared.compressConversation(identifier: h.conversation.id, model: h.modelID, onConversationCreated: { created = $0 }, completion: { outcome = $0 })
                try await ConvTest.waitUntil(timeout: .seconds(30)) { outcome != nil }
                let id = try #require(created)
                defer { ConversationManager.shared.deleteConversation(identifier: id) }
                if case .success = outcome { Issue.record("the compression should fail") }
                let session = try #require(ConversationSessionManager.shared.cachedSession(for: id))
                let store = try #require(session.engine?.store)
                let records = S.records(store.tree)
                #expect(!records.contains { $0.contains("Half a summ") }, "\(records)")
                #expect(records.count == 3 && records.first == "system" && records[1].hasPrefix("hint "), "\(records)")
                #expect(records.last?.hasPrefix("assistant stop \(String(localized: "An error occurred during compression: \(URLError(.networkConnectionLost).localizedDescription)"))") == true, "\(records)")
                #expect(!Self.rows(session).contains { $0.contains("Half a summ") }, "\(Self.rows(session))")
                session.refreshContentsFromDatabase()
                #expect(!Self.rows(session).contains { $0.contains("Half a summ") }, "\(Self.rows(session))")
                #expect(sdb.listMessages(within: id).isEmpty)
            }
        }
    }

    /// Compress after deleting one message: the summary is asked for without the deleted message.
    @Test @MainActor
    func `compress after a single delete leaves the deleted message out`() async throws {
        let spy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.text("A summary.")])) })
        let guide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = guide }
        try await S.run(script: Script([.stream(Script.text("One.")), .stream(Script.text("Two."))])) { h in
            try await h.sendAndWait("Hello.")
            try await h.sendAndWait("A question to delete.")
            h.session.delete(messageIdentifier: try A.row(h, "user A question to delete.").objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant One.", "assistant Two."] }
            try await ConvTest.withChatService(spy) {
                var created: Conversation.ID?
                var outcome: Result<Conversation.ID, Error>?
                ConversationManager.shared.compressConversation(identifier: h.conversation.id, model: h.modelID, onConversationCreated: { created = $0 }, completion: { outcome = $0 })
                try await ConvTest.waitUntil(timeout: .seconds(30)) { outcome != nil }
                let id = try #require(created)
                defer { ConversationManager.shared.deleteConversation(identifier: id) }
                let asked = "\(try #require(spy.receivedBodies.last).messages)"
                #expect(asked.contains("Hello.") && asked.contains("One.") && asked.contains("Two."), "\(asked)")
                #expect(!asked.contains("A question to delete."), "\(asked)")
                let store = try #require(ConversationSessionManager.shared.cachedSession(for: id)?.engine?.store)
                #expect(S.records(store.tree).last == "assistant stop A summary.", "\(S.records(store.tree))")
            }
        }
    }

    // MARK: Item 10: Small Items

    /// A local model (the ChatService bridge) that makes an image mid-reply: the image is kept natively on the
    /// assistant reply itself (never a user holder row), live and in the file, and the reopened conversation shows the
    /// same rows and image. No notice.
    @Test @MainActor
    func `an image made mid-reply by a local model is kept on the assistant reply`() async throws {
        let png = FDSeedScriptedServer.makePNG(width: 24, height: 16, seed: 2)
        let image = ChatClientKit.ImageContent(data: png, mimeType: "image/png")
        let service = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.image(image), .text("Here it is.")])) })
        try await P.withLocalModels(["unit-test-local-model"], service: service) {
            try await S.run(script: Script([])) { h in
                try await P.send(h, "Draw a gradient.", model: "unit-test-local-model")
                let rows = ["user Draw a gradient.", "assistant Here it is."]
                #expect(h.rows == rows, "\(h.rows)")
                #expect(h.records == ["user Draw a gradient.", "assistant stop Here it is. +1 image"], "\(h.records)")
                let reply = try #require(h.session.messages.last)
                #expect(reply.role == .assistant && h.session.attachments(for: reply.objectId).map(\.name) == ["Generated Image"])
                await h.reopen()
                #expect(h.rows == rows, "\(h.rows)")
                #expect(h.session.attachments(for: try #require(h.session.messages.last).objectId).first?.imageRepresentation == (ImageAttachmentProcessor.sendablePayload(for: png)?.data ?? png))
            }
        }
    }

    /// A send waiting behind another in a conversation that is then deleted puts nothing back in the composer.
    @Test @MainActor
    func `a send stopped before it started in a deleted conversation puts nothing back in the composer`() async throws {
        let script = Script([A.heldText("Hel", then: "lo.")])
        try await S.run(script: script) { h in
            let id = h.conversation.id
            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            let first = h.send("One.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Hel") }
            let waiting = h.send("Two.")
            ConversationManager.shared.deleteConversation(identifier: id)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { first.value && waiting.value }
            try await Task.sleep(for: .milliseconds(300))
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id) == nil)
        }
    }

    // MARK: Section 3

    /// Previous versions a conversation had before 6.0 (converted as branches, `fd.versionOf`) are in the switcher as
    /// today shows them, and a retry on the 6.0 path adds the reply it replaces in front of them.
    @Test @MainActor
    func `converted previous versions are in the switcher as today, and a retry adds to them`() async throws {
        let factory = LegacyScenarios.versions().factory
        try await S.run(script: Script([.stream(Script.text("Fourth haiku."))])) { h in
            let conversation = sdb.conversationMake { $0.update(\.title, to: "Versions \(UUID().uuidString.prefix(6))") }
            defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
            ConversationRequestParityTests.insert(factory.snapshot, into: conversation.id)

            // Today's session on the rows.
            ConversationSessionManager.usesConversationFile = { false }
            let today = ConversationSessionManager.shared.session(for: conversation.id)
            #expect(today.engine == nil)
            let todayReply = try #require(today.messages.first { $0.document == "Third haiku." })
            let todayVersions = today.previousVersions(of: todayReply).map(\.document)
            #expect(todayVersions == ["Second haiku.", "First haiku."], "\(todayVersions)")
            ConversationSessionManager.shared.invalidateSession(for: conversation.id)
            ConversationSessionManager.usesConversationFile = { true }

            let session = ConversationSessionManager.shared.session(for: conversation.id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            engine.httpClient = h.script
            session.models.chat = h.modelID
            let reply = try #require(session.messages.first { $0.document == "Third haiku." })
            #expect(session.previousVersions(of: reply).map(\.document) == todayVersions)
            #expect(session.previousVersions(of: reply).map(\.reasoningContent) == today.previousVersions(of: todayReply).map(\.reasoningContent))

            ConversationManager.shared.setRichEditorObject(identifier: conversation.id, .init())
            defer { ConversationManager.shared.setRichEditorObject(identifier: conversation.id, nil) }
            session.retry(byClearAfter: reply.objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { session.currentTask == nil && session.messages.contains { $0.document == "Fourth haiku." } }
            let fourth = try #require(session.messages.first { $0.document == "Fourth haiku." })
            #expect(session.previousVersions(of: fourth).map(\.document) == ["Third haiku."] + todayVersions, "\(session.previousVersions(of: fourth).map(\.document))")
            #expect(sdb.listMessages(within: conversation.id).count == factory.messages.count, "the rows are only read")
        }
    }

    /// With the switch off, the conversation list's menu, Duplicate and Delete are today's: the rows are copied and
    /// deleted in the database, and no conversation file is made or read.
    @Test @MainActor
    func `with the switch off the list's menu, duplicate and delete are today's and touch no file`() async throws {
        func titles(_ element: UIMenuElement) -> [String] {
            if let menu = element as? UIMenu { return [menu.title] + menu.children.flatMap(titles) }
            return [(element as? UIAction)?.title ?? ""]
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-off-\(UUID().uuidString)", isDirectory: true)
        let originalRoot = FDConvSession.packageRoot
        let originalSwitch = ConversationSessionManager.usesConversationFile
        FDConvSession.packageRoot = { root }
        ConversationSessionManager.usesConversationFile = { false }
        defer {
            FDConvSession.packageRoot = originalRoot
            ConversationSessionManager.usesConversationFile = originalSwitch
            try? FileManager.default.removeItem(at: root)
        }
        let controller = UIViewController()
        let view = UIView()
        controller.view.addSubview(view)
        let title = "Switch off \(UUID().uuidString.prefix(6))"
        let conversation = sdb.conversationMake { $0.update(\.title, to: title) }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
        sdb.makeMessage(with: conversation.id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "From the database.")
        }
        sdb.makeMessage(with: conversation.id) {
            $0.update(\.role, to: .assistant)
            $0.update(\.document, to: "A reply.")
        }
        ConversationManager.shared.scanAll()
        let menu = try #require(ConversationManager.shared.menu(forConversation: conversation.id, view: view))
        #expect(titles(menu).contains(String(localized: "Duplicate")), "\(titles(menu))")

        let copyId = try #require(ConversationManager.shared.duplicateConversation(identifier: conversation.id))
        #expect(sdb.listMessages(within: copyId).map(\.document) == ["From the database.", "A reply."])
        #expect(ConversationManager.shared.conversation(identifier: copyId)?.title == String(localized: "\(title) Copy"))
        #expect(ConversationSessionManager.shared.session(for: copyId).engine == nil)
        ConversationManager.shared.deleteConversation(identifier: copyId)
        #expect(ConversationManager.shared.conversation(identifier: copyId) == nil)
        ConversationManager.shared.deleteConversation(identifier: conversation.id)
        #expect(ConversationManager.shared.conversation(identifier: conversation.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path), "no conversation file was made")
    }
}
