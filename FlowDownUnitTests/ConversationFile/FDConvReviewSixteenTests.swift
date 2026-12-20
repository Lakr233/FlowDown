@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Commit 17's fix of the PM's review of commit 16 (msg 5459), and the tests it asked for. A delete never ends the
/// conversation at a reply that is hidden with nothing below it that shows (a reply whose calls have no results, kept
/// or erased), for Delete and Delete This And After alike (Low 1). Medium A within one turn, the message deleted after
/// it, a converted conversation, and an edit made after the version was picked (Low 2). In the file, as the session's
/// two menu actions reach it.
@Suite
struct FDConvReviewSixteenTests {
    typealias R10 = FDConvReviewTenTests
    typealias R13 = FDConvReviewThirteenTests
    typealias R14 = FDConvReviewFourteenTests
    typealias E = FDConvReviewElevenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Way = FDConvReviewElevenTests.Way

    /// The selects of the file hanging under `id`.
    static func selects(under id: String, _ store: FDConvStore) -> [String] {
        store.tree.entries.filter { FDConvStore.isSelect($0) && !$0.isErased && $0.parentId == id }.map(\.id)
    }

    // MARK: Low 1: A Reply Hidden With Nothing Below It Is Not Where A Delete Ends

    /// The PM's Low 1, first shape: `u1 ─ a1 ─ u2 ─ x2`, x2 a reply with text and a tool call that has no result (an
    /// interrupted reply written mid-tools, the app then killed), nothing below it. x2 deleted: its version stays (the
    /// turn has no other), so a single Delete keeps its call, and the erased x2 still counted as shown: the conversation
    /// ended at x2 itself, with a select under it, and the next message would have gone below it, its call on pi's path
    /// with no result. Now it ends at u2, as commit 15 did, and nothing is written. With `hint`, a stop hint below x2:
    /// x2 deleted first (the hint stays, below the erased x2 keeping its call), then the hint, either way (Delete This
    /// And After stopped at the erased x2 the same way).
    @Test(arguments: Way.allCases, [false, true])
    func `a reply whose calls have no result, deleted, ends at the message above`(way: Way, hint: Bool) throws {
        try R14.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("x2", parent: "u2", ms: 0, text: "two", calls: ["call_2"])),
        ] + (hint ? [R10.hint("h2", parent: "x2", "Stopped.")] : [])) { store, root throws in
            #expect(R10.shown(store) == ["u1", "a1", "u2", "x2"] + (hint ? ["h2"] : []), "\(way): \(R10.shown(store))")
            if hint {
                #expect(try R10.delete("x2", in: store).isEmpty, "\(way)")
                #expect(R10.shown(store) == ["u1", "a1", "u2", "h2"], "\(way): \(R10.shown(store))")
            }
            let target = hint ? "h2" : "x2"
            let written = try R14.selectsWritten(store) { try R14.delete(target, way, in: store) }
            #expect(R10.shown(store) == ["u1", "a1", "u2"], "\(way): \(R10.shown(store))")
            #expect(store.tree.activeLeafId == "u2", "the next message goes below u2: \(way): \(String(describing: store.tree.activeLeafId))")
            #expect(written.isEmpty, "\(way): \(written)")
            #expect(Self.selects(under: "x2", store).isEmpty, "\(way)")
            #expect(store.tree.entry(id: "x2")?.isErased == true, "\(way)")
            if way == .delete, !hint {
                #expect(store.tree.entry(id: "x2").map(ConversationTree.keepsToolCalls) == true, "its version stays, so it keeps its call")
            }
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
            let reopened = try Store.open(root)
            #expect(R10.shown(reopened) == ["u1", "a1", "u2"], "\(way): \(R10.shown(reopened))")
            #expect(reopened.tree.activeLeafId == "u2", "\(way)")
        }
    }

    /// The PM's Low 1, second shape: `u1 ─ a1` (A), then a retry stopped after its tool call, before any result: a reply
    /// with only the call, hidden, and the stop hint below it, `u1 ─ c2 ─ h2`; the turn shows the hint. The hint deleted,
    /// either way: the hidden c2 counted as shown, the conversation ended there with a select under it, and that branch,
    /// showing nothing, opened instead of A. Now A opens, as commit 15 did, with one select, under a1 (the erased hint is
    /// the file's last line: pi opens the same branch, decision 1 of msg 5439). With `edit`, the user's message rewritten
    /// while the hint showed (the edit hangs below the hint and stays): an edit below c2 is no reason to end there either
    /// (the leaf below c2 is then the edit, but the branch shows nothing below u1); the message still shows its edit.
    /// Since commit 18, c2 goes with the hint, its call with it (PM msgs 5466 and 5468: the retry shows nothing in its
    /// turn; the version rule, with Dynamic System Info on and off, in `FDConvReviewSeventeenTests`).
    @Test(arguments: Way.allCases, [false, true])
    func `the stop hint of a retry with only a tool call, deleted, opens the version beside it`(way: Way, edit: Bool) throws {
        try R14.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            E.calls("c2", parent: "u1", "call_2"),
            R10.hint("h2", parent: "c2", "Stopped."),
        ]) { store, root throws in
            #expect(R10.shown(store) == ["u1", "c2", "h2"], "\(way): \(R10.shown(store))")
            if edit { _ = try store.editMessage("u1", text: "q, edited") }
            let written = try R14.selectsWritten(store) { try R14.delete("h2", way, in: store) }
            #expect(R13.messages(store) == ["u1", "a1"], "\(way), edit \(edit): \(R13.messages(store))")
            #expect(Self.selects(under: "c2", store).isEmpty, "\(way), edit \(edit)")
            #expect(written.count <= 1, "\(way), edit \(edit): \(written)")
            for parent in written {
                #expect(store.tree.activePath.contains { $0.id == parent }, "\(way), edit \(edit): \(written)")
            }
            if edit {
                #expect(R13.shownText("u1", store) == "q, edited", "\(way)")
                #expect(R14.shownEdits(of: "u1", store).count == 1, "\(way)")
            } else {
                #expect(written == ["a1"], "\(way): \(written)")
            }
            #expect(store.tree.entry(id: "c2")?.isErased == true, "c2 goes with the hint (PM msgs 5466, 5468)")
            #expect(store.tree.entry(id: "c2").map(ConversationTree.isInContext) == false, "its call goes with it")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty, "\(way), edit \(edit)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way), edit \(edit)")
            let reopened = try Store.open(root)
            #expect(R13.messages(reopened) == ["u1", "a1"], "\(way), edit \(edit): \(R13.messages(reopened))")
        }
    }

    // MARK: Low 2: Medium A Within One Turn

    /// The review's first test: an older version picked that holds two reply rows, `u2 ─ x2a ─ r2 ─ x2b` (a reply that
    /// called a tool, its result, the reply after it), with a newer version y2 beside it, then x2b deleted. Commit 15
    /// opened y2; the conversation stays on x2a's version, at its result, with one select, under r2, and the switcher
    /// listing y2.
    @Test(arguments: Way.allCases)
    func `a reply deleted in a version picked keeps the version`(way: Way) throws {
        try R14.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("x2a", parent: "u2", ms: 0, text: "looking", calls: ["call_2"])),
            Store.record(T.result("r2", parent: "x2a", ms: 0, call: "call_2")),
            Store.record(T.assistant("x2b", parent: "r2", ms: 0, text: "found")),
            Store.record(T.assistant("y2", parent: "u2", ms: 0, text: "newer")),
        ]) { store, root throws in
            #expect(R10.shown(store) == ["u1", "a1", "u2", "y2"], "\(way): \(R10.shown(store))")
            try store.select(leaf: "x2b")
            #expect(R10.shown(store) == ["u1", "a1", "u2", "x2a", "r2", "x2b"], "\(way): \(R10.shown(store))")
            let written = try R14.selectsWritten(store) { try R14.delete("x2b", way, in: store) }
            #expect(R10.shown(store) == ["u1", "a1", "u2", "x2a", "r2"], "\(way): \(R10.shown(store))")
            #expect(written == ["r2"], "\(way): \(written)")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["x2a"]?.map { $0["document"] as? String } == ["newer"], "\(way)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
            let reopened = try Store.open(root)
            #expect(R10.shown(reopened) == ["u1", "a1", "u2", "x2a", "r2"], "\(way): \(R10.shown(reopened))")
        }
    }

    // MARK: Low 2: The Message Deleted After Medium A

    /// The review's second test: Medium A's shape (`u1 ─ a1 ─ u2 ─ x2`, a newer `u1 ─ b1`, a1's branch picked), x2
    /// deleted, so u2 shows alone with the select under it; then u2 deleted. Commit 15 opened b1; turn 1 stays on a1, with
    /// one select, under a1, and the switcher listing b1.
    @Test(arguments: Way.allCases)
    func `the message left alone after Medium A, deleted, keeps the version above`(way: Way) throws {
        try R14.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("x2", parent: "u2", ms: 0, text: "two")),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
        ]) { store, root throws in
            try store.select(leaf: "x2")
            let first = try R14.selectsWritten(store) { try R10.delete("x2", in: store) }
            #expect(R10.shown(store) == ["u1", "a1", "u2"], "\(way): \(R10.shown(store))")
            #expect(first == ["u2"], "\(way): \(first)")
            let written = try R14.selectsWritten(store) { try R14.delete("u2", way, in: store) }
            #expect(R10.shown(store) == ["u1", "a1"], "\(way): \(R10.shown(store))")
            #expect(written == ["a1"], "\(way): \(written)")
            #expect(Self.selects(under: "u2", store).isEmpty, "\(way)")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["a1"]?.map { $0["document"] as? String } == ["retry"], "\(way)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
            let reopened = try Store.open(root)
            #expect(R10.shown(reopened) == ["u1", "a1"], "\(way): \(R10.shown(reopened))")
        }
    }

    // MARK: Low 2: A Converted Conversation

    /// Where the converted conversation's last reply has a version, or an earlier reply has one.
    enum Version: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The first reply has a version, dated after the whole conversation (its `createdAt` comes from metadata).
        case earlierTurn
        /// The last reply has a version.
        case lastReply

        var testDescription: String { self == .earlierTurn ? "a version of an earlier reply dated last" : "a version of the last reply" }
    }

    /// The review's third test: a conversation converted from the database, "Write a haiku." / "Third haiku." / "Nice." /
    /// "Thank you.", the converter's select at the end of the chain (`LegacyConversationConverter`), then "Thank you."
    /// deleted, which erases that select. A version of the first reply dated last: commit 15 opened it, hiding "Nice.";
    /// the conversation stays on the chain, ending at "Nice." with one select, under it, and the first reply keeps its
    /// switcher. A version of the last reply: the turn opens on it, as the version rule has it. The title stays.
    @Test(arguments: Version.allCases, Way.allCases)
    func `the last reply of a converted conversation, deleted, stays on the chain`(version: Version, way: Way) throws {
        var f = LegacyFactory(title: "Converted")
        let late = f.base.addingTimeInterval(100)
        let turn = f.add("user", "Write a haiku.").lowercased()
        let firstVersions: [String: Any]? = version == .earlierTurn
            ? ["previous_versions": [LegacyScenarios.version(LegacyScenarios.olderVersionId, "Second haiku.", at: late)]] : nil
        let reply = f.add("assistant", "Third haiku.", metadata: firstVersions).lowercased()
        let next = f.add("user", "Nice.").lowercased()
        let earlier = f.nextDate()
        let lastVersions: [String: Any]? = version == .lastReply
            ? ["previous_versions": [LegacyScenarios.version(LegacyScenarios.olderVersionId, "Thanks.", at: earlier)]] : nil
        let last = f.add("assistant", "Thank you.", metadata: lastVersions).lowercased()
        let migrated = LegacyScenarios.olderVersionId.lowercased()
        let select = f.conversationId.lowercased() + ".select"
        let title = f.conversationId.lowercased() + ".title"

        let root = try Store.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let converted = try LegacyConversationConverter.convert(f.snapshot, models: FDConv.models)
        try converted.write(toRoot: root)
        let (conversationId, creation) = (f.conversationId, f.conversation.creation)
        let openStore = { try FDConvStore.open(conversationId: conversationId, creation: creation, root: root) }
        let store = try openStore()
        #expect(R13.messages(store) == [turn, reply, next, last], "\(version), \(way): \(R13.messages(store))")
        #expect(store.tree.entry(id: select)?.isErased == false, "\(version): the converter wrote its select")
        let written = try R14.selectsWritten(store) { try R14.delete(last, way, in: store) }
        #expect(store.tree.entry(id: select)?.isErased == true, "\(version), \(way): the select went with the reply")
        #expect(store.tree.entry(id: title)?.isErased == false, "\(version), \(way)")
        switch version {
        case .earlierTurn:
            #expect(R13.messages(store) == [turn, reply, next], "\(way): \(R13.messages(store))")
            #expect(written == [next], "\(way): \(written)")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)[reply]?.map { $0["document"] as? String } == ["Second haiku."], "\(way)")
        case .lastReply:
            #expect(R13.messages(store) == [turn, reply, next, migrated], "\(way): \(R13.messages(store))")
            #expect(written.count <= 1 && written.allSatisfy { $0 == migrated }, "\(way): \(written)")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty, "\(way)")
        }
        #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(version), \(way)")
        let reopened = try openStore()
        #expect(R13.messages(reopened) == R13.messages(store), "\(version), \(way): \(R13.messages(reopened))")
    }

    // MARK: Low 2: Medium A With An Edit Made After The Pick

    /// The review's fourth test: Medium A's shape, a1's branch picked, then a1 edited (the edit hangs below the select,
    /// below x2), then x2 deleted. a1 still shows its edit, at most one select is written, on the branch shown, and the
    /// switcher lists b1. Delete writes no edit (the edit stays where it was, on the branch); Delete This And After erases
    /// it with x2 and writes it once again below u2 (review of commit 13, M-1): one live edit of a1 either way.
    @Test(arguments: Way.allCases)
    func `an edit made after the pick still shows after Medium A's delete`(way: Way) throws {
        try R14.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("x2", parent: "u2", ms: 0, text: "two")),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
        ]) { store, root throws in
            try store.select(leaf: "x2")
            let edit = try store.editMessage("a1", text: "first, edited")
            #expect(R13.shownText("a1", store) == "first, edited", "\(way)")
            let written = try R14.selectsWritten(store) { try R14.delete("x2", way, in: store) }
            #expect(R13.messages(store) == ["u1", "a1", "u2"], "\(way): \(R13.messages(store))")
            #expect(R13.shownText("a1", store) == "first, edited", "\(way)")
            #expect(written.count <= 1, "\(way): \(written)")
            for parent in written {
                #expect(store.tree.activePath.contains { $0.id == parent }, "\(way): \(written)")
            }
            let edits = R13.liveEdits(of: "a1", store)
            #expect(edits.count == 1, "\(way): \(edits.map(\.id))")
            #expect(R14.shownEdits(of: "a1", store).map(\.id) == edits.map(\.id), "\(way)")
            if way == .delete { #expect(edits.map(\.id) == [edit.id], "no edit written again") }
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["a1"]?.map { $0["document"] as? String } == ["retry"], "\(way)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
            let reopened = try Store.open(root)
            #expect(R13.messages(reopened) == ["u1", "a1", "u2"], "\(way): \(R13.messages(reopened))")
            #expect(R13.shownText("a1", reopened) == "first, edited", "\(way)")
        }
    }
}
