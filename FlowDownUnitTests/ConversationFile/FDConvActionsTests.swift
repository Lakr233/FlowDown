@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import RunestoneEditor
@testable import Storage
import Testing
import UIKit

/// Commit 7's actions on the 6.0 path, with the development switch on: retry, Redo (Edit), edit, the previous versions
/// switcher, delete, delete and after, discard, the context cut, and the conversation list's Duplicate, Delete,
/// Compress and menu (review items 8 to 13). Each runs through the session the app holds against a scripted model
/// (`FDConvSessionTests.Script`); what it changes is read back from the conversation file, and no message or attachment
/// row reaches the database.
@Suite(.serialized, .globalAppState)
struct FDConvActionsTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness
    typealias Row = FDConvSession.Row

    // MARK: Helpers

    /// The messages of a request, each as canonical JSON, to compare requests message by message.
    static func sent(_ body: Data) -> [String] {
        KWWKBridgeTests.messages(body).map { message in
            (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    /// Whether `later` begins with every message of `earlier`, unchanged: what a prompt cache keeps.
    static func extends(_ later: [String], _ earlier: [String]) -> Bool {
        later.count >= earlier.count && Array(later.prefix(earlier.count)) == earlier
    }

    /// The texts of the user messages of a request.
    static func userTexts(_ body: Data) -> [String] {
        KWWKBridgeTests.messages(body).filter { $0["role"] as? String == "user" }.map { message in
            if let text = message["content"] as? String { return text }
            return (message["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
        }
    }

    @MainActor
    static func row(_ h: Harness, _ description: String) throws -> Row {
        try #require(h.session.messages.last { S.describe($0) == description }, "no row \(description) in \(h.rows)")
    }

    @MainActor
    static func versions(_ h: Harness, _ description: String) throws -> [String] {
        h.session.previousVersions(of: try row(h, description)).map(\.document)
    }

    @MainActor
    static func waitIdle(_ h: Harness) async throws {
        try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.currentTask == nil }
        // And the file work handed to the conversation's queue (step 3, commit 3.5).
        try await h.settle()
    }

    /// Every live record of the file (any branch), as `describe` gives them.
    @MainActor
    static func liveRecords(_ h: Harness) -> [String] {
        h.store.tree.entries.filter { !$0.isErased && !ConversationTree.isSideEntry($0) && !FDConvStore.isSelect($0) }.map(S.describe)
    }

    static func heldText(_ first: String, then rest: String) -> Script.Reply {
        .held([Script.chunk(["role": "assistant", "content": first])], then: [Script.chunk(["content": rest]), Script.chunk([:], finish: "stop"), Script.done])
    }

    // MARK: Retry

    /// Retry (Ato 5291): a new reply to the same message on a branch beside the old reply, the old one left out while
    /// the retry runs; nothing is written again for the message, and the request is the one it was sent with. The new
    /// reply's switcher lists the old one; choosing it opens that branch (a select record), which stays open after a
    /// reopen, and the next message goes on it with a request that goes on from the first.
    @Test @MainActor
    func `retry: a new branch beside the reply, the switcher, the same request, and the branch chosen stays`() async throws {
        let script = Script([.stream(Script.text("First.")), Self.heldText("Sec", then: "ond."), .stream(Script.text("Third."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let first = try Self.row(h, "assistant First.")
            h.session.retry(byClearAfter: first.objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows == ["user Hello.", "assistant Sec"] }
            h.script.release()
            try await Self.waitIdle(h)
            #expect(h.rows == ["user Hello.", "assistant Second."], "\(h.rows)")
            #expect(h.records == ["user Hello.", "assistant stop Second."], "\(h.records)")
            let user = try Self.row(h, "user Hello.")
            #expect(h.store.tree.branches(at: user.objectId).count == 2)
            #expect(Self.liveRecords(h).filter { $0.hasPrefix("user") } == ["user Hello."], "the message is not written again")

            let second = try Self.row(h, "assistant Second.")
            let versions = h.session.previousVersions(of: second)
            #expect(versions.map(\.document) == ["First."] && versions.first?.id == first.objectId, "\(versions)")
            let bodies = h.script.bodies
            #expect(bodies.count == 2 && Self.sent(bodies[1]) == Self.sent(bodies[0]), "the retry sends the request the message was sent with")

            h.session.restorePreviousVersion(id: first.objectId, for: second.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First."] }
            #expect(try Self.versions(h, "assistant First.") == ["Second."])
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First."], "the branch chosen stays open: \(h.rows)")
            #expect(try Self.versions(h, "assistant First.") == ["Second."])
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("Next.")
            #expect(h.records == ["user Hello.", "assistant stop First.", "user Next.", "assistant stop Third."], "\(h.records)")
            let third = Self.sent(h.script.bodies[2])
            #expect(Self.extends(third, Self.sent(bodies[0])) && third.count == Self.sent(bodies[0]).count + 2, "\(third)")
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)
        }
    }

    /// Retry on today's error reply: the new reply goes beside the error, which becomes a version.
    @Test @MainActor
    func `retry an error reply: the new reply beside it, the error a version`() async throws {
        let script = Script([.status(400, #"{"error":{"message":"Bad request from the scripted model."}}"#), .stream(Script.text("Recovered."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let error = try #require(h.session.messages.last)
            #expect(error.role == .assistant && ReplyErrorDocument.description(in: error.document) != nil)
            h.session.retry(byClearAfter: error.objectId)
            try await Self.waitIdle(h)
            #expect(h.rows == ["user Hello.", "assistant Recovered."], "\(h.rows)")
            let versions = h.session.previousVersions(of: try Self.row(h, "assistant Recovered."))
            #expect(versions.count == 1 && versions.first?.id == error.objectId, "\(versions)")
            #expect(versions.first.map { ReplyErrorDocument.description(in: $0.document) != nil } == true)
            let bodies = h.script.bodies
            #expect(bodies.count == 2 && Self.sent(bodies[1]) == Self.sent(bodies[0]))
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant Recovered."], "\(h.rows)")
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// A retry stopped before any of its reply arrives is undone: the reply it was for is shown again, no branch is
    /// left, no hint.
    @Test @MainActor
    func `a retry stopped before its reply arrives is undone`() async throws {
        let script = Script([.stream(Script.text("First.")), .held([], then: Script.text("Late."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let first = try Self.row(h, "assistant First.")
            h.session.retry(byClearAfter: first.objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.script.bodies.count == 2 }
            h.session.cancelCurrentTask {}
            try await Self.waitIdle(h)
            #expect(h.rows == ["user Hello.", "assistant First."], "\(h.rows)")
            #expect(Self.liveRecords(h) == ["user Hello.", "assistant stop First."], "\(Self.liveRecords(h))")
            #expect(try Self.versions(h, "assistant First.").isEmpty)
        }
    }

    // MARK: Redo (Edit)

    /// Redo (Edit) as the message menu does it (`noteResending`, then delete and after): the message and what follows
    /// are left out but not erased; the edited message is written beside the old one as a new branch, whose request
    /// differs from the old one only in that message. The switcher on the new reply opens the old message's branch.
    @Test @MainActor
    func `redo (edit): the edited message goes beside the old one`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            try await h.sendAndWait("Question.")
            let question = try Self.row(h, "user Question.")
            h.session.noteResending(question.objectId)
            h.session.deleteCurrentAndAfter(messageIdentifier: question.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First."] }
            #expect(h.records.count == 4, "nothing is erased: \(h.records)")

            try await h.sendAndWait("Edited question.")
            #expect(h.records == ["user Hello.", "assistant stop First.", "user Edited question.", "assistant stop Third."], "\(h.records)")
            #expect(h.rows == ["user Hello.", "assistant First.", "user Edited question.", "assistant Third."], "\(h.rows)")
            let first = try Self.row(h, "assistant First.")
            #expect(h.store.tree.branches(at: first.objectId).count == 2)
            let third = try Self.row(h, "assistant Third.")
            let versions = h.session.previousVersions(of: third)
            #expect(versions.map(\.document) == ["Second."], "\(versions)")

            let bodies = h.script.bodies.map(Self.sent)
            #expect(bodies.count == 3 && bodies[2].count == bodies[1].count)
            #expect(Array(bodies[2].dropLast()) == Array(bodies[1].dropLast()), "only the message differs")
            #expect(Self.userTexts(h.script.bodies[2]).last?.contains("Edited question.") == true)

            let old = try #require(versions.first)
            h.session.restorePreviousVersion(id: old.id, for: third.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First.", "user Question.", "assistant Second."] }
            #expect(try Self.versions(h, "assistant Second.") == ["Third."])
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First.", "user Question.", "assistant Second."], "\(h.rows)")
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// PM finding (a), through the menu's own calls (`MessageListView+Adapter`, Redo (Edit)): the composer is refilled
    /// with the message and its attachments mapped as the menu maps them, then `noteResending` and
    /// `deleteCurrentAndAfter`; Send hands the composer's object to `doInfere` as `ChatView` does. The edited message and
    /// its image become a new user record beside the old one, not a new turn after it.
    @Test @MainActor
    func `redo (edit) as the menu does it: the refilled message and its image go beside the old one`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            try await h.sendAndWait("Look.", attachments: [ConvTest.imageAttachment()])
            #expect(h.records == ["user Hello.", "assistant stop First.", "user Look. +1 image", "assistant stop Second."], "\(h.records)")
            let look = try Self.row(h, "user Look.")

            let refilled = h.session.attachments(for: look.objectId).compactMap(\.editorAttachment).map {
                RichEditorView.Object.Attachment(type: $0.type, name: $0.name, previewImage: $0.previewImage, imageRepresentation: $0.imageRepresentation, textRepresentation: $0.textRepresentation, storageSuffix: $0.storageSuffix)
            }
            #expect(refilled.count == 1 && refilled.first?.type == .image && refilled.first?.imageRepresentation.isEmpty == false, "the composer gets the image back")
            h.session.noteResending(look.objectId)
            h.session.deleteCurrentAndAfter(messageIdentifier: look.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First."] }

            let finished = ConvTest.Flag()
            h.session.doInfere(modelID: h.modelID, inputObject: .init(text: "Look again.", attachments: refilled)) { finished.value = true }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }

            #expect(h.records == ["user Hello.", "assistant stop First.", "user Look again. +1 image", "assistant stop Third."], "\(h.records)")
            #expect(h.rows == ["user Hello.", "assistant First.", "user Look again.", "assistant Third."], "\(h.rows)")
            let users = h.store.tree.entries.filter { if case .message(.user) = $0.body { true } else { false } }
            #expect(users.count == 3, "one more user record, none erased")
            let old = try #require(users.first { S.describe($0) == "user Look. +1 image" })
            let new = try #require(users.first { S.describe($0) == "user Look again. +1 image" })
            #expect(new.parentId == old.parentId, "the new message is a sibling of the old one")
            #expect(h.store.tree.branches(at: try Self.row(h, "assistant First.").objectId).count == 2)
            #expect(try Self.versions(h, "assistant Third.") == ["Second."])
            #expect(h.script.bodies.count == 3)
            #expect(Array(Self.sent(h.script.bodies[2]).dropLast()) == Array(Self.sent(h.script.bodies[1]).dropLast()), "only the message differs")

            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First.", "user Look again.", "assistant Third."], "\(h.rows)")
            #expect(h.session.attachments(for: try Self.row(h, "user Look again.").objectId).count == 1)
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)
        }
    }

    // MARK: Edit

    /// Edit without sending again: a context edit; the rows, a reopen and the next request show the edited text and
    /// thinking, while the records stay as written. Empty text is today's "Empty message.".
    @Test @MainActor
    func `edit: the rows, a reopen and the next request show the edit`() async throws {
        let first = [Script.chunk(["role": "assistant", "reasoning_content": "Thinking."]), Script.chunk(["content": "First."]), Script.chunk([:], finish: "stop"), Script.done]
        let script = Script([.stream(first), .stream(Script.text("Second."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let user = try Self.row(h, "user Hello.")
            let reply = try Self.row(h, "assistant First.")
            #expect(reply.reasoningContent == "Thinking.")

            h.session.update(messageIdentifier: reply.objectId, content: "Edited reply.")
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant Edited reply."] }
            h.session.update(messageIdentifier: reply.objectId, reasoningContent: "New thinking.")
            #expect(h.session.message(for: reply.objectId)?.reasoningContent == "New thinking.")
            #expect(h.session.message(for: reply.objectId)?.document == "Edited reply.")
            h.session.update(messageIdentifier: user.objectId, content: "Hi.")
            try await ConvTest.waitUntil { h.rows == ["user Hi.", "assistant Edited reply."] }
            #expect(S.replies(h.store.tree).map { FDConvDisplayRows.texts($0.content) } == ["First."], "the record is as written")

            await h.reopen()
            #expect(h.rows == ["user Hi.", "assistant Edited reply."], "\(h.rows)")
            #expect(h.session.message(for: reply.objectId)?.reasoningContent == "New thinking.")

            try await h.sendAndWait("Next.")
            let texts = Self.userTexts(h.script.bodies[1])
            #expect(texts.count == 2 && texts[0].contains("Hi.") && !texts[0].contains("Hello."), "\(texts)")
            let assistant = KWWKBridgeTests.messages(h.script.bodies[1]).first { $0["role"] as? String == "assistant" }
            #expect("\(assistant?["content"] ?? "")".contains("Edited reply.") && !"\(assistant?["content"] ?? "")".contains("First."))

            h.session.update(messageIdentifier: reply.objectId, content: "")
            try await ConvTest.waitUntil { h.session.message(for: reply.objectId)?.document == String(localized: "Empty message.") }
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// PM finding (b), through the menu's own calls (`MessageListView+Adapter`, Edit): the code editor opens on the
    /// reply's text, and its Done hands the edited text to `update(messageIdentifier:content:)`. A context edit is
    /// written, the row and a reopen show the edited text, and the reply record stays as written.
    @Test @MainActor
    func `edit as the menu does it: Done in the editor writes a context edit that a reopen shows`() async throws {
        let script = Script([.stream(Script.text("First."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let reply = try Self.row(h, "assistant First.")
            let editor = CodeEditorController(language: "markdown", text: reply.document)
            editor.collectEditedContent { [session = h.session] text in session.update(messageIdentifier: reply.objectId, content: text) }
            editor.textView.text = "First, edited."
            editor.done()
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First, edited."] }

            let edits = h.store.tree.entries.compactMap { entry -> String? in
                guard case let .contextEdit(targetId, _) = entry.body else { return nil }
                return targetId
            }
            let replyEntry = try #require(h.store.tree.activePath.first { S.reply($0) != nil })
            #expect(edits == [replyEntry.id], "one context edit, on the reply")
            #expect(S.replies(h.store.tree).map { FDConvDisplayRows.texts($0.content) } == ["First."], "the record is as written")
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First, edited."], "\(h.rows)")
            #expect(h.databaseRows.messages == 0)
        }
    }

    // MARK: Delete

    /// Delete: the message and the hint right before it are erased in place; its reply stays. Deleting the only reply
    /// leaves the message.
    @Test @MainActor
    func `delete: the message and the hint before it, the reply stays`() async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Three."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            h.session.appendNewMessage(role: .hint) { $0.update(\.document, to: "A hint.") }
            try await h.sendAndWait("Second.")
            #expect(h.rows == ["user Hello.", "assistant One.", "hint A hint.", "user Second.", "assistant Two."], "\(h.rows)")
            h.session.delete(messageIdentifier: try Self.row(h, "user Second.").objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant One.", "assistant Two."] }
            #expect(h.store.tree.entries.filter(\.isErased).count == 2)
            h.session.delete(messageIdentifier: try Self.row(h, "assistant One.").objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant Two."] }
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant Two."], "\(h.rows)")
            try await h.sendAndWait("Again.")
            #expect(h.rows == ["user Hello.", "assistant Two.", "user Again.", "assistant Three."], "\(h.rows)")
            // The request after the deletes: the one before up to the first record deleted, then what remains.
            let before = Self.sent(h.script.bodies[1])
            let after = Self.sent(h.script.bodies[2])
            #expect(after.count == 3 && before.count == 3 && after[0] == before[0], "\(after)")
            #expect(Self.userTexts(h.script.bodies[2]).count == 2 && Self.userTexts(h.script.bodies[2]).last?.contains("Again.") == true)
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// Deleting one of two replies to a message opens the one that remains, with no switcher left.
    @Test @MainActor
    func `delete one of several replies: the one that remains is shown`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            h.session.retry(byClearAfter: try Self.row(h, "assistant First.").objectId)
            try await Self.waitIdle(h)
            #expect(try Self.versions(h, "assistant Second.") == ["First."])
            h.session.delete(messageIdentifier: try Self.row(h, "assistant Second.").objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant First."] }
            #expect(try Self.versions(h, "assistant First.").isEmpty)
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First."], "\(h.rows)")
            #expect(try Self.versions(h, "assistant First.").isEmpty)
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))
        }
    }

    /// A reply that called a tool keeps its call when it is deleted, so the result stays answered and the next request
    /// is still valid; its text is gone.
    @Test @MainActor
    func `delete a reply that called a tool: the call and its result stay`() async throws {
        let call: [String: Any] = ["index": 0, "id": "call_notes", "type": "function", "function": ["name": "private_notes", "arguments": #"{"reason":"Read my notes"}"#]]
        let calling = [
            Script.chunk(["role": "assistant", "content": "Let me look."]), Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done,
        ]
        let script = Script([.stream(calling), .stream(Script.text("Your notes say: secret.")), .stream(Script.text("More."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            #expect(h.records == [
                "user Read my notes.", "system", "assistant toolUse Let me look. calls call_notes", "toolResult call_notes Secret notes.", "assistant stop Your notes say: secret.",
            ], "\(h.records)")
            let reply = try Self.row(h, "assistant Let me look.")
            h.session.delete(messageIdentifier: reply.objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant Let me look.") }
            #expect(h.rows.contains { $0.hasPrefix("toolHint") } && h.rows.last == "assistant Your notes say: secret.", "\(h.rows)")
            try await h.sendAndWait("More.", tools: true)
            let body = try #require(h.script.bodies.last)
            #expect(KWWKToolBridgeTests.toolTexts(body)["call_notes"] == "Secret notes.")
            let assistants = KWWKBridgeTests.messages(body).filter { $0["role"] as? String == "assistant" }
            #expect(assistants.contains { ($0["tool_calls"] as? [[String: Any]])?.first?["id"] as? String == "call_notes" })
            #expect(!assistants.contains { "\($0["content"] ?? "")".contains("Let me look.") })
        }
    }

    /// Delete and after with two replies below the message: the message and everything below it, on every branch, is
    /// erased; no branch or switcher is left, and the next message goes on the branch that remains.
    @Test @MainActor
    func `delete and after: every branch below goes, no orphan branch`() async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Two again.")), .stream(Script.text("Three."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            try await h.sendAndWait("Question.")
            h.session.retry(byClearAfter: try Self.row(h, "assistant Two.").objectId)
            try await Self.waitIdle(h)
            let question = try Self.row(h, "user Question.")
            #expect(h.store.tree.branches(at: question.objectId).count == 2)

            h.session.deleteCurrentAndAfter(messageIdentifier: question.objectId)
            try await ConvTest.waitUntil { h.rows == ["user Hello.", "assistant One."] }
            #expect(Self.liveRecords(h) == ["user Hello.", "assistant stop One."], "\(Self.liveRecords(h))")
            #expect(try Self.versions(h, "assistant One.").isEmpty)
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant One."], "\(h.rows)")
            #expect(try Self.versions(h, "assistant One.").isEmpty)

            try await h.sendAndWait("Fresh.")
            #expect(h.records == ["user Hello.", "assistant stop One.", "user Fresh.", "assistant stop Three."], "\(h.records)")
            let one = try Self.row(h, "assistant One.")
            #expect(h.store.tree.branches(at: one.objectId).count == 1)
            #expect(FDConvDisplayRows.branchVersions(of: h.store.tree).isEmpty)
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// Discard: a row not written yet goes at once and is never written; a written one is erased.
    @Test @MainActor
    func `discard: an unwritten row is dropped, a written one erased`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let empty = h.session.appendNewMessage(role: .assistant)
            #expect(h.rows == ["user Hello.", "assistant Done.", "assistant "], "\(h.rows)")
            h.session.discard(messageIdentifier: empty.objectId)
            #expect(h.rows == ["user Hello.", "assistant Done."], "\(h.rows)")
            empty.update(\.document, to: "Filled after it was discarded.")
            h.session.save()
            let hint = h.session.appendNewMessage(role: .hint) { $0.update(\.document, to: "A hint.") }
            #expect(h.records == ["user Hello.", "assistant stop Done.", "hint A hint."], "\(h.records)")
            h.session.discard(messageIdentifier: hint.objectId)
            #expect(h.rows == ["user Hello.", "assistant Done."], "\(h.rows)")
            #expect(h.records == ["user Hello.", "assistant stop Done."], "\(h.records)")
        }
    }

    // MARK: Requests

    /// Turn after turn, each request is the one before, its reply, and the new message: nothing before changes.
    @Test @MainActor
    func `multi-turn: each request extends the one before`() async throws {
        try await S.run(script: Script([])) { h in
            for text in ["One.", "Two.", "Three."] {
                try await h.sendAndWait(text)
            }
            let bodies = h.script.bodies.map(Self.sent)
            #expect(bodies.count == 3)
            for (earlier, later) in zip(bodies, bodies.dropFirst()) {
                #expect(Self.extends(later, earlier) && later.count == earlier.count + 2, "\(later)")
            }
        }
    }

    /// Auto-compaction on the 6.0 path: once the conversation reaches 80% of the 4k context window, a `flowdown.compaction`
    /// record is persisted with a `.compaction` row (and no redundant prompt-cache reset hint), earlier raw turns are
    /// replaced by `<previous-session-summary>` on the wire while full UI history stays intact, and subsequent turns
    /// extend the compacted prefix cleanly.
    @Test @MainActor
    func `auto-compaction: earlier turns compact once at 80% with one compaction row and later requests keep the prefix`() async throws {
        try await S.run(context: .short_4k, script: Script([])) { h in
            let filler = String(repeating: "lorem ipsum dolor sit amet consectetur ", count: 120)
            let compactedRow = "compaction \(KWWKContextPolicy.compactedHintText)"
            var compactedTurn: Int?
            for turn in 1 ... 8 where compactedTurn == nil {
                try await h.sendAndWait("Turn \(turn).\n\(filler)")
                if h.rows.contains(compactedRow) { compactedTurn = turn }
            }
            let turnIndex = try #require(compactedTurn, "no auto-compaction in 8 turns of ~1000 tokens with a 4k context")
            let liveBodies = h.script.bodies.filter { !String(decoding: $0, as: UTF8.self).contains("<conversation_records_jsonl>") }
            let cut = turnIndex - 1
            for (earlier, later) in zip(liveBodies.prefix(cut), liveBodies.prefix(cut).dropFirst()) {
                #expect(Self.extends(Self.sent(later), Self.sent(earlier)), "before compaction each live request extends the one before")
            }
            let users = Self.userTexts(liveBodies[cut])
            #expect(users.first?.contains("<previous-session-summary>") == true, "\(users.map { $0.prefix(40) })")
            #expect(!users.contains { $0.contains("Turn 1.") } && users.last?.contains("Turn \(turnIndex).") == true, "\(users.map { $0.prefix(40) })")
            #expect(h.records.contains("compaction"))
            #expect(h.session.messages.filter { $0.role == .hint }.isEmpty, "compaction suppresses redundant cache-reset hint: \(h.rows)")
            #expect(h.rows.contains { $0.hasPrefix("user Turn 1.") }, "UI preserves full history")

            try await h.sendAndWait("Short.")
            try await h.sendAndWait("Shorter.")
            #expect(h.rows.filter { $0 == compactedRow }.count == 1, "one compaction row: the compacted prefix is kept")
            let afterLive = h.script.bodies.filter { !String(decoding: $0, as: UTF8.self).contains("<conversation_records_jsonl>") }.suffix(3).map(Self.sent)
            #expect(Self.extends(afterLive[1], afterLive[0]) && Self.extends(afterLive[2], afterLive[1]), "the requests after compaction keep its prefix")
            #expect(h.databaseRows.messages == 0)
        }
    }

    // MARK: Review Items

    /// Item 8: a package that exists but cannot be opened (another conversation's header) is never replaced by the
    /// database rows: one red error row, sends refused (the message back in the composer), the file left as it is.
    @Test @MainActor
    func `a file that cannot be opened: an error row, no send, nothing written, nothing from the database`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let id = h.conversation.id
            let file = h.store.jsonlURL
            var lines = String(decoding: try Data(contentsOf: file), as: UTF8.self).components(separatedBy: "\n")
            lines[0] = lines[0].replacingOccurrences(of: h.store.conversationId, with: "another-conversation")
            let mismatched = Data(lines.joined(separator: "\n").utf8)
            try mismatched.write(to: file)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-corrupt-legacy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let seeder = try SQLiteTestSeeder(databaseDir: dir)
            try seeder.makeMessage(with: id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "From the database.")
            }
            try seeder.checkpointAndClose()
            let reader = seeder.makeReader()
            let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
            defer {
                AppEnvironment.restoreForTesting(previousEnv)
                try? FileManager.default.removeItem(at: dir)
            }

            await h.reopen()
            let engine = try #require(h.session.engine)
            #expect(engine.openError != nil && engine.store.isClosed)
            let row = try #require(h.session.messages.first)
            #expect(h.session.messages.count == 1 && row.role == .assistant && ReplyErrorDocument.description(in: row.document) != nil, "\(h.rows)")

            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            let finished = h.send("Again.")
            try await ConvTest.waitUntil { finished.value }
            #expect(h.script.bodies.count == 1, "nothing was sent")
            try await ConvTest.waitUntil { ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "Again." }
            h.session.appendNewMessage(role: .hint) { $0.update(\.document, to: "A hint.") }
            h.session.save()
            #expect(try Data(contentsOf: file) == mismatched, "the file is as it was")
            #expect(h.databaseRows.messages == 1, "only the row this test wrote")
        }
    }

    /// Item 10: Duplicate copies the conversation file (attachments included) under the copy's id; no message row.
    @Test @MainActor
    func `duplicate copies the file and writes no message row`() async throws {
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Look.", attachments: [ConvTest.imageAttachment()])
            let copyId = try #require(ConversationManager.shared.duplicateConversation(identifier: h.conversation.id))
            defer { ConversationManager.shared.deleteConversation(identifier: copyId) }
            try await DataAreaQueue.conversation(copyId).perform {}
            let copy = try #require(ConversationManager.shared.conversation(identifier: copyId))
            #expect(copy.title == String(localized: "\(h.conversation.title) Copy"))
            let root = try FDConvSession.packageRoot()
            let store = try FDConvStore.open(conversationId: copyId, creation: copy.creation, root: root)
            #expect(store.contents.header?.id == copyId.lowercased())
            #expect(S.records(store.tree) == h.records && store.contents.lines.count >= h.store.contents.lines.count)
            let names = h.store.tree.entries.flatMap { entry -> [String] in
                guard case let .message(.user(user)) = entry.body else { return [] }
                return user.content.blocks.compactMap { if case let .image(image) = $0 { image.fd?.file } else { nil } }
            }
            #expect(names.count == 1 && names.allSatisfy { store.attachmentData($0) == h.store.attachmentData($0) && store.attachmentData($0) != nil })
            #expect(legacyDB.listMessages(within: copyId).isEmpty)
            let session = ConversationSessionManager.shared.session(for: copyId)
            await session.waitUntilOpen()
            #expect(session.messages.map(S.describe) == h.rows, "\(session.messages.map(S.describe))")
            #expect(legacyDB.listMessages(within: copyId).isEmpty)
        }
    }

    /// Item 11: the conversation list's menu does not open a conversation (which would convert it): no session, no file;
    /// a conversation with a file is read for whether it is empty. Delete removes the file and makes none.
    @Test @MainActor
    func `the list's menu opens no session and makes no file, and delete removes the file`() async throws {
        func titles(_ element: UIMenuElement) -> [String] {
            if let menu = element as? UIMenu { return [menu.title] + menu.children.flatMap(titles) }
            return [(element as? UIAction)?.title ?? ""]
        }
        let controller = UIViewController()
        let view = UIView()
        controller.view.addSubview(view)
        try await S.run(script: Script([])) { h in
            // A conversation with a file, its session closed.
            try await h.sendAndWait("Hello.")
            let package = h.store.packageURL
            ConversationSessionManager.shared.invalidateSession(for: h.conversation.id)
            #expect(FDConvSession.showsMessages(conversationId: h.conversation.id, creation: try #require(ConversationManager.shared.conversation(identifier: h.conversation.id)?.creation)) == true)
            let filed = try #require(ConversationManager.shared.menu(forConversation: h.conversation.id, view: view))
            #expect(titles(filed).contains(String(localized: "Duplicate")))
            #expect(ConversationSessionManager.shared.cachedSession(for: h.conversation.id) == nil)
            ConversationManager.shared.deleteConversation(identifier: h.conversation.id)
            try await DataAreaQueue.conversation(h.conversation.id).perform {}
            #expect(!FileManager.default.fileExists(atPath: package.path))
            #expect(ConversationSessionManager.shared.cachedSession(for: h.conversation.id) == nil)
        }
    }

    /// Item 11: deleting a conversation while a reply is coming in stops it and removes the file; nothing is written
    /// into it afterwards (neither what arrived nor the stop hint).
    @Test @MainActor
    func `deleting a conversation mid-reply removes its file and writes nothing more`() async throws {
        let script = Script([Self.heldText("Hello", then: " world")])
        try await S.run(script: script) { h in
            let package = h.store.packageURL
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Hello") }
            ConversationManager.shared.deleteConversation(identifier: h.conversation.id)
            try await DataAreaQueue.conversation(h.conversation.id).perform {}
            #expect(!FileManager.default.fileExists(atPath: package.path))
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await Task.sleep(for: .milliseconds(200))
            #expect(!FileManager.default.fileExists(atPath: package.path), "nothing wrote the file again")
            #expect(ConversationSessionManager.shared.cachedSession(for: h.conversation.id) == nil)
            #expect(legacyDB.listMessages(within: h.conversation.id).isEmpty)
        }
    }

    /// Item 12: compressing a conversation writes the summary once, whole, when it ends; tool chunks or saves while it
    /// streams write nothing.
    @Test @MainActor
    func `compress: the summary is written once and whole when it ends`() async throws {
        final class Feed: @unchecked Sendable { var continuation: AsyncThrowingStream<ChatResponseChunk, Error>.Continuation? }
        let feed = Feed()
        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { feed.continuation = $0 })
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
                try await ConvTest.waitUntil(timeout: .seconds(30)) { created != nil && feed.continuation != nil }
                let id = try #require(created)
                defer { ConversationManager.shared.deleteConversation(identifier: id) }
                let session = try #require(ConversationSessionManager.shared.cachedSession(for: id))
                func records() -> [String] { session.engine.map { S.records($0.store.tree) } ?? [] }
                func assistants() -> [String] { records().filter { $0.hasPrefix("assistant") } }

                feed.continuation?.yield(.text("Part one"))
                try await ConvTest.waitUntil { session.messages.last?.document == "Part one" }
                for _ in 0 ..< 3 { feed.continuation?.yield(.tool(ToolRequest(name: "noop", args: "{}"))) }
                try await Task.sleep(for: .milliseconds(300))
                #expect(assistants().isEmpty, "not written while it streams: \(records())")
                feed.continuation?.yield(.text(", part two."))
                try await ConvTest.waitUntil { session.messages.last?.document == "Part one, part two." }
                for _ in 0 ..< 3 { feed.continuation?.yield(.tool(ToolRequest(name: "noop", args: "{}"))) }
                try await Task.sleep(for: .milliseconds(300))
                #expect(assistants().isEmpty, "\(records())")
                feed.continuation?.finish()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { outcome != nil }
                if case let .failure(error) = outcome { Issue.record("compress failed: \(error)") }
                _ = try #require(session.engine?.store)
                #expect(assistants() == ["assistant stop Part one, part two."], "\(records())")
                #expect(records().contains { $0.hasPrefix("hint ") })
                #expect(legacyDB.listMessages(within: id).isEmpty)
            }
        }
    }

    /// Item 13: the file read again while a reply comes in, or a change from sync while the send stops, keeps the rows
    /// the send has not written yet.
    @Test @MainActor
    func `a refresh mid-send or while it stops keeps the rows not written yet`() async throws {
        let script = Script([Self.heldText("Hello", then: " world")])
        try await S.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Hello") }
            h.session.refreshContentsFromDatabase()
            #expect(h.rows == ["user Say hello.", "assistant Hello"], "\(h.rows)")
            h.session.cancelCurrentTask {}
            h.session.refreshContentsFromDatabase()
            #expect(h.rows.contains("assistant Hello"), "\(h.rows)")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            let cancelled = InferenceUserCancellationError().localizedDescription
            #expect(h.rows == ["user Say hello.", "assistant Hello", "hint \(cancelled)"], "\(h.rows)")
            #expect(h.records == ["user Say hello.", "assistant aborted Hello", "hint \(cancelled)"], "\(h.records)")
        }
    }
}
