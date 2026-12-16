@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 11's fixes of the review of commit 10 (Ato) in the conversation itself: Delete This And After on a retried
/// reply opens the reply before the retry (H-A); deleting an earlier reply that was edited keeps the version chosen since
/// (M-A); a retried reply stopped mid-stream, then deleted, opens the reply before the retry, its stop hint gone with it
/// (L-1). On the 6.0 path with the development switch on. The files of deleted conversations (L-2, L-3) and the package
/// root are in `FDConvReviewTenFilesTests`.
@Suite(.serialized, .globalAppState)
struct FDConvReviewTenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R8 = FDConvReviewEightTests
    typealias R9 = FDConvReviewNineTests
    typealias St = FDConvStreamingTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness

    /// After the action: the conversation shows `expected` (its messages and replies), `reply` its last reply with the
    /// switcher `versions` (none: no switcher anywhere), in the session and after a reopen (where pi opens the file on
    /// the same branch); then the next message goes on below `reply`, and its request carries the replies `sent`.
    @MainActor
    static func expectTurnOn(_ reply: String, showing expected: [String], versions: [String] = [], sent: [String], _ h: Harness) async throws {
        func check() throws {
            #expect(R9.conversation(h) == expected, "\(h.rows)")
            #expect(try A.versions(h, "assistant \(reply)") == versions, "\(h.rows)")
            if versions.isEmpty { #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty }, "no switcher: \(h.rows)") }
        }
        try check()
        let id = try A.row(h, "assistant \(reply)").objectId
        #expect(h.store.tree.activePath.contains { $0.id == id }, "\(S.records(h.store.tree))")
        h.reopen()
        try check()
        #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

        try await h.sendAndWait("And another.")
        #expect(R9.conversation(h) == expected + ["user And another.", "assistant Next."], "\(h.rows)")
        let next = try A.row(h, "user And another.").objectId
        #expect(R8.messageAbove(next, h) == id, "the new message goes on below \(reply): \(S.records(h.store.tree))")
        let body = try #require(h.script.bodies.last)
        #expect(FDConvCoverageTests.assistantTexts(body) == sent, "\(FDConvCoverageTests.assistantTexts(body))")
    }

    // MARK: H-A: Delete This And After On A Retried Reply

    /// Ato's H-A: a reply A retried as B, then Delete This And After on B. The system record the retry wrote for itself
    /// (with Dynamic System Info every retry writes one) stayed below the message, the newest branch there: the turn
    /// opened on it with no reply and no switcher, a reopen the same, and A could not be reached. Now B's system record
    /// goes with B: A shows without a switcher, after a reopen too, the next message goes on below A, and its request
    /// carries A. Without Dynamic System Info (no system record of B's own) the same.
    @Test(arguments: [true, false]) @MainActor
    func `delete this and after on a retried reply shows the reply before the retry`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            try await A.waitIdle(h)
            #expect(try A.versions(h, "assistant B.") == ["A."])
            let b = try A.row(h, "assistant B.").objectId
            let turnRecord = try #require(h.store.tree.entry(id: b)?.parentId.flatMap { h.store.tree.entry(id: $0) })
            #expect(FDConvStore.isTurnSystemRecord(turnRecord) == dynamicInfo, "the retry wrote a system record of its own: \(S.records(h.store.tree))")

            h.session.deleteCurrentAndAfter(messageIdentifier: b)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            if dynamicInfo { #expect(h.store.tree.entry(id: turnRecord.id)?.isErased == true, "B's system record goes: \(A.liveRecords(h))") }
            #expect(A.liveRecords(h).filter { $0.hasPrefix("assistant") } == ["assistant stop A."], "\(A.liveRecords(h))")
            try await Self.expectTurnOn("A.", showing: ["user Name a fruit.", "assistant A."], sent: ["A."], h)
        }
    }

    /// H-A, the other way in: an earlier reply edited before the retry, so the retry's branch starts with the edit carried
    /// to it (then, with Dynamic System Info, its system record, and the hint that the earlier messages changed). Delete
    /// This And After on the retry left a branch that shows nothing below the message (a select under the carried edit,
    /// or the system record), which the turn opened on. Now the reply before the retry shows, the earlier reply still
    /// edited, after a reopen too, and the next message goes on below it with both in its request.
    @Test(arguments: [true, false]) @MainActor
    func `delete this and after on a retry made after an earlier edit shows the reply before the retry`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Two again.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            h.session.update(messageIdentifier: try A.row(h, "assistant One.").objectId, content: "One, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant One, edited.") }
            try await A.waitIdle(h)
            h.session.retry(byClearAfter: try A.row(h, "assistant Two.").objectId)
            try await A.waitIdle(h)
            #expect(try A.versions(h, "assistant Two again.") == ["Two."])
            let retried = try A.row(h, "assistant Two again.").objectId
            let second = try A.row(h, "user Second.").objectId
            let carried = try #require(h.store.tree.activePath.first { $0.parentId == second })
            #expect(R9.isEdit(carried), "the retry's branch starts with the edit carried to it: \(S.records(h.store.tree))")

            h.session.deleteCurrentAndAfter(messageIdentifier: retried)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == retried } }
            try await A.waitIdle(h)
            try await Self.expectTurnOn(
                "Two.", showing: ["user First.", "assistant One, edited.", "user Second.", "assistant Two."], sent: ["One, edited.", "Two."], h,
            )
        }
    }

    /// No regression: Delete This And After on a reply that was not retried, mid-conversation. The reply and everything
    /// after it go (its turn's system record too, as nothing is left below it), the message it answered ends the
    /// conversation, after a reopen too, and the next message goes on below that message.
    @Test @MainActor
    func `delete this and after on a reply not retried ends the conversation at its message`() async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Three.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: true, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            try await h.sendAndWait("Third.")
            let expected = ["user First.", "assistant One.", "user Second."]
            h.session.deleteCurrentAndAfter(messageIdentifier: try A.row(h, "assistant Two.").objectId)
            try await ConvTest.waitUntil { R9.conversation(h) == expected }
            try await A.waitIdle(h)
            #expect(A.liveRecords(h).filter { !$0.hasPrefix("system") } == ["user First.", "assistant stop One.", "user Second."], "\(A.liveRecords(h))")
            #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty })
            h.reopen()
            #expect(R9.conversation(h) == expected, "\(h.rows)")
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("And another.")
            #expect(R9.conversation(h) == expected + ["user And another.", "assistant Next."], "\(h.rows)")
            let second = try A.row(h, "user Second.").objectId
            #expect(R8.messageAbove(try A.row(h, "user And another.").objectId, h) == second, "\(S.records(h.store.tree))")
            let body = try #require(h.script.bodies.last)
            #expect(FDConvCoverageTests.assistantTexts(body) == ["One."], "\(FDConvCoverageTests.assistantTexts(body))")
            #expect(A.userTexts(body).count == 3, "\(A.userTexts(body))")
        }
    }

    // MARK: M-A: An Earlier Reply Deleted After An Edit And A Switch

    /// Ato's M-A: two turns, the second retried; the first reply edited (its edit hangs below the retry, the reply shown
    /// then); the other version chosen in the switcher, then the retry again (its select hangs below the edit); then the
    /// first reply deleted. The walk down from the edit of the deleted reply took that select, and the turn opened on the
    /// other version. Now the edit goes and the select stays: the retry still shows, with its switcher, after a reopen
    /// too, and the next message goes on below it.
    @Test(arguments: [true, false]) @MainActor
    func `deleting an edited earlier reply keeps the version chosen since`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Two again.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            h.session.retry(byClearAfter: try A.row(h, "assistant Two.").objectId)
            try await A.waitIdle(h)
            let one = try A.row(h, "assistant One.").objectId
            h.session.update(messageIdentifier: one, content: "One, edited.")
            try await ConvTest.waitUntil { h.rows.contains("assistant One, edited.") }
            try await A.waitIdle(h)
            let edit = try #require(h.store.tree.entries.last { R9.isEdit($0) && !$0.isErased })
            let retried = try A.row(h, "assistant Two again.")
            #expect(h.store.tree.path(to: edit.id).contains { $0.id == retried.objectId }, "the edit hangs below the retry: \(S.records(h.store.tree))")

            let versionTwo = try #require(h.session.previousVersions(of: retried).first { $0.document == "Two." })
            h.session.restorePreviousVersion(id: versionTwo.id, for: retried.objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant Two.") }
            let shownTwo = try A.row(h, "assistant Two.")
            let versionAgain = try #require(h.session.previousVersions(of: shownTwo).first { $0.document == "Two again." })
            h.session.restorePreviousVersion(id: versionAgain.id, for: shownTwo.objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant Two again.") }
            try await A.waitIdle(h)
            let select = try #require(h.store.tree.entries.last { FDConvStore.isSelect($0) })
            #expect(select.parentId == edit.id, "the select hangs below the edit: \(S.records(h.store.tree))")

            h.session.delete(messageIdentifier: one)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == one } }
            try await A.waitIdle(h)
            #expect(R9.liveEdits(of: one, h) == 0, "the edit of the deleted reply goes: \(S.records(h.store.tree))")
            #expect(h.store.tree.entry(id: select.id)?.isErased == false, "the select below it stays")
            try await Self.expectTurnOn(
                "Two again.", showing: ["user First.", "user Second.", "assistant Two again."], versions: ["Two."], sent: ["Two again."], h,
            )
        }
    }

    // MARK: L-1: A Retry Stopped Mid-Stream, Then Deleted

    /// Ato's L-1: a reply A retried as B, B stopped mid-stream (B kept as it arrived, the stop hint below it), then B
    /// deleted. The hint stayed and was all B's branch showed: the turn opened on it, and A could not be reached. Now the
    /// hint goes with B, as another reply of the turn is there to show (and B's system record with them): A shows without
    /// the hint and without a switcher, after a reopen too, and the next message goes on below A.
    @Test(arguments: [true, false]) @MainActor
    func `a retry stopped mid-stream and deleted shows the reply before the retry`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .held(St.partial, then: St.rest), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            try await St.waitForPartial(h)
            h.session.cancelCurrentTask {}
            let cancelled = InferenceUserCancellationError().localizedDescription
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("hint \(cancelled)") }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Name a fruit.", "assistant Partial", "hint \(cancelled)"], "\(h.rows)")
            #expect(try A.versions(h, "assistant Partial") == ["A."])
            let partial = try A.row(h, "assistant Partial").objectId
            let turnRecord = try #require(h.store.tree.entry(id: partial)?.parentId.flatMap { h.store.tree.entry(id: $0) })

            h.session.delete(messageIdentifier: partial)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == partial } }
            try await A.waitIdle(h)
            #expect(!h.rows.contains { $0.hasPrefix("hint") }, "\(h.rows)")
            #expect(!A.liveRecords(h).contains { $0.hasPrefix("hint") }, "the stop hint goes with the reply: \(A.liveRecords(h))")
            if dynamicInfo { #expect(h.store.tree.entry(id: turnRecord.id)?.isErased == true, "B's system record goes: \(A.liveRecords(h))") }
            try await Self.expectTurnOn("A.", showing: ["user Name a fruit.", "assistant A."], sent: ["A."], h)
        }
    }

    /// No regression, as today: the only reply of a turn, stopped mid-stream, then deleted. No other reply of the turn is
    /// there to show, and today's path keeps the hint row after a deleted message: the stop hint stays, after a reopen
    /// too, and the next message goes on below it.
    @Test @MainActor
    func `the only reply of a turn stopped and deleted leaves the stop hint, as today`() async throws {
        let script = Script([.held(St.partial, then: St.rest), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: true, script: script) { h in
            let finished = h.send("Name a fruit.")
            try await St.waitForPartial(h)
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            let cancelled = InferenceUserCancellationError().localizedDescription
            #expect(h.rows == ["user Name a fruit.", "assistant Partial", "hint \(cancelled)"], "\(h.rows)")
            let partial = try A.row(h, "assistant Partial").objectId

            h.session.delete(messageIdentifier: partial)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == partial } }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Name a fruit.", "hint \(cancelled)"], "\(h.rows)")
            h.reopen()
            #expect(h.rows == ["user Name a fruit.", "hint \(cancelled)"], "\(h.rows)")
            try await h.sendAndWait("And another.")
            #expect(Array(h.rows.prefix(2)) == ["user Name a fruit.", "hint \(cancelled)"], "\(h.rows)")
            #expect(R9.conversation(h) == ["user Name a fruit.", "user And another.", "assistant Next."], "\(h.rows)")
        }
    }

    // MARK: L-1 In The File

    static func hint(_ id: String, parent: String, _ text: String) -> FDConvStore.Record {
        FDConvStore.Record(id: id, parentId: parent, body: .custom(customType: ConversationFileFormat.CustomType.hint, data: .object(["text": .string(text)])))
    }

    static func turnSystem(_ id: String, parent: String) -> FDConvStore.Record {
        FDConvStore.Record(id: id, parentId: parent, body: .message(.system(PISystemMessage(content: .text(""), sections: ["runtime": .string("now")], timestamp: 0))))
    }

    /// A store of its own holding `records`.
    static func withStore(_ records: [FDConvStore.Record], _ body: (FDConvStore) throws -> Void) throws {
        let root = try Store.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store.open(root)
        try store.append(records)
        try body(store)
    }

    /// Deletes `id` as the session does (`FDConvSession.delete`), with the records it leaves behind (the calls of those
    /// taken out too); returns those.
    @discardableResult
    static func delete(_ id: String, in store: FDConvStore) throws -> Set<String> {
        let left = store.recordsLeftBehind(erasing: [id])
        try store.erase(left.union([id]), dropToolCalls: left)
        return left
    }

    /// The live records of the active branch, selects left out.
    static func shown(_ store: FDConvStore) -> [String] {
        store.tree.activePath.filter { !$0.isErased && !FDConvStore.isSelect($0) }.map(\.id)
    }

    /// L-1 in the file: every hint is the same record (`flowdown.hint`), whatever it says (the tool round limit, a model
    /// that cannot run, a stop): below a deleted version with another version beside it, the hints go, with the select
    /// below them and the version's system record, and the turn opens on the other version.
    @Test
    func `hints below a deleted version go with it, whatever they say`() throws {
        let select = FDConvStore.select(under: "h2")
        try Self.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Self.turnSystem("s2", parent: "u1"),
            Store.record(T.assistant("b1", parent: "s2", ms: 0, text: "retry")),
            Self.hint("h1", parent: "b1", KWWKToolBridge.roundLimitHint),
            Self.hint("h2", parent: "h1", FDConvSession.unsupportedModelNotice),
            select,
        ]) { store in
            #expect(store.tree.branches(at: "u1").map(\.entryId) == ["a1", "s2"])
            #expect(Self.shown(store) == ["u1", "s2", "b1", "h1", "h2"])
            let left = try Self.delete("b1", in: store)
            #expect(left == ["s2", "h1", "h2", select.id], "\(left)")
            #expect(store.tree.branches(at: "u1").map(\.entryId) == ["a1"])
            #expect(Self.shown(store) == ["u1", "a1"], "\(Self.shown(store))")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        }
    }

    /// The hints that stay (as today, where a hint row after a deleted message stays): one the conversation went on after
    /// (a message below it), those of the only reply of a turn, and one below a user message nothing replied to.
    @Test
    func `a hint the conversation went on after, of the only reply, or of a message, stays`() throws {
        try Self.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
            Self.hint("h1", parent: "b1", "Stopped."),
            Store.record(M.message("u2", parent: "h1", ms: 0, text: "more")),
        ]) { store throws in
            #expect(try Self.delete("b1", in: store).isEmpty)
            #expect(Self.shown(store) == ["u1", "h1", "u2"], "\(Self.shown(store))")
        }
        try Self.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Self.turnSystem("s1", parent: "u1"),
            Store.record(T.assistant("b1", parent: "s1", ms: 0, text: "partial")),
            Self.hint("h1", parent: "b1", "Stopped."),
        ]) { store throws in
            #expect(try Self.delete("b1", in: store).isEmpty)
            #expect(Self.shown(store) == ["u1", "s1", "h1"], "\(Self.shown(store))")
        }
        try Self.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "failed")),
            Self.hint("h1", parent: "u2", "Private Cloud Compute failed."),
        ]) { store throws in
            #expect(try Self.delete("u2", in: store).isEmpty)
            #expect(Self.shown(store) == ["u1", "a1", "h1"], "\(Self.shown(store))")
        }
    }
}
