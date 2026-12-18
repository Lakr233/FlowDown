@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 16's fixes of the PM's review of commit 15 (msg 5440), with the decisions of msg 5439 kept. A single Delete
/// ends where Delete This And After does, below the deepest record of the branch shown that still shows: a reply
/// deleted below a version picked in a turn above leaves that version open (Medium A). The version rule opens the
/// version shown before when it still is one (Low B). And the cases the review asked to cover (Low C): the turn above
/// kept with a newer retry with no reply row beside it, a single Delete that stays on its branch writing nothing,
/// Delete This And After after a hint writing one select at most, and the decision that only the edits of the branch
/// deleted are written again (5439, 2). Every session test runs with Dynamic System Info on and off. On the 6.0 path
/// with the development switch on.
@Suite(.serialized, .globalAppState)
struct FDConvReviewFifteenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R8 = FDConvReviewEightTests
    typealias R9 = FDConvReviewNineTests
    typealias R10 = FDConvReviewTenTests
    typealias E = FDConvReviewElevenTests
    typealias R12 = FDConvReviewTwelveTests
    typealias R13 = FDConvReviewThirteenTests
    typealias R14 = FDConvReviewFourteenTests
    typealias St = FDConvStreamingTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness
    typealias Way = FDConvReviewElevenTests.Way

    /// The ids of the file's live records.
    static func live(_ store: FDConvStore) -> Set<String> {
        Set(store.tree.entries.filter { !$0.isErased }.map(\.id))
    }

    /// The ids of the file's selects.
    @MainActor
    static func selects(_ h: Harness) -> Set<String> {
        Set(h.store.tree.entries.filter(FDConvStore.isSelect).map(\.id))
    }

    // MARK: Medium A: A Reply Deleted Below A Version Picked In A Turn Above

    /// The PM's Medium A in the file: `u1 ─ a1 ─ u2 ─ x2`, then `u1 ─ b1` (newer), then a1's branch picked (a select
    /// under x2). x2 deleted: with a single Delete, the select went with it and the tree opened b1, so turn 1 changed and
    /// u2 was hidden, while Delete This And After ended at u2. Now both end at u2 on a1's branch, with one select, under
    /// u2, and the switcher on a1 listing b1; after a reopen the same.
    @Test(arguments: Way.allCases)
    func `a reply deleted below a version picked in a turn above keeps that version`(way: Way) throws {
        try R14.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("x2", parent: "u2", ms: 0, text: "two")),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
        ]) { store, root throws in
            #expect(R10.shown(store) == ["u1", "b1"], "\(way): \(R10.shown(store))")
            try store.select(leaf: "x2")
            #expect(R10.shown(store) == ["u1", "a1", "u2", "x2"], "\(way): \(R10.shown(store))")
            let written = try R14.selectsWritten(store) { try R14.delete("x2", way, in: store) }
            #expect(R10.shown(store) == ["u1", "a1", "u2"], "\(way): \(R10.shown(store))")
            #expect(written == ["u2"], "\(way): \(written)")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["a1"]?.map { $0["document"] as? String } == ["retry"], "\(way)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
            let reopened = try Store.open(root)
            #expect(R10.shown(reopened) == ["u1", "a1", "u2"], "\(way): \(R10.shown(reopened))")
        }
    }

    /// What stands beside the version picked in the turn above.
    enum Sibling: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// "One." retried ("Three."), then "One." picked in the switcher.
        case retry
        /// "Second." sent again with Redo (Edit) ("Second, again.", answered "Three."), then "Two." picked.
        case redo

        var testDescription: String { self == .retry ? "a retry of the reply above" : "a Redo (Edit) of the message" }
    }

    /// The PM's Medium A in the session: "First." answered "One.", "Second." answered "Two."; "One." retried ("Three.")
    /// and "One." picked in the switcher, or "Second." sent again with Redo (Edit) and "Two." picked; the rows are First.
    /// / One. / Second. / Two. "Two." deleted with Delete: the turn above switched (First. / Three., or the Redo's
    /// branch) and "Second." was hidden. Now the rows are First. / One. / Second., as Delete This And After gives, after a
    /// reopen too, and the next message goes below "Second.".
    @Test(arguments: Sibling.allCases, [true, false]) @MainActor
    func `deleting the last reply below a version picked in the turn above keeps that version`(sibling: Sibling, dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Three.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            switch sibling {
            case .retry:
                h.session.retry(byClearAfter: try A.row(h, "assistant One.").objectId)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Three.") && h.session.currentTask == nil }
                try await A.waitIdle(h)
                #expect(R9.conversation(h) == ["user First.", "assistant Three."], "\(h.rows)")
            case .redo:
                let second = try A.row(h, "user Second.").objectId
                h.session.noteResending(second)
                h.session.deleteCurrentAndAfter(messageIdentifier: second)
                try await ConvTest.waitUntil { R9.conversation(h) == ["user First.", "assistant One."] }
                try await h.sendAndWait("Second, again.")
                #expect(R9.conversation(h) == ["user First.", "assistant One.", "user Second, again.", "assistant Three."], "\(h.rows)")
            }
            let three = try A.row(h, "assistant Three.")
            let versions = h.session.previousVersions(of: three)
            #expect(versions.map(\.document) == [sibling == .retry ? "One." : "Two."], "\(versions)")
            h.session.restorePreviousVersion(id: try #require(versions.first).id, for: three.objectId)
            let picked = ["user First.", "assistant One.", "user Second.", "assistant Two."]
            try await ConvTest.waitUntil { R9.conversation(h) == picked }
            try await A.waitIdle(h)

            let two = try A.row(h, "assistant Two.").objectId
            h.session.delete(messageIdentifier: two)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == two } }
            try await A.waitIdle(h)
            let expected = ["user First.", "assistant One.", "user Second."]
            #expect(R9.conversation(h) == expected, "the turn above stays: \(h.rows)")
            if sibling == .retry { #expect(try A.versions(h, "assistant One.") == ["Three."], "\(h.rows)") }
            await h.reopen()
            #expect(R9.conversation(h) == expected, "\(h.rows)")
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("And another.")
            #expect(R9.conversation(h) == expected + ["user And another.", "assistant Next."], "\(h.rows)")
            let second = try A.row(h, "user Second.").objectId
            #expect(R8.messageAbove(try A.row(h, "user And another.").objectId, h) == second, "\(S.records(h.store.tree))")
            let body = try #require(h.script.bodies.last)
            #expect(FDConvCoverageTests.assistantTexts(body) == ["One."], "\(FDConvCoverageTests.assistantTexts(body))")
        }
    }

    // MARK: Low C: The Turn Above With A Newer Retry With No Reply Row Beside It

    /// The review's case (commit 15 fixed it by accident; commit 14 opened C): `u1 ─ a1 ─ u2 ─ x2`; a newer retry C with
    /// no reply row, `u1 ─ s2 ─ c2 ─ r2 ─ h2`; a retry B, `u1 ─ s3 ─ b3`. b3 deleted: its version goes, the turn opens a1's
    /// branch (C shows only tool rows), with a select under x2. Then x2 deleted, the select with it: turn 1 stays on a1
    /// and the conversation ends at u2, with exactly one select, under u2.
    @Test
    func `a reply deleted below the version the rule opened keeps the turn above`() throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("x2", parent: "u2", ms: 0, text: "two")),
            R10.turnSystem("s2", parent: "u1"),
            E.calls("c2", parent: "s2", "call_2"),
            Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")),
            R10.hint("h2", parent: "r2", "Stopped."),
            R10.turnSystem("s3", parent: "u1"),
            Store.record(T.assistant("b3", parent: "s3", ms: 0, text: "retry")),
        ]) { store throws in
            #expect(R10.shown(store) == ["u1", "s3", "b3"], "\(R10.shown(store))")
            let selects = R14.selects(store)
            let first = try R14.selectsWritten(store) {
                let left = try R10.delete("b3", in: store)
                #expect(left == ["s3"], "\(left.sorted())")
            }
            #expect(R10.shown(store) == ["u1", "a1", "u2", "x2"], "\(R10.shown(store))")
            #expect(first == ["x2"], "\(first)")
            let picked = R14.selects(store).subtracting(selects)
            let written = try R14.selectsWritten(store) {
                let left = try R10.delete("x2", in: store)
                #expect(left == picked, "the select under x2 goes with it: \(left.sorted())")
            }
            #expect(R10.shown(store) == ["u1", "a1", "u2"], "\(R10.shown(store))")
            #expect(written == ["u2"], "\(written)")
            for id in ["s2", "c2", "r2", "h2"] { #expect(store.tree.entry(id: id)?.isErased == false, "C's \(id) stays") }
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        }
    }

    // MARK: Low C: A Single Delete That Stays On Its Branch Writes Nothing

    /// The review's case: `u1 ─ a1 ─ (a1 edited) ─ u2 ─ a2 ─ u3 ─ a3 ─ (u1 edited)`, the edits shown. a2 deleted (the
    /// conversation goes on below it), then a3 (u1's edit below it stays, as u1 does): each time the file holds the same
    /// lines, the live records are those before less the one erased, no edit and no select is written, and the edits
    /// still show.
    @Test
    func `a single Delete that stays on its branch writes nothing`() throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
        ]) { store throws in
            let edit = try store.editMessage("a1", text: "first, edited")
            try store.append([
                Store.record(M.message("u2", parent: edit.id, ms: 0, text: "more")),
                Store.record(T.assistant("a2", parent: "u2", ms: 0, text: "second")),
                Store.record(M.message("u3", parent: "a2", ms: 0, text: "again")),
                Store.record(T.assistant("a3", parent: "u3", ms: 0, text: "third")),
            ])
            _ = try store.editMessage("u1", text: "q, edited")
            for id in ["a2", "a3"] {
                let lines = store.contents.lines.count
                let before = Self.live(store)
                #expect(try R10.delete(id, in: store).isEmpty, "\(id)")
                #expect(store.contents.lines.count == lines, "nothing written: \(id)")
                #expect(Self.live(store) == before.subtracting([id]), "\(id): \(before.subtracting(Self.live(store)).sorted())")
                #expect(R13.shownText("a1", store) == "first, edited" && R13.shownText("u1", store) == "q, edited", "\(id)")
            }
            #expect(R13.messages(store) == ["u1", "a1", "u2", "u3"], "\(R13.messages(store))")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        }
    }

    // MARK: Low C: Delete This And After After A Hint Writes One Select At Most

    /// The review's case, in the session (`FDConvSession.deleteCurrentAndAfter` erases the hints right before the
    /// message first, `store.erase`, which keeps pi's last line with a select of its own when it must): "Name a fruit."
    /// answered A, retried and stopped mid-stream (its partial reply and the stop hint), "Another fruit." answered; the
    /// partial deleted or not; then Delete This And After on "Another fruit.", the stop hint right before it. At most one
    /// select is written in all, under the branch the conversation ends on.
    @Test(arguments: [true, false], [true, false]) @MainActor
    func `Delete This And After on a message after a hint writes one select at most`(partialDeleted: Bool, dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .held(St.partial, then: St.rest), .stream(Script.text("Two.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            try await St.waitForPartial(h)
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("hint \(R12.cancelled)") }
            try await A.waitIdle(h)
            try await h.sendAndWait("Another fruit.")
            if partialDeleted {
                let partial = try A.row(h, "assistant Partial").objectId
                h.session.delete(messageIdentifier: partial)
                try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == partial } }
                try await A.waitIdle(h)
            }
            let shown = ["user Name a fruit."] + (partialDeleted ? [] : ["assistant Partial"])
            #expect(h.rows == shown + ["hint \(R12.cancelled)", "user Another fruit.", "assistant Two."], "\(h.rows)")

            let before = Self.selects(h)
            let another = try A.row(h, "user Another fruit.").objectId
            h.session.deleteCurrentAndAfter(messageIdentifier: another)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == another } }
            try await A.waitIdle(h)
            let expected = partialDeleted ? ["user Name a fruit.", "assistant A."] : shown
            #expect(R9.conversation(h) == expected, "\(h.rows)")
            let written = Self.selects(h).subtracting(before)
            #expect(written.count <= 1, "\(S.records(h.store.tree))")
            for id in written {
                let parent = h.store.tree.entry(id: id)?.parentId
                #expect(h.store.tree.activePath.contains { $0.id == parent }, "the select keeps the branch shown: \(S.records(h.store.tree))")
            }
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))
        }
    }

    // MARK: Decided (5439, 2): Only The Edits Of The Branch Deleted Are Written Again

    /// The PM's decision 2 of msg 5439, recorded: `u0 ─ a0 ─ u1 ─ a1`, a0 edited while a1 shows (the edit hangs below
    /// a1), then `u1 ─ b1` (newer, written beside a1 without the edit: a0 shows its own text there). b1 deleted (either
    /// way): A opens and a0 shows A's own edit; no edit is written, none with a0's own text.
    @Test(arguments: Way.allCases)
    func `a message unedited on the branch deleted shows the edit of the branch that opens`(way: Way) throws {
        try R10.withStore([
            Store.record(M.message("u0", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a0", parent: "u0", ms: 0, text: "first")),
            Store.record(M.message("u1", parent: "a0", ms: 0, text: "more")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "second")),
        ]) { store throws in
            let edit = try store.editMessage("a0", text: "edited on A")
            try store.append(Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")))
            #expect(R13.messages(store) == ["u0", "a0", "u1", "b1"], "\(way): \(R13.messages(store))")
            #expect(R13.shownText("a0", store) == "first", "\(way)")
            try R14.delete("b1", way, in: store)
            #expect(R13.messages(store) == ["u0", "a0", "u1", "a1"], "\(way): \(R13.messages(store))")
            #expect(R13.shownText("a0", store) == "edited on A", "\(way)")
            #expect(R13.liveEdits(of: "a0", store).map(\.id) == [edit.id], "no edit written: \(way)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
        }
    }

    // MARK: Low B: The Version Shown Before Opens

    /// The PM's Low B, a shape a merge can leave (two replies below one system record of a turn, written on two
    /// devices): `u1 ─ a1`; `u1 ─ s2 ─ x2`; a newer version `u1 ─ n1`; a newer retry C with no reply row, `u1 ─ s3 ─ c3 ─
    /// r3 ─ h3`; then `s2 ─ y2`, the newest, shown. y2 deleted: s2's branch keeps x2, but the tree opens C, so the rule
    /// applies, and it opened the newest version, n1. Now it opens the version shown before, s2's, at x2.
    @Test
    func `the rule opens the version shown before when it still is one`() throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            Store.record(T.assistant("x2", parent: "s2", ms: 0, text: "kept")),
            Store.record(T.assistant("n1", parent: "u1", ms: 0, text: "newer")),
            R10.turnSystem("s3", parent: "u1"),
            E.calls("c3", parent: "s3", "call_3"),
            Store.record(T.result("r3", parent: "c3", ms: 0, call: "call_3")),
            R10.hint("h3", parent: "r3", "Stopped."),
            Store.record(T.assistant("y2", parent: "s2", ms: 0, text: "shown")),
        ]) { store throws in
            #expect(R10.shown(store) == ["u1", "s2", "y2"], "\(R10.shown(store))")
            #expect(store.tree.branches(at: "u1").map(\.entryId) == ["a1", "s2", "n1", "s3"])
            let written = try R14.selectsWritten(store) {
                let left = try R10.delete("y2", in: store)
                #expect(left.isEmpty, "\(left.sorted())")
            }
            #expect(R10.shown(store) == ["u1", "s2", "x2"], "\(R10.shown(store))")
            #expect(written == ["x2"], "\(written)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        }
    }
}
