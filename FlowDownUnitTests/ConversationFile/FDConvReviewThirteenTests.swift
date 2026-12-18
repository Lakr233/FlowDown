@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 14's fixes of the review of commit 13 (Ato), and the PM's decisions it records (msg 5420). Delete This And
/// After on a later question keeps the edits the messages above showed (M-1); after a version goes, the turn opens on
/// its newest version with a reply row (L-2). The decisions kept as they are, recorded: an erased holder of a tool's
/// files counts as the turn's message (L-1); Delete This And After on the next question shows the other version when
/// the retry above shows nothing (L-3). And the cases the review asked to cover: an error or a reply with only thinking
/// as a version's only reply row, and a first turn with no message of the user above. Every session test runs with
/// Dynamic System Info on and off. On the 6.0 path with the development switch on. L-4 (a deep erased subtree) is in
/// `FDConvReviewThirteenDeepTests`.
@Suite(.serialized, .globalAppState)
struct FDConvReviewThirteenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R8 = FDConvReviewEightTests
    typealias R9 = FDConvReviewNineTests
    typealias R10 = FDConvReviewTenTests
    typealias E = FDConvReviewElevenTests
    typealias R12 = FDConvReviewTwelveTests
    typealias St = FDConvStreamingTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness
    typealias Row = FDConvSession.Row
    typealias Way = FDConvReviewElevenTests.Way

    /// The text a record shows on the active branch (its latest edit there applied): its text blocks joined.
    static func shownText(_ id: String, _ store: FDConvStore) -> String? {
        guard let content = store.tree.shownMessage(of: id)?["content"] else { return nil }
        if let text = content.stringValue { return text }
        return content.arrayValue?.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }.joined()
    }

    /// The messages and replies of the active branch that are not erased.
    static func messages(_ store: FDConvStore) -> [String] {
        store.tree.activePath.filter { entry in
            guard !entry.isErased, case .message = entry.body else { return false }
            return true
        }.map(\.id)
    }

    /// The live context edits of the file whose target is `id`.
    static func liveEdits(of id: String, _ store: FDConvStore) -> [ConversationEntry] {
        store.tree.entries.filter { entry in
            guard !entry.isErased, case let .contextEdit(targetId, _) = entry.body else { return false }
            return targetId == id
        }
    }

    // MARK: M-1: An Earlier Message Changed While A Later Turn Showed

    /// How an earlier message is changed while the next turn shows; each writes a context edit under the active leaf,
    /// below the next turn.
    enum Earlier: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case replyEdited
        case replyThinking
        case replyRewritten
        case messageRewritten

        var testDescription: String {
            switch self {
            case .replyEdited: "the reply edited"
            case .replyThinking: "the reply's thinking edited"
            case .replyRewritten: "the reply rewritten"
            case .messageRewritten: "the message rewritten"
            }
        }

        /// The row changed.
        var target: String { self == .messageRewritten ? "user First." : "assistant One." }
        /// The first turn's rows once changed.
        var rows: [String] {
            switch self {
            case .replyEdited: ["user First.", "assistant One, edited."]
            case .replyThinking: ["user First.", "assistant One."]
            case .replyRewritten: ["user First.", "assistant One, rewritten."]
            case .messageRewritten: ["user First, rewritten.", "assistant One."]
            }
        }

        /// Changes the row `id` through the menu's calls and waits until it shows the change.
        @MainActor
        func apply(to id: String, _ h: Harness) async throws {
            switch self {
            case .replyEdited:
                h.session.update(messageIdentifier: id, content: "One, edited.")
                try await ConvTest.waitUntil { h.session.message(for: id)?.document == "One, edited." }
            case .replyThinking:
                h.session.update(messageIdentifier: id, reasoningContent: "New thinking.")
                try await ConvTest.waitUntil { h.session.message(for: id)?.reasoningContent == "New thinking." }
            case .replyRewritten:
                h.engine.applyRewrite(id, text: "One, rewritten.")
                try await ConvTest.waitUntil { h.session.message(for: id)?.document == "One, rewritten." }
            case .messageRewritten:
                h.engine.applyRewrite(id, text: "First, rewritten.")
                try await ConvTest.waitUntil { h.session.message(for: id)?.document == "First, rewritten." }
            }
            try await A.waitIdle(h)
        }
    }

    /// Ato's M-1: "First." and "Second." answered, then the first turn changed (its reply edited, its thinking edited,
    /// its reply rewritten, or its message rewritten) while the second turn showed: the edit hangs below "Second."'s
    /// reply. Delete This And After on "Second." erased it with the second turn, and the first turn showed and sent its
    /// old text again (today's path changes the row itself). Now the edit the first turn showed is written again where
    /// the conversation ends: the first turn shows the change, after a reopen too, and the next request sends it.
    @Test(arguments: Earlier.allCases, [true, false]) @MainActor
    func `an earlier message changed while a later turn showed keeps its change after Delete This And After on the later question`(earlier: Earlier, dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("One.")), .stream(Script.text("Two.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("First.")
            try await h.sendAndWait("Second.")
            let target = try A.row(h, earlier.target).objectId
            try await earlier.apply(to: target, h)
            let second = try A.row(h, "user Second.").objectId
            let edit = try #require(h.store.tree.entries.last { R9.isEdit($0) && !$0.isErased })
            #expect(h.store.tree.path(to: edit.id).contains { $0.id == second }, "the edit hangs in the second turn: \(S.records(h.store.tree))")
            #expect(R9.conversation(h) == earlier.rows + ["user Second.", "assistant Two."], "\(h.rows)")

            h.session.deleteCurrentAndAfter(messageIdentifier: second)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == second } }
            try await A.waitIdle(h)
            @MainActor func check() {
                #expect(R9.conversation(h) == earlier.rows, "\(h.rows)")
                if earlier == .replyThinking { #expect(h.session.message(for: target)?.reasoningContent == "New thinking.", "\(h.rows)") }
            }
            check()
            #expect(h.store.tree.entry(id: edit.id)?.isErased == true, "the edit made in the second turn went with it")
            #expect(R9.liveEdits(of: target, h) == 1, "written again where the conversation ends: \(S.records(h.store.tree))")
            await h.reopen()
            check()
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("And another.")
            #expect(R9.conversation(h) == earlier.rows + ["user And another.", "assistant Next."], "\(h.rows)")
            let reply = try A.row(h, earlier.rows[1]).objectId
            #expect(R8.messageAbove(try A.row(h, "user And another.").objectId, h) == reply, "\(S.records(h.store.tree))")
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

    /// M-1 in the file: `u1 ─ a1 ─ u2 ─ a2`, then a1 and u1 edited while a2 shows (the edits hang below a2), then Delete
    /// This And After on u2. The edits go with u2's turn and are written again below a1, where the conversation ends:
    /// both still show, and the next message goes below them. With an older edit of a1 above u2 and a newer one in u2's
    /// turn, the newer one shows (written again below the older one); when the two replace a1 the same way, nothing is
    /// written.
    @Test
    func `Delete This And After on a later message keeps the edits the messages above showed`() throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(M.message("u2", parent: "a1", ms: 0, text: "more")),
            Store.record(T.assistant("a2", parent: "u2", ms: 0, text: "second")),
        ]) { store throws in
            let edits = [try store.editMessage("a1", text: "first, edited"), try store.editMessage("u1", text: "q, edited")]
            #expect(edits.allSatisfy { edit in store.tree.path(to: edit.id).contains { $0.id == "a2" } })
            try store.eraseSubtree(from: "u2")
            #expect(Self.messages(store) == ["u1", "a1"], "\(Self.messages(store))")
            #expect(Self.shownText("a1", store) == "first, edited")
            #expect(Self.shownText("u1", store) == "q, edited")
            for edit in edits { #expect(store.tree.entry(id: edit.id)?.isErased == true) }
            #expect(Self.liveEdits(of: "a1", store).count == 1 && Self.liveEdits(of: "u1", store).count == 1)
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
            try store.append(Store.record(M.message("u3", parent: store.activeLeafId, ms: 0, text: "again")))
            #expect(Self.messages(store) == ["u1", "a1", "u3"])
            #expect(Self.shownText("a1", store) == "first, edited" && Self.shownText("u1", store) == "q, edited")
        }
        for newer in ["new", "old"] {
            try R10.withStore([
                Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            ]) { store throws in
                let older = try store.editMessage("a1", text: "old")
                try store.append([
                    Store.record(M.message("u2", parent: older.id, ms: 0, text: "more")),
                    Store.record(T.assistant("a2", parent: "u2", ms: 0, text: "second")),
                ])
                let edit = try store.editMessage("a1", text: newer)
                #expect(Self.shownText("a1", store) == newer)
                try store.eraseSubtree(from: "u2")
                #expect(store.tree.entry(id: edit.id)?.isErased == true && store.tree.entry(id: older.id)?.isErased == false)
                #expect(Self.messages(store) == ["u1", "a1"], "\(newer): \(Self.messages(store))")
                #expect(Self.shownText("a1", store) == newer, "\(newer)")
                #expect(Self.liveEdits(of: "a1", store).count == (newer == "old" ? 1 : 2), "\(newer)")
                #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
            }
        }
    }

    // MARK: L-2: The Turn Opens On The Newest Version With A Reply Row

    /// A retry C written after A, with no reply row: stopped after its call, at the tool round limit, or with only a
    /// failure's hint.
    enum Newer: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case stoppedAfterCall
        case roundLimit
        case failureHint

        var testDescription: String {
            switch self {
            case .stoppedAfterCall: "stopped after its call"
            case .roundLimit: "at the tool round limit"
            case .failureHint: "only a failure's hint"
            }
        }

        var records: [FDConvStore.Record] {
            switch self {
            case .stoppedAfterCall, .roundLimit:
                [
                    E.calls("c2", parent: "s2", "call_2"),
                    Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")),
                    R10.hint("h2", parent: "r2", self == .roundLimit ? KWWKToolBridge.roundLimitHint : "Stopped."),
                ]
            case .failureHint:
                [R10.hint("h2", parent: "s2", "Private Cloud Compute is not available right now.")]
            }
        }
    }

    /// Ato's L-2 in the file: `u1 ─ a1` (and `u1 ─ a2`, a later version with a reply row), then a retry C with no reply
    /// row (`u1 ─ s2 ─ …`), then a retry B that used a tool (`u1 ─ s3 ─ c3 ─ r3 ─ b3`). B deleted (either way): its
    /// version went, and the turn opened on the newest branch, C, which shows only tool rows or a hint, with no switcher,
    /// so A could not be reached. Now it opens on the newest version with a reply row (a2, or a1), with the switcher the
    /// version rule gives (C is no version); C's records stay.
    @Test(arguments: Newer.allCases, Way.allCases)
    func `after a version goes, the turn opens on the newest version with a reply row`(newer: Newer, way: Way) throws {
        for withSecond in [false, true] {
            let what = "\(newer.testDescription), \(way.testDescription), \(withSecond ? "a2 too" : "a1 only")"
            var records = [
                Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            ]
            if withSecond { records.append(Store.record(T.assistant("a2", parent: "u1", ms: 0, text: "second"))) }
            records += [R10.turnSystem("s2", parent: "u1")] + newer.records
            records += [
                R10.turnSystem("s3", parent: "u1"),
                E.calls("c3", parent: "s3", "call_3"),
                Store.record(T.result("r3", parent: "c3", ms: 0, call: "call_3")),
                Store.record(T.assistant("b3", parent: "r3", ms: 0, text: "retry")),
            ]
            let olderVersions = withSecond ? ["second", "first"] : ["first"]
            try R10.withStore(records) { store throws in
                #expect(R10.shown(store) == ["u1", "s3", "c3", "r3", "b3"], "\(what): \(R10.shown(store))")
                #expect(FDConvDisplayRows.branchVersions(of: store.tree)["b3"]?.map { $0["document"] as? String } == olderVersions, "\(what)")
                switch way {
                case .delete: #expect(try R10.delete("b3", in: store) == ["s3", "c3", "r3"], "\(what)")
                case .deleteThisAndAfter: try store.eraseSubtree(from: "b3")
                }
                let kept = withSecond ? "a2" : "a1"
                #expect(R10.shown(store) == ["u1", kept], "\(what): \(R10.shown(store))")
                let switcher = FDConvDisplayRows.branchVersions(of: store.tree)
                #expect(switcher[kept]?.map { $0["document"] as? String } == (withSecond ? ["first"] : nil), "\(what): \(switcher)")
                for record in newer.records { #expect(store.tree.entry(id: record.id)?.isErased == false, "\(what): C's \(record.id) stays") }
                #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree), "\(what)")
            }
        }
    }

    /// L-2 in the session: A, then a retry C that called the notes tool and was stopped before any text (its tool row and
    /// the stop hint, no reply row), then a retry B from the message that called the tool and answered. B's switcher lists
    /// A only. B deleted (either way): the turn opened on C, the newest branch. Now A shows without a switcher, after a
    /// reopen too, the next message goes below A, and its request carries no tool step; C's call and result stay on its
    /// branch.
    @Test(arguments: R12.Setup.all) @MainActor
    func `a retry deleted beside a newer retry with no reply row shows the reply before them`(setup: R12.Setup) async throws {
        let script = Script([
            .stream(Script.text("A.")), R12.calling("call_1"), .held([], then: Script.text("Late.")), R12.calling("call_2"),
            .stream(Script.text("B.")), .stream(Script.text("Next.")),
        ])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: setup.dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.script.bodies.count == 3 }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("hint \(R12.cancelled)") }
            try await A.waitIdle(h)
            #expect(E.rows(h) == ["user Read my notes.", "toolHint ", "hint \(R12.cancelled)"], "\(h.rows)")

            try await R12.retry(h, from: "user Read my notes.") { h.rows.contains("assistant B.") }
            #expect(E.rows(h) == ["user Read my notes.", "toolHint ", "assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.") == ["A."], "C has no reply row: no version")
            #expect(R12.toolRecords(h).count == 4, "\(A.liveRecords(h))")
            let b = try A.row(h, "assistant B.").objectId

            setup.way.run(b, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Read my notes.", "assistant A."], "\(h.rows)")
            #expect(R12.toolRecords(h).count == 2, "C's call and result stay: \(A.liveRecords(h))")
            try await R10.expectTurnOn("A.", showing: ["user Read my notes.", "assistant A."], sent: ["A."], h)
            let body = try #require(h.script.bodies.last)
            #expect(!E.carriesTools(body), "\(KWWKBridgeTests.messages(body))")
        }
    }

    // MARK: The Rule's Other Reply Rows: An Error, Only Thinking

    /// A retry's only reply row after its tool step.
    enum OnlyRow: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// Today's error reply (`writeError`: a reply with the error's text).
        case error
        /// A final reply with only thinking.
        case thinking

        var testDescription: String { self == .error ? "an error" : "only thinking" }

        var reply: Script.Reply {
            switch self {
            case .error: .status(400, #"{"error":{"message":"Bad request from the scripted model."}}"#)
            case .thinking: .stream([Script.chunk(["role": "assistant", "reasoning_content": "Only thinking."]), Script.chunk([:], finish: "stop"), Script.done])
            }
        }

        @MainActor
        func row(_ h: Harness) -> Row? {
            h.session.messages.last { row in
                guard row.role == .assistant else { return false }
                return self == .error ? ReplyErrorDocument.description(in: row.document) != nil : row.reasoningContent == "Only thinking."
            }
        }
    }

    /// The review's cases 1 and 2: a reply A retried as B, which called the notes tool, then ended with an error, or with
    /// a final reply that has only thinking: B's only reply row, with the switcher to A. B's row deleted (either way):
    /// it was B's last reply row, so B's version goes: A shows without a switcher, after a reopen too, and the next
    /// message goes below A with no tool step in its request.
    @Test(arguments: OnlyRow.allCases, R12.Setup.all) @MainActor
    func `a retry whose only reply row is an error or only thinking, deleted, shows the reply before it`(only: OnlyRow, setup: R12.Setup) async throws {
        let script = Script([.stream(Script.text("A.")), R12.calling("call_1"), only.reply, .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: setup.dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            try await R12.retry(h, from: "assistant A.") { only.row(h) != nil }
            let last = try #require(only.row(h))
            #expect(Array(E.rows(h).prefix(2)) == ["user Read my notes.", "toolHint "], "\(h.rows)")
            #expect(h.session.messages.last?.objectId == last.objectId, "\(h.rows)")
            #expect(h.session.previousVersions(of: last).map(\.document) == ["A."], "\(h.rows)")
            #expect(R12.toolRecords(h).count == 2, "\(A.liveRecords(h))")

            setup.way.run(last.objectId, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == last.objectId } }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Read my notes.", "assistant A."], "\(h.rows)")
            #expect(R12.toolRecords(h).isEmpty, "\(A.liveRecords(h))")
            try await R10.expectTurnOn("A.", showing: ["user Read my notes.", "assistant A."], sent: ["A."], h)
            let body = try #require(h.script.bodies.last)
            #expect(!E.carriesTools(body), "\(KWWKBridgeTests.messages(body))")
        }
    }

    /// The same in the file, for a final reply with only thinking (the call reply's case is commit 13's M-b): `u1 ─ a1`;
    /// `u1 ─ s2 ─ c2 ─ r2 ─ b2` (b2 only thinking). Deleting b2 takes the version: `u1, a1`.
    @Test
    func `a final reply with only thinking is a reply row, and its version goes with it`() throws {
        let thinking = FDConvStore.Record(id: "b2", parentId: "r2", body: .message(.assistant(PIAssistantMessage(
            content: [.thinking(PIThinkingContent(thinking: "Only thinking."))], api: "openai-completions", provider: "host", model: "m",
            stopReason: "stop", timestamp: 0,
        ))))
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            E.calls("c2", parent: "s2", "call_2"),
            Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")),
            thinking,
        ]) { store throws in
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["b2"]?.map { $0["document"] as? String } == ["first"])
            #expect(try R10.delete("b2", in: store) == ["s2", "c2", "r2"])
            #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
        }
    }

    // MARK: A First Turn With No Message Of The User Above

    /// The review's case 4: a reply with no message of the user above it, its turn's fork the roots. Below a system
    /// prompt at the root (`p0 ─ a1`, `p0 ─ c1 ─ r1 ─ b1`), the version's walk down starts at the prompt, which shows: the
    /// retry's tool rows stay (conservative), and the turn has no switcher. With nothing above (two branches at the
    /// roots, `a1` and `c1 ─ r1 ─ b1`), the other root branch has a reply row: the version goes, as below a message.
    @Test
    func `a first turn with no message of the user above has the roots as its fork`() throws {
        try R10.withStore([
            FDConvStore.Record(id: "p0", parentId: nil, body: .message(.system(PISystemMessage(content: .text("Be brief."), timestamp: 0)))),
            Store.record(T.assistant("a1", parent: "p0", ms: 0, text: "first")),
            E.calls("c1", parent: "p0", "call_1"),
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
        ]) { store throws in
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["b1"]?.map { $0["document"] as? String } == ["first"])
            #expect(try R10.delete("b1", in: store).isEmpty)
            #expect(R10.shown(store) == ["p0", "c1", "r1"], "\(R10.shown(store))")
            #expect(store.tree.entry(id: "c1").map(ConversationTree.isInContext) == true, "c1 keeps its call")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
        }
        var calls = E.calls("c1", parent: "p0", "call_1")
        calls.parentId = nil
        try R10.withStore([
            Store.record(T.assistant("a1", parent: nil, ms: 0, text: "first")),
            calls,
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
        ]) { store throws in
            #expect(store.tree.rootBranches().map(\.entryId) == ["a1", "c1"])
            #expect(try R10.delete("b1", in: store) == ["c1", "r1"])
            #expect(R10.shown(store) == ["a1"], "\(R10.shown(store))")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
        }
    }

    // MARK: L-1 (Decided: No Change): An Erased Holder Of A Tool's Files

    /// The PM's decision on L-1, recorded: erasing a message keeps only its role, time and `versionOf`, so an erased
    /// holder of a tool's files reads as a message of the user, and the walk up from a reply below it stops there. `u1 ─
    /// a1`; `u1 ─ c1 ─ r1 ─ f1 (holder) ─ b1`: with f1 deleted first, deleting b1 takes nothing else (B's tool rows stay,
    /// A cannot be reached; only less is taken, never more). With f1 still there, it is a tool step, and B's version
    /// goes.
    @Test
    func `an erased holder of a tool's files ends the walk up, as decided`() throws {
        var fd = MessageFD()
        fd.attachmentHolder = true
        let holder = FDConvStore.Record(id: "f1", parentId: "r1", body: .message(.user(PIUserMessage(
            content: .blocks([.text(PITextContent(text: "notes.txt"))]), timestamp: 0, fd: fd,
        ))))
        for holderDeleted in [false, true] {
            try R10.withStore([
                Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
                E.calls("c1", parent: "u1", "call_1"),
                Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
                holder,
                Store.record(T.assistant("b1", parent: "f1", ms: 0, text: "retry")),
            ]) { store throws in
                #expect(R10.shown(store) == ["u1", "c1", "r1", "f1", "b1"], "\(R10.shown(store))")
                if holderDeleted { #expect(try R10.delete("f1", in: store).isEmpty) }
                let left = try R10.delete("b1", in: store)
                if holderDeleted {
                    #expect(left.isEmpty, "\(left.sorted())")
                    #expect(R10.shown(store) == ["u1", "c1", "r1"], "\(R10.shown(store))")
                    #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
                } else {
                    #expect(left == ["c1", "r1", "f1"], "\(left.sorted())")
                    #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
                }
            }
        }
    }

    // MARK: L-3 (Decided: Accepted): The Turn Above Shows The Other Version When Its Retry Shows Nothing

    /// The PM's decision on L-3, recorded (accepted, no change): a retry B whose last row went while the conversation
    /// went on below it, so it shows nothing of its own any more but a stop hint, then Delete This And After on the next
    /// question (its hints right before it go first, as today): B's branch has nothing left to show, and turn 1 shows A.
    /// Nothing that showed is lost. A, a retry stopped mid-stream, "Another fruit." answered, the stopped reply deleted.
    @Test(arguments: [true, false]) @MainActor
    func `Delete This And After on the next question shows the reply before a retry that shows nothing, as decided`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .held(St.partial, then: St.rest), .stream(Script.text("Two.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
            try await St.waitForPartial(h)
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("hint \(R12.cancelled)") }
            try await A.waitIdle(h)
            try await h.sendAndWait("Another fruit.")
            let partial = try A.row(h, "assistant Partial").objectId
            h.session.delete(messageIdentifier: partial)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == partial } }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Name a fruit.", "hint \(R12.cancelled)", "user Another fruit.", "assistant Two."], "\(h.rows)")

            let another = try A.row(h, "user Another fruit.").objectId
            h.session.deleteCurrentAndAfter(messageIdentifier: another)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == another } }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Name a fruit.", "assistant A."], "\(h.rows)")
            try await R10.expectTurnOn("A.", showing: ["user Name a fruit.", "assistant A."], sent: ["A."], h)
        }
    }

    /// L-3 in the file, the three shapes the review names: a text-only retry b1 deleted after the conversation went on,
    /// then Delete This And After on u2; a retry that shows only its stop hint right before u2 (the hint erased first, as
    /// the session does), then the same; and the single Delete of r2 after u2 was deleted, whose walk up past the erased
    /// records takes the turn's system record s1. Each time turn 1 shows a1.
    @Test
    func `the turn above shows the other version when its retry shows nothing, as decided`() throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
            Store.record(M.message("u2", parent: "b1", ms: 0, text: "more")),
            Store.record(T.assistant("r2", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            #expect(try R10.delete("b1", in: store).isEmpty, "the conversation went on below b1")
            #expect(R10.shown(store) == ["u1", "u2", "r2"], "\(R10.shown(store))")
            try store.eraseSubtree(from: "u2")
            #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
        }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s1", parent: "u1"),
            R10.hint("h1", parent: "s1", "Stopped."),
            Store.record(M.message("u2", parent: "h1", ms: 0, text: "more")),
            Store.record(T.assistant("r2", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            try store.erase(["h1"])
            try store.eraseSubtree(from: "u2")
            #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
            #expect(store.tree.entry(id: "s1")?.isErased == true)
        }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s1", parent: "u1"),
            Store.record(T.assistant("b1", parent: "s1", ms: 0, text: "retry")),
            Store.record(M.message("u2", parent: "b1", ms: 0, text: "more")),
            Store.record(T.assistant("r2", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            #expect(try R10.delete("b1", in: store).isEmpty)
            #expect(try R10.delete("u2", in: store).isEmpty)
            #expect(R10.shown(store) == ["u1", "s1", "r2"], "\(R10.shown(store))")
            #expect(try R10.delete("r2", in: store) == ["s1"])
            #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
        }
    }
}

/// L-4 of the review of commit 13: `recordsLeftBehind` walked the erased records below a turn's system record with a
/// recursive function, as deep as the conversation below it; it is iterative now. Its own suite: a recursion that deep
/// can end the test process.
@Suite(.serialized, .globalAppState)
struct FDConvReviewThirteenDeepTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias R10 = FDConvReviewTenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests

    static let turns = 5000

    /// Delete This And After on the first reply of a conversation of 5000 turns, below its turn's system record (as with
    /// Dynamic System Info on): the walk down from the system record goes through every record below it, all erased. The
    /// system record goes with them, and the conversation ends at the first message.
    @Test
    func `Delete This And After on the first reply of a long conversation below its turn's system record`() throws {
        var records = [Store.record(M.message("u0", parent: nil, ms: 0, text: "q")), R10.turnSystem("s0", parent: "u0")]
        var parent = "s0"
        for turn in 0 ..< Self.turns {
            if turn > 0 {
                records.append(Store.record(M.message("u\(turn)", parent: parent, ms: 0, text: "q")))
                parent = "u\(turn)"
            }
            records.append(Store.record(T.assistant("a\(turn)", parent: parent, ms: 0, text: "a")))
            parent = "a\(turn)"
        }
        try R10.withStore(records) { store throws in
            #expect(store.tree.activePath.count == records.count)
            let ids = Set(store.subtree(of: "a0").map(\.id))
            #expect(store.recordsLeftBehind(erasing: ids) == ["s0"])
            try store.eraseSubtree(from: "a0")
            #expect(R10.shown(store) == ["u0"], "\(R10.shown(store).prefix(5))")
            #expect(store.tree.entry(id: "s0")?.isErased == true)
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        }
    }
}
