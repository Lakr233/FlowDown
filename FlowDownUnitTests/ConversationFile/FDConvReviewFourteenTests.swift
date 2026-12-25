@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 15's fixes of the PM's review of commit 14 (msg 5428), with the decisions of msg 5426 kept. A delete opens the
/// turn's newest version with a reply row only when the branch it would open shows nothing but tool steps or hints with
/// nothing below them: a branch where the conversation went on stays (Medium 1), and the rule holds after every delete,
/// in one place (Low 1). A single Delete keeps the edits the messages above showed, as Delete This And After does
/// (Medium 2), and writes one select at most (Low 3). The decision kept as it is, recorded: the edits written again on a
/// Redo (Edit) sibling (Low 2). And the cases the review asked to cover: an edit of a message the delete erases is not
/// written again, of two edits of one message only the latest is, and Delete This And After on a reply keeps the edits
/// above. Every session test runs with Dynamic System Info on and off. On the 6.0 path with the development switch on.
@Suite(.serialized, .globalAppState)
struct FDConvReviewFourteenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R8 = FDConvReviewEightTests
    typealias R9 = FDConvReviewNineTests
    typealias R10 = FDConvReviewTenTests
    typealias E = FDConvReviewElevenTests
    typealias R12 = FDConvReviewTwelveTests
    typealias R13 = FDConvReviewThirteenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness
    typealias Way = FDConvReviewElevenTests.Way

    /// The ids of the file's selects.
    static func selects(_ store: FDConvStore) -> Set<String> {
        Set(store.tree.entries.filter(FDConvStore.isSelect).map(\.id))
    }

    /// The selects `body` writes, by the id of the record each hangs under.
    static func selectsWritten(_ store: FDConvStore, by body: () throws -> Void) rethrows -> [String?] {
        let before = selects(store)
        try body()
        return selects(store).subtracting(before).map { store.tree.entry(id: $0)?.parentId }
    }

    /// Deletes `id` as the session's two menu actions reach the store.
    static func delete(_ id: String, _ way: Way, in store: FDConvStore) throws {
        switch way {
        case .delete: try R10.delete(id, in: store)
        case .deleteThisAndAfter: try store.eraseSubtree(from: id)
        }
    }

    /// A store of its own holding `records`, with the root of its package (to open it again).
    static func withStore(_ records: [FDConvStore.Record], _ body: (FDConvStore, URL) throws -> Void) throws {
        let root = try Store.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store.open(root)
        try store.append(records)
        try body(store, root)
    }

    /// The live context edits of `id` on the active branch.
    static func shownEdits(of id: String, _ store: FDConvStore) -> [ConversationEntry] {
        store.tree.activePath.filter { entry in
            guard !entry.isErased, case let .contextEdit(targetId, _) = entry.body else { return false }
            return targetId == id
        }
    }

    // MARK: Medium 1: A Branch Where The Conversation Went On Stays

    /// The PM's Medium 1 in the file: `u1 ─ a1`; a retry C with no reply row (stopped after its call, at the tool round
    /// limit, or only a failure's hint), the conversation gone on below it (`… ─ u2 ─ x2`); then a retry B, `u1 ─ s3 ─
    /// b3`. B deleted (either way): commit 14 opened a1, as C has no reply row in its turn, and u2 and x2 could no longer
    /// be reached. Now C's branch stays open, as in commit 13: no select opens another branch (the one select written
    /// keeps pi's last line, B's erased line, on that branch), and after a reopen the same.
    @Test(arguments: R13.Newer.allCases, Way.allCases)
    func `deleting a later retry keeps the branch where the conversation went on below a retry with no reply row`(newer: R13.Newer, way: Way) throws {
        let what = "\(newer.testDescription), \(way.testDescription)"
        let records = [
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
        ] + newer.records + [
            Store.record(M.message("u2", parent: "h2", ms: 0, text: "more")),
            Store.record(T.assistant("x2", parent: "u2", ms: 0, text: "two")),
            R10.turnSystem("s3", parent: "u1"),
            Store.record(T.assistant("b3", parent: "s3", ms: 0, text: "retry")),
        ]
        try Self.withStore(records) { store, root throws in
            #expect(R10.shown(store) == ["u1", "s3", "b3"], "\(what): \(R10.shown(store))")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["b3"]?.map { $0["document"] as? String } == ["two", "first"], "\(what)")
            let written = try Self.selectsWritten(store) { try Self.delete("b3", way, in: store) }
            let kept = ["u1", "s2"] + newer.records.map(\.id) + ["u2", "x2"]
            #expect(R10.shown(store) == kept, "\(what): \(R10.shown(store))")
            #expect(written == ["x2"], "no select opens another branch: \(what): \(written)")
            #expect(store.tree.entry(id: "b3")?.isErased == true && store.tree.entry(id: "s3")?.isErased == true, "\(what)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(what)")
            let reopened = try Store.open(root)
            #expect(R10.shown(reopened) == kept, "\(what): \(R10.shown(reopened))")
        }
    }

    /// The PM's Medium 1 in the session: "Read my notes." answered (A), retried with tools on and stopped after the call
    /// (or at the tool round limit): C, with no reply row. "Continue." answered below C, then a retry B from "Read my
    /// notes.", whose switcher lists A, and C for what was written below it. B deleted (either way): commit 14 opened A, and "Continue." and its answer
    /// were gone. Now C's branch stays with "Continue." and its answer, after a reopen too, and the next message goes on
    /// below that answer, its request carrying C's tool step.
    @Test(arguments: R12.Ending.allCases, R12.Setup.all) @MainActor
    func `deleting a later retry keeps the conversation that went on below a retry with no reply row`(ending: R12.Ending, setup: R12.Setup) async throws {
        let rounds = ending == .stopped ? 1 : KWWKToolBridge.maxTurns
        var replies: [Script.Reply] = [.stream(Script.text("A."))] + (1 ... rounds).map { R12.calling("call_\($0)") }
        if ending == .stopped { replies.append(.held([], then: Script.text("Late."))) }
        replies += [.stream(Script.text("Two.")), .stream(Script.text("B.")), .stream(Script.text("Next."))]
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: setup.dynamicInfo, script: Script(replies)) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            let hint: String
            switch ending {
            case .stopped:
                ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
                h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
                ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.script.bodies.count == 3 }
                h.session.cancelCurrentTask {}
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("hint \(R12.cancelled)") }
                try await A.waitIdle(h)
                hint = "hint \(R12.cancelled)"
            case .roundLimit:
                try await R12.retry(h, from: "assistant A.") { h.rows.contains("hint \(KWWKToolBridge.roundLimitHint)") }
                hint = "hint \(KWWKToolBridge.roundLimitHint)"
            }
            try await h.sendAndWait("Continue.", tools: true)
            let continued = ["user Read my notes."] + Array(repeating: "toolHint ", count: rounds) + [hint, "user Continue.", "assistant Two."]
            #expect(E.rows(h) == continued, "\(h.rows)")

            try await R12.retry(h, from: "user Read my notes.") { h.rows.contains("assistant B.") }
            #expect(E.rows(h) == ["user Read my notes.", "assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.") == ["Two.", "A."], "C has no reply row in its turn, but the user wrote below it")
            let b = try A.row(h, "assistant B.").objectId

            setup.way.run(b, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(E.rows(h) == continued, "the conversation that went on stays: \(h.rows)")
            #expect(R12.toolRecords(h).count == 2 * rounds, "\(A.liveRecords(h))")
            await h.reopen()
            #expect(E.rows(h) == continued, "\(h.rows)")
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("And another.", tools: true)
            #expect(E.rows(h) == continued + ["user And another.", "assistant Next."], "\(h.rows)")
            let two = try A.row(h, "assistant Two.").objectId
            #expect(R8.messageAbove(try A.row(h, "user And another.").objectId, h) == two, "\(S.records(h.store.tree))")
            let body = try #require(h.script.bodies.last)
            #expect(KWWKToolBridgeTests.toolTexts(body)["call_1"] == "Secret notes.", "\(KWWKBridgeTests.messages(body))")
        }
    }

    // MARK: Medium 2: A Single Delete Keeps The Edits The Messages Above Showed

    /// The PM's Medium 2 in the file: `u0 ─ a0 ─ u1 ─ a1`, then `u1 ─ b1` (a newer version), and a0 edited while b1
    /// shows (twice: the edit hangs below b1, the latest one shows). Delete b1 alone and Delete This And After on b1 now
    /// end the same (with a single Delete, a0 showed its old text again): the conversation ends on A (a1) with a0
    /// showing the latest edit, written again once under a1 (PM msg 5426, #1: the edits go below A), after a reopen
    /// too, and the next message goes on below it with a0 edited.
    @Test
    func `deleting a version either way keeps the edits the messages above showed`() throws {
        var ends: [Way: [String]] = [:]
        for way in Way.allCases {
            try Self.withStore([
                Store.record(M.message("u0", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a0", parent: "u0", ms: 0, text: "first")),
                Store.record(M.message("u1", parent: "a0", ms: 0, text: "more")),
                Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "second")),
                Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
            ]) { store, root throws in
                #expect(R10.shown(store) == ["u0", "a0", "u1", "b1"], "\(way): \(R10.shown(store))")
                let edits = [try store.editMessage("a0", text: "draft"), try store.editMessage("a0", text: "edited")]
                #expect(edits.allSatisfy { edit in store.tree.path(to: edit.id).contains { $0.id == "b1" } }, "\(way)")
                try Self.delete("b1", way, in: store)
                #expect(R13.messages(store) == ["u0", "a0", "u1", "a1"], "\(way): \(R13.messages(store))")
                #expect(R13.shownText("a0", store) == "edited", "\(way)")
                let shown = Self.shownEdits(of: "a0", store)
                #expect(shown.count == 1, "\(way): \(shown.map(\.id))")
                #expect(shown.allSatisfy { edit in store.tree.path(to: edit.id).contains { $0.id == "a1" } }, "written below A: \(way)")
                #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty, "\(way)")
                #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
                ends[way] = R13.messages(store) + [R13.shownText("a0", store) ?? "-"]

                let reopened = try Store.open(root)
                #expect(R13.messages(reopened) == ["u0", "a0", "u1", "a1"], "\(way)")
                #expect(R13.shownText("a0", reopened) == "edited", "\(way)")
                try reopened.append(Store.record(M.message("u2", parent: reopened.activeLeafId, ms: 0, text: "next")))
                #expect(R13.messages(reopened) == ["u0", "a0", "u1", "a1", "u2"], "\(way): \(R13.messages(reopened))")
                #expect(R13.shownText("a0", reopened) == "edited", "the next request sends the edit: \(way)")
            }
        }
        #expect(ends[.delete] == ends[.deleteThisAndAfter], "\(ends)")
    }

    /// The PM's Medium 2 in the session: "First." and "Second." answered, "Second." retried (B, "Three."), then the first
    /// turn changed (its reply edited, its thinking edited, its reply rewritten, or its message rewritten) while B shows.
    /// B deleted (either way): its version goes and "Second."'s first answer shows, with the first turn as it showed
    /// before the delete (a single Delete showed its old text again), after a reopen too; the next message goes on below
    /// it and its request sends the change.
    @Test(arguments: R13.Earlier.allCases, R12.Setup.all) @MainActor
    func `deleting a retry keeps the change an earlier message got while the retry showed`(earlier: R13.Earlier, setup: R12.Setup) async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Three.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: setup.dynamicInfo, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            h.session.retry(byClearAfter: try A.row(h, "assistant Two.").objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Three.") && h.session.currentTask == nil }
            try await A.waitIdle(h)
            #expect(try A.versions(h, "assistant Three.") == ["Two."], "\(h.rows)")
            let target = try A.row(h, earlier.target).objectId
            try await earlier.apply(to: target, h)
            let three = try A.row(h, "assistant Three.").objectId
            let edit = try #require(h.store.tree.entries.last { R9.isEdit($0) && !$0.isErased })
            #expect(h.store.tree.path(to: edit.id).contains { $0.id == three }, "the edit hangs below the retry: \(S.records(h.store.tree))")
            #expect(R9.conversation(h) == earlier.rows + ["user Second.", "assistant Three."], "\(h.rows)")

            setup.way.run(three, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == three } }
            try await A.waitIdle(h)
            let expected = earlier.rows + ["user Second.", "assistant Two."]
            @MainActor func check() {
                #expect(R9.conversation(h) == expected, "\(h.rows)")
                if earlier == .replyThinking { #expect(h.session.message(for: target)?.reasoningContent == "New thinking.", "\(h.rows)") }
            }
            check()
            let two = try A.row(h, "assistant Two.").objectId
            let kept = h.store.tree.activePath.filter { entry in
                guard !entry.isErased, case let .contextEdit(targetId, _) = entry.body else { return false }
                return targetId == target
            }
            #expect(kept.count == 1 && kept.allSatisfy { h.store.tree.path(to: $0.id).contains { $0.id == two } }, "written below A: \(S.records(h.store.tree))")
            let sent: [String] = switch earlier {
            case .replyEdited: ["One, edited.", "Two."]
            case .replyRewritten: ["One, rewritten.", "Two."]
            case .replyThinking, .messageRewritten: ["One.", "Two."]
            }
            try await R10.expectTurnOn("Two.", showing: expected, sent: sent, h)
            if earlier == .replyThinking { #expect(h.session.message(for: target)?.reasoningContent == "New thinking.", "\(h.rows)") }
            if earlier == .messageRewritten {
                let body = try #require(h.script.bodies.last)
                #expect(A.userTexts(body).first?.contains("First, rewritten.") == true, "\(A.userTexts(body))")
            }
        }
    }

    // MARK: Low 1: One Rule After Every Delete

    /// The PM's Low 1 in the file: `u1 ─ a1`; a newer retry C with no reply row, `u1 ─ s2 ─ c2 ─ r2 ─ h2`; then a retry
    /// b1 with the conversation gone on below it, `u1 ─ b1 ─ u2 ─ r2x`. b1 deleted (it alone goes: the conversation went
    /// on), then Delete This And After on u2, or u2 deleted and then r2x: the branch shown has nothing left, and the
    /// tree opened C (L-3's shapes, decided: turn 1 shows A). Now the turn opens on a1, as L-3 has it without C, with one
    /// select written, under a1, and none for b1 (review of commit 15, Low C); C's records stay.
    @Test(arguments: [false, true])
    func `the turn opens on its newest version with a reply row after every delete, beside a newer retry with no reply row`(single: Bool) throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            E.calls("c2", parent: "s2", "call_2"),
            Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")),
            R10.hint("h2", parent: "r2", "Stopped."),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
            Store.record(M.message("u2", parent: "b1", ms: 0, text: "more")),
            Store.record(T.assistant("r2x", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            #expect(R10.shown(store) == ["u1", "b1", "u2", "r2x"], "\(R10.shown(store))")
            let first = try Self.selectsWritten(store) {
                let left = try R10.delete("b1", in: store)
                #expect(left.isEmpty, "the conversation went on below b1")
            }
            #expect(first.isEmpty, "\(first)")
            #expect(R10.shown(store) == ["u1", "u2", "r2x"], "\(R10.shown(store))")
            let written = try Self.selectsWritten(store) {
                if single {
                    #expect(try R10.delete("u2", in: store).isEmpty)
                    #expect(R10.shown(store) == ["u1", "r2x"], "\(R10.shown(store))")
                    #expect(try R10.delete("r2x", in: store).isEmpty)
                } else {
                    try store.eraseSubtree(from: "u2")
                }
            }
            #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
            #expect(written == ["a1"], "one select, under a1 (review of commit 15, Low C): \(written)")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
            for id in ["s2", "c2", "r2", "h2"] { #expect(store.tree.entry(id: id)?.isErased == false, "C's \(id) stays") }
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        }
    }

    // MARK: Low 3: One Select At Most

    /// The PM's Low 3: a delete that leaves the turn on its newest version with a reply row (L-2's shape: `u1 ─ a1`, a
    /// newer C with no reply row, then B with a tool step, B deleted) wrote two selects with a single Delete: one under
    /// C's leaf (pi's last line, B's erased line, was off the branch the tree opened), then one under a1. Now one, under
    /// a1, either way. When the rule does not apply nothing is added (b1 deleted with the conversation gone on below it,
    /// beside the same C).
    @Test(arguments: Way.allCases)
    func `a delete writes one select at most`(way: Way) throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            E.calls("c2", parent: "s2", "call_2"),
            Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")),
            R10.hint("h2", parent: "r2", "Stopped."),
            R10.turnSystem("s3", parent: "u1"),
            E.calls("c3", parent: "s3", "call_3"),
            Store.record(T.result("r3", parent: "c3", ms: 0, call: "call_3")),
            Store.record(T.assistant("b3", parent: "r3", ms: 0, text: "retry")),
        ]) { store throws in
            let written = try Self.selectsWritten(store) { try Self.delete("b3", way, in: store) }
            #expect(R10.shown(store) == ["u1", "a1"], "\(way): \(R10.shown(store))")
            #expect(written == ["a1"], "\(way): \(written)")
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(way)")
        }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            E.calls("c2", parent: "s2", "call_2"),
            Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")),
            R10.hint("h2", parent: "r2", "Stopped."),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
            Store.record(M.message("u2", parent: "b1", ms: 0, text: "more")),
            Store.record(T.assistant("r2x", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            let written = try Self.selectsWritten(store) {
                switch way {
                case .delete: try R10.delete("b1", in: store)
                case .deleteThisAndAfter: try store.eraseSubtree(from: "r2x")
                }
            }
            #expect(R10.shown(store) == (way == .delete ? ["u1", "u2", "r2x"] : ["u1", "b1", "u2"]), "\(way): \(R10.shown(store))")
            #expect(written.isEmpty, "\(way): \(written)")
        }
    }

    // MARK: The Edits Written Again: Which Ones

    /// The review's gaps: `u0 ─ a0 ─ u1 ─ a1`, `u1 ─ b1` (newer), and, while b1 shows, two edits of a0, an edit of b1
    /// (inside what the delete erases) and one of u1. b1 deleted (either way): of a0's two edits only the latest is
    /// written again, u1's edit too, b1's none; each once on the branch the conversation ends on.
    @Test(arguments: Way.allCases)
    func `only the latest edit of each message the delete leaves is written again`(way: Way) throws {
        try R10.withStore([
            Store.record(M.message("u0", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a0", parent: "u0", ms: 0, text: "first")),
            Store.record(M.message("u1", parent: "a0", ms: 0, text: "more")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "second")),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
        ]) { store throws in
            let edits = [
                try store.editMessage("a0", text: "older"), try store.editMessage("b1", text: "retry, edited"),
                try store.editMessage("a0", text: "newer"), try store.editMessage("u1", text: "more, edited"),
            ]
            try Self.delete("b1", way, in: store)
            #expect(R13.messages(store) == ["u0", "a0", "u1", "a1"], "\(way): \(R13.messages(store))")
            #expect(R13.shownText("a0", store) == "newer" && R13.shownText("u1", store) == "more, edited", "\(way)")
            #expect(Self.shownEdits(of: "a0", store).count == 1 && Self.shownEdits(of: "u1", store).count == 1, "\(way)")
            #expect(R13.liveEdits(of: "b1", store).isEmpty, "\(way)")
            #expect(store.tree.entry(id: edits[1].id)?.isErased == true, "\(way)")
            let written = store.tree.activePath.filter { R9.isEdit($0) && !$0.isErased }
            #expect(written.count == 2 && written.allSatisfy { edit in !edits.contains { $0.id == edit.id } }, "\(way): \(written.map(\.id))")
        }
    }

    /// M-1 with Delete This And After on a reply (the review's gap): `u1 ─ a1 ─ u2 ─ a2`, a1 and u1 edited while a2
    /// shows (the edits hang below a2), and u2 too (inside what the delete erases), then Delete This And After on a2.
    /// The conversation ends at u2, with a1 and u1 showing their edits, written again below u2; u2's edit is not.
    @Test
    func `Delete This And After on a later reply keeps the edits the messages above showed`() throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("a2", parent: "u2", ms: 0, text: "second")),
        ]) { store throws in
            let edits = [try store.editMessage("a1", text: "first, edited"), try store.editMessage("u1", text: "q, edited"), try store.editMessage("a2", text: "x")]
            try store.eraseSubtree(from: "a2")
            #expect(R13.messages(store) == ["u1", "a1", "u2"], "\(R13.messages(store))")
            #expect(R13.shownText("a1", store) == "first, edited" && R13.shownText("u1", store) == "q, edited")
            for edit in edits { #expect(store.tree.entry(id: edit.id)?.isErased == true) }
            for id in ["a1", "u1"] {
                let shown = Self.shownEdits(of: id, store)
                #expect(shown.count == 1 && shown.allSatisfy { edit in store.tree.path(to: edit.id).contains { $0.id == "u2" } }, "\(id)")
            }
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        }
    }

    /// The same in the session: "First." and "Second." answered, the first turn changed while the second showed, then
    /// Delete This And After on "Second."'s answer. "Second." stays without an answer, the first turn shows the change,
    /// after a reopen too, and the next request sends it.
    @Test(arguments: R13.Earlier.allCases, [true, false]) @MainActor
    func `an earlier message changed while a later turn showed keeps its change after Delete This And After on the later reply`(earlier: R13.Earlier, dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            let target = try A.row(h, earlier.target).objectId
            try await earlier.apply(to: target, h)
            let two = try A.row(h, "assistant Two.").objectId

            h.session.deleteCurrentAndAfter(messageIdentifier: two)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == two } }
            try await A.waitIdle(h)
            let expected = earlier.rows + ["user Second."]
            @MainActor func check() {
                #expect(R9.conversation(h) == expected, "\(h.rows)")
                if earlier == .replyThinking { #expect(h.session.message(for: target)?.reasoningContent == "New thinking.", "\(h.rows)") }
            }
            check()
            #expect(R9.liveEdits(of: target, h) == 1, "written again where the conversation ends: \(S.records(h.store.tree))")
            await h.reopen()
            check()
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("And another.")
            #expect(R9.conversation(h) == expected + ["user And another.", "assistant Next."], "\(h.rows)")
            let body = try #require(h.script.bodies.last)
            switch earlier {
            case .replyEdited: #expect(FDConvCoverageTests.assistantTexts(body) == ["One, edited."])
            case .replyRewritten: #expect(FDConvCoverageTests.assistantTexts(body) == ["One, rewritten."])
            case .replyThinking: #expect(FDConvCoverageTests.assistantTexts(body) == ["One."])
            case .messageRewritten:
                #expect(FDConvCoverageTests.assistantTexts(body) == ["One."])
                #expect(A.userTexts(body).first?.contains("First, rewritten.") == true, "\(A.userTexts(body))")
            }
        }
    }

    // MARK: Low 2 (Decided: No Change): The Edits On A Redo (Edit) Sibling

    /// The PM's decision on Low 2, recorded (no change, msg 5428; 5426 #1: the messages above do not change because of a
    /// delete): "First." answered "One.", rewritten to "v1" while "Second." shows; Redo (Edit) "Second." as "Second,
    /// again." (the rewrite is carried to its branch) and answered; "One." rewritten to "v2" while it shows; back to
    /// "Second." (its reply shows "v1"), then Delete This And After on "Second.". "Second, again." opens with the first
    /// reply showing "v1", as before the delete, its own "v2" hidden but still in the file.
    @Test(arguments: [true, false]) @MainActor
    func `Delete This And After on a message beside its Redo (Edit) keeps the edits it showed, as decided`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Three.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            let one = try A.row(h, "assistant One.").objectId
            h.engine.applyRewrite(one, text: "v1")
            try await ConvTest.waitUntil { h.session.message(for: one)?.document == "v1" }
            try await A.waitIdle(h)
            let second = try A.row(h, "user Second.").objectId
            h.session.noteResending(second)
            h.session.deleteCurrentAndAfter(messageIdentifier: second)
            try await ConvTest.waitUntil { R9.conversation(h) == ["user First.", "assistant v1"] }
            try await h.sendAndWait("Second, again.")
            let again = ["user First.", "assistant v1", "user Second, again.", "assistant Three."]
            #expect(R9.conversation(h) == again, "\(h.rows)")
            h.engine.applyRewrite(one, text: "v2")
            try await ConvTest.waitUntil { h.session.message(for: one)?.document == "v2" }
            try await A.waitIdle(h)

            let three = try A.row(h, "assistant Three.")
            let versions = h.session.previousVersions(of: three)
            #expect(versions.map(\.document) == ["Two."], "\(versions)")
            let old = try #require(versions.first)
            h.session.restorePreviousVersion(id: old.id, for: three.objectId)
            try await ConvTest.waitUntil { R9.conversation(h) == ["user First.", "assistant v1", "user Second.", "assistant Two."] }
            try await A.waitIdle(h)

            h.session.deleteCurrentAndAfter(messageIdentifier: second)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == second } }
            try await A.waitIdle(h)
            #expect(R9.conversation(h) == again, "\(h.rows)")
            let v2 = h.store.tree.entries.filter { R9.isEdit($0) && !$0.isErased && "\($0.body)".contains("v2") }
            #expect(v2.count == 1, "v2 stays in the file, shown over by v1 written again below it: \(S.records(h.store.tree))")
            try await R10.expectTurnOn("Three.", showing: again, sent: ["v1", "Three."], h)
        }
    }
}
