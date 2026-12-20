@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 13's fixes of the review of commit 12 (Ato), all through the PM's one rule: a retried version is a version as
/// long as it has a reply row (text or thinking) in its turn; when deleting leaves it none, the rest of it in that turn
/// goes (its system record, the prompt cache's hint, its calls and results, its hints) and another version shows. Only
/// when the turn has another version with a reply row, and the conversation did not go on below; the walk up stays in
/// the turn. Delete This And After on a message leaves the turn above as it was (M-a); a reply that says something
/// before its calls, deleted after the final text, takes its version with it (M-b); a branch that shows only a hint is no
/// version (L-1). And the files of deleted conversations, looked up by the end of their name (L-2). On the 6.0 path with
/// the development switch on.
@Suite(.serialized, .globalAppState)
struct FDConvReviewTwelveTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R10 = FDConvReviewTenTests
    typealias E = FDConvReviewElevenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness
    typealias Way = FDConvReviewElevenTests.Way

    static var cancelled: String { InferenceUserCancellationError().localizedDescription }

    /// A reply that says `text` or thinks `thinking` first, then calls the notes tool (`PromptCacheTools.privateNotes`).
    static func calling(_ id: String, text: String? = nil, thinking: String? = nil) -> Script.Reply {
        var first: [String: Any] = ["role": "assistant"]
        if let text { first["content"] = text }
        if let thinking { first["reasoning_content"] = thinking }
        let function: [String: Any] = ["name": "private_notes", "arguments": #"{"reason":"Read my notes"}"#]
        let call: [String: Any] = ["index": 0, "id": id, "type": "function", "function": function]
        return .stream([Script.chunk(first), Script.chunk(["tool_calls": [call]]), Script.chunk([:], finish: "tool_calls"), Script.done])
    }

    /// Retry from the menu of the row `description` with the composer's tools on; returns once `done` holds and the
    /// retry has ended.
    @MainActor
    static func retry(_ h: Harness, from description: String, until done: @escaping @MainActor () -> Bool) async throws {
        ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
        defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }
        h.session.retry(byClearAfter: try A.row(h, description).objectId)
        try await ConvTest.waitUntil(timeout: .seconds(60)) { done() && h.session.currentTask == nil }
    }

    /// The live calls and results of the file (any branch).
    @MainActor
    static func toolRecords(_ h: Harness) -> [String] {
        A.liveRecords(h).filter { $0.hasPrefix("toolResult") || $0.contains(" calls ") }
    }

    @MainActor
    static func noSwitcher(_ h: Harness) -> Bool {
        h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty }
    }

    /// How a session test deletes, and with Dynamic System Info on or off (review of commit 13: both, for every session
    /// test of commits 13 and 14).
    struct Setup: Sendable, CustomTestStringConvertible {
        let way: Way
        let dynamicInfo: Bool

        static let all = Way.allCases.flatMap { way in [true, false].map { Setup(way: way, dynamicInfo: $0) } }
        var testDescription: String { "\(way.testDescription), Dynamic System Info \(dynamicInfo ? "on" : "off")" }
    }

    // MARK: M-a: Delete This And After On The Message Below A Retry That Ended Without Text

    /// How the retry B above the message ended without text after its tools.
    enum Ending: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// Stopped after the tool's result, before any text (kept, as the call is a reply: `Turn.wroteReply`).
        case stopped
        /// At the tool round limit (64 rounds of calls), with its hint.
        case roundLimit

        var testDescription: String { self == .stopped ? "stopped after a tool" : "the tool round limit" }
    }

    /// Ato's M-a: a reply A retried as B, which called the notes tool and ended before any text (stopped, or at the
    /// round limit), then a message "Second." answered below. Delete This And After on "Second." walked up from its reply
    /// past the message (erased too) into B's turn, erased B's calls, results and hints for good and opened A there. Now
    /// only the message's own turn goes (and the hint right before it, as today): the turn above keeps B's tool rows and
    /// stays on B, after a reopen too, and the next message goes on below B's results, its request carrying them. With
    /// Dynamic System Info on and off (review of commit 13).
    @Test(arguments: Ending.allCases, [true, false]) @MainActor
    func `Delete This And After on a message keeps the turn above, a retry that ended without text`(ending: Ending, dynamicInfo: Bool) async throws {
        let rounds = ending == .stopped ? 1 : KWWKToolBridge.maxTurns
        var replies: [Script.Reply] = [.stream(Script.text("A."))] + (1 ... rounds).map { Self.calling("call_\($0)") }
        if ending == .stopped { replies.append(.held([], then: Script.text("Late."))) }
        replies += [.stream(Script.text("Two.")), .stream(Script.text("Next."))]
        let script = Script(replies)
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            let hint: String
            switch ending {
            case .stopped:
                ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
                h.session.retry(byClearAfter: try A.row(h, "assistant A.").objectId)
                ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.script.bodies.count == 3 }
                h.session.cancelCurrentTask {}
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("hint \(Self.cancelled)") }
                try await A.waitIdle(h)
                hint = "hint \(Self.cancelled)"
            case .roundLimit:
                try await Self.retry(h, from: "assistant A.") { h.rows.contains("hint \(KWWKToolBridge.roundLimitHint)") }
                hint = "hint \(KWWKToolBridge.roundLimitHint)"
            }
            let toolRows = Array(repeating: "toolHint ", count: rounds)
            #expect(E.rows(h) == ["user Read my notes."] + toolRows + [hint], "\(h.rows)")
            #expect(Self.toolRecords(h).count == 2 * rounds, "\(A.liveRecords(h))")
            try await h.sendAndWait("Second.", tools: true)
            #expect(E.rows(h) == ["user Read my notes."] + toolRows + [hint, "user Second.", "assistant Two."], "\(h.rows)")
            let second = try A.row(h, "user Second.").objectId

            h.session.deleteCurrentAndAfter(messageIdentifier: second)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == second } }
            try await A.waitIdle(h)
            let expected = ["user Read my notes."] + toolRows
            #expect(E.rows(h) == expected, "B's tool rows stay, A is not opened: \(h.rows)")
            #expect(Self.toolRecords(h).count == 2 * rounds, "\(A.liveRecords(h))")
            #expect(Self.noSwitcher(h), "\(h.rows)")
            await h.reopen()
            #expect(E.rows(h) == expected, "\(h.rows)")
            try await h.sendAndWait("And another.", tools: true)
            #expect(E.rows(h) == expected + ["user And another.", "assistant Next."], "\(h.rows)")
            let body = try #require(h.script.bodies.last)
            #expect(KWWKToolBridgeTests.toolTexts(body)["call_1"] == "Secret notes.", "\(KWWKBridgeTests.messages(body))")
        }
    }

    /// The shapes of a retried version that ends without text after its tools, a message the user wrote below it.
    enum Above: String, CaseIterable, Sendable {
        /// Its text deleted after the conversation went on (it stays: the conversation went on).
        case textDeleted
        /// Stopped after the tool, with the stop hint.
        case stopped
        /// At the tool round limit, with its hint.
        case roundLimit
    }

    /// M-a in the file (Ato's repro): `u0 ─ a0`; `u0 ─ s1 ─ c1 (a call) ─ r1 ─ (b1 deleted | a hint) ─ u2 ─ b2`, then
    /// Delete This And After on u2. The turn above keeps everything: c1 with its call, r1, the hint, the system record s1,
    /// and its branch stays open (no reply row there, so no switcher).
    @Test
    func `Delete This And After on a message takes nothing of the turn above`() throws {
        for above in Above.allCases {
            var records = [
                Store.record(M.message("u0", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a0", parent: "u0", ms: 0, text: "first")),
                R10.turnSystem("s1", parent: "u0"),
                E.calls("c1", parent: "s1", "call_1"),
                Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            ]
            let below = above == .textDeleted ? "b1" : "h1"
            switch above {
            case .textDeleted: records.append(Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")))
            case .stopped: records.append(R10.hint("h1", parent: "r1", "Stopped."))
            case .roundLimit: records.append(R10.hint("h1", parent: "r1", KWWKToolBridge.roundLimitHint))
            }
            records += [Store.record(M.message("u2", parent: below, ms: 0, text: "more")), Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "two"))]
            try R10.withStore(records) { store throws in
                if above == .textDeleted { try R10.delete("b1", in: store) }
                let kept = ["u0", "s1", "c1", "r1"] + (above == .textDeleted ? [] : ["h1"])
                #expect(R10.shown(store) == kept + ["u2", "b2"], "\(above): \(R10.shown(store))")
                #expect(store.recordsLeftBehind(erasing: ["u2", "b2"]).isEmpty, "\(above)")

                try store.eraseSubtree(from: "u2")
                #expect(R10.shown(store) == kept, "\(above): \(R10.shown(store))")
                for id in kept { #expect(store.tree.entry(id: id)?.isErased == false, "\(above): \(id) stays") }
                #expect(store.tree.branches(at: "u0").map(\.entryId) == ["a0", "s1"], "\(above)")
                #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty, "\(above)")
                #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
            }
        }
    }

    /// M-a's rarer path in the file: the turn's message u1 deleted first, then the text of a retry below it. The walk up
    /// stops at u1, erased or not, and never takes anything of the turn above (a stopped reply's call, result and hint
    /// beside another version a00 there). With another version a1 of u1's turn, the retry's version goes (the rule); with
    /// none, nothing goes.
    @Test
    func `the walk up from a deleted reply stops at its turn's message, erased or not`() throws {
        for anotherVersion in [true, false] {
            var records = [
                Store.record(M.message("u0", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a00", parent: "u0", ms: 0, text: "first")),
                E.calls("c0", parent: "u0", "call_0"),
                Store.record(T.result("q0", parent: "c0", ms: 0, call: "call_0")),
                R10.hint("h0", parent: "q0", "Stopped."),
                Store.record(M.message("u1", parent: "h0", ms: 0, text: "more")),
            ]
            if anotherVersion { records.append(Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "one"))) }
            records += [
                R10.turnSystem("s1", parent: "u1"),
                E.calls("c1", parent: "s1", "call_1"),
                Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
                Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
            ]
            try R10.withStore(records) { store throws in
                try store.erase(["u1"])
                let left = try R10.delete("b1", in: store)
                for id in ["c0", "q0", "h0"] { #expect(store.tree.entry(id: id)?.isErased == false, "\(anotherVersion): \(id) of the turn above stays") }
                if anotherVersion {
                    #expect(left == ["s1", "c1", "r1"], "\(left.sorted())")
                    #expect(R10.shown(store) == ["u0", "c0", "q0", "h0", "a1"], "\(R10.shown(store))")
                } else {
                    #expect(left.isEmpty, "\(left.sorted())")
                    #expect(R10.shown(store) == ["u0", "c0", "q0", "h0", "s1", "c1", "r1"], "\(R10.shown(store))")
                }
            }
        }
    }

    // MARK: M-b: A Reply That Says Something Before Its Calls

    /// What a retried reply says before its calls.
    enum Narration: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case text
        case thinking

        var testDescription: String { self == .text ? "text before the call" : "thinking before the call" }
    }

    /// Ato's M-b: a reply A retried as B, which says something before its call ("Let me look.", or only thinking, shown
    /// as today's "Thinking finished without output any content." with its reasoning), then the tool's result, then B's
    /// text. B's text deleted first: the call reply still shows, with the switcher to A (as decided in commit 12). Then
    /// the call reply deleted: it stayed as an erased reply keeping its call, the tool row with it, no reply and no
    /// switcher, A could not be reached, and the next message went on below B's result with B's call in its request. Now
    /// the version has no reply row left, so it goes whole, the call reply's call too: A shows without a switcher, after
    /// a reopen too, and the next message goes on below A with none of B's tool steps in its request. Delete This And
    /// After on the call reply the same. With Dynamic System Info on and off (review of commit 13).
    @Test(arguments: Narration.allCases, Setup.all) @MainActor
    func `a retried reply that says something before its call, deleted after its text, shows the reply before the retry`(narration: Narration, setup: Setup) async throws {
        let call = narration == .text ? Self.calling("call_1", text: "Let me look.") : Self.calling("call_1", thinking: "Which notes?")
        let script = Script([.stream(Script.text("A.")), call, .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: setup.dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            try await Self.retry(h, from: "assistant A.") { h.rows.contains("assistant B.") }
            let callRow = narration == .text ? "assistant Let me look." : "assistant \(String(localized: "Thinking finished without output any content."))"
            #expect(E.rows(h) == ["user Read my notes.", callRow, "toolHint ", "assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.") == ["A."])
            let b = try A.row(h, "assistant B.").objectId
            let callReply = try A.row(h, callRow).objectId
            let turnRecord = try #require(h.store.tree.path(to: callReply).dropLast().last { !FDConvStore.isHint($0) })
            #expect(FDConvStore.isTurnSystemRecord(turnRecord), "\(S.records(h.store.tree))")

            h.session.delete(messageIdentifier: b)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(E.rows(h) == ["user Read my notes.", callRow, "toolHint "], "\(h.rows)")
            #expect(try A.versions(h, callRow) == ["A."], "the switcher on the call reply, as in commit 12")
            #expect(Self.toolRecords(h).count == 2, "\(A.liveRecords(h))")

            setup.way.run(callReply, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == callReply } }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Read my notes.", "assistant A."], "\(h.rows)")
            #expect(Self.toolRecords(h).isEmpty, "\(A.liveRecords(h))")
            let erased = try #require(h.store.tree.entry(id: callReply))
            #expect(erased.isErased && !ConversationTree.keepsToolCalls(erased), "the call reply keeps no call")
            #expect(h.store.tree.entry(id: turnRecord.id)?.isErased == true, "B's system record goes")
            try await R10.expectTurnOn("A.", showing: ["user Read my notes.", "assistant A."], sent: ["A."], h)
            let body = try #require(h.script.bodies.last)
            #expect(!E.carriesTools(body), "no call or result of B in the next request: \(KWWKBridgeTests.messages(body))")
        }
    }

    /// A reply that calls `call` after `thinking` (no text).
    static func thinkingCalls(_ id: String, parent: String, _ call: String) -> FDConvStore.Record {
        let content: [PIContentBlock] = [
            .thinking(PIThinkingContent(thinking: "Which notes?")),
            .toolCall(PIToolCallContent(id: call, name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))),
        ]
        return FDConvStore.Record(id: id, parentId: parent, body: .message(.assistant(PIAssistantMessage(
            content: content, api: "openai-completions", provider: "host", model: "m", stopReason: "toolUse", timestamp: 0,
        ))))
    }

    /// M-b in the file (Ato's repro): `u1 ─ a1`; `u1 ─ c1 ("Let me look." or thinking, and a call) ─ r1 ─ b1`. Deleting
    /// b1 takes nothing else (the switcher goes on c1); deleting c1 then takes r1, and c1's call: the turn opens on a1. In
    /// the other order, c1 first keeps its call (b1 still shows, with the switcher), then b1 takes c1 and r1.
    @Test
    func `a reply with text or thinking before its calls takes its version once it is the last reply row`() throws {
        for narration in Narration.allCases {
            for callReplyFirst in [false, true] {
                let what = "\(narration), \(callReplyFirst ? "call reply first" : "final text first")"
                try R10.withStore([
                    Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                    Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
                    narration == .text ? E.calls("c1", parent: "u1", "call_1", text: "Let me look.") : Self.thinkingCalls("c1", parent: "u1", "call_1"),
                    Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
                    Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
                ]) { store throws in
                    let (first, second) = callReplyFirst ? ("c1", "b1") : ("b1", "c1")
                    #expect(try R10.delete(first, in: store).isEmpty, "\(what)")
                    #expect(R10.shown(store) == (callReplyFirst ? ["u1", "r1", "b1"] : ["u1", "c1", "r1"]), "\(what): \(R10.shown(store))")
                    let switcher = FDConvDisplayRows.branchVersions(of: store.tree)
                    #expect(switcher[second]?.map { $0["document"] as? String } == ["first"], "\(what): \(switcher)")

                    let left = try R10.delete(second, in: store)
                    #expect(left == Set(callReplyFirst ? ["c1", "r1"] : ["r1"]), "\(what): \(left.sorted())")
                    #expect(R10.shown(store) == ["u1", "a1"], "\(what): \(R10.shown(store))")
                    for id in ["c1", "r1"] {
                        let entry = try #require(store.tree.entry(id: id))
                        #expect(entry.isErased && !ConversationTree.keepsToolCalls(entry), "\(what): \(id) is erased, with no call")
                    }
                    #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty, "\(what)")
                    #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
                }
            }
        }
    }

    // MARK: L-1: A Branch That Shows Only A Hint Is No Version

    /// Ato's L-1: a message sent and stopped before any reply (its turn shows only the stop hint), then Retry on the
    /// message with the tools on: the retry calls the notes tool and writes B. B's text deleted (either way): the branch
    /// with the stop hint counted as another version, so B's calls, results and system record were erased and the turn
    /// fell back to the old stop hint. That branch has no reply row: it is no version (the switcher lists none), so the
    /// turn is as one with a single version: B's tool row stays, after a reopen too, and the next request carries it.
    /// With Dynamic System Info on and off (review of commit 13).
    @Test(arguments: Way.allCases, [true, false]) @MainActor
    func `a retry beside a send stopped before any reply keeps its tool row when its text is deleted`(way: Way, dynamicInfo: Bool) async throws {
        let script = Script([.held([], then: Script.text("Late.")), Self.calling("call_1"), .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: dynamicInfo, script: script) { h in
            let first = h.send("Read my notes.", tools: true)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.script.bodies.count == 1 }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { first.value }
            try await A.waitIdle(h)
            #expect(E.rows(h) == ["user Read my notes.", "hint \(Self.cancelled)"], "\(h.rows)")

            try await Self.retry(h, from: "user Read my notes.") { h.rows.contains("assistant B.") }
            #expect(E.rows(h) == ["user Read my notes.", "toolHint ", "assistant B."], "\(h.rows)")
            #expect(Self.noSwitcher(h), "the stopped send is no version: \(h.rows)")
            let b = try A.row(h, "assistant B.").objectId

            way.run(b, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            let expected = ["user Read my notes.", "toolHint "]
            #expect(E.rows(h) == expected, "\(h.rows)")
            #expect(Self.toolRecords(h).count == 2, "\(A.liveRecords(h))")
            #expect(Self.noSwitcher(h), "\(h.rows)")
            await h.reopen()
            #expect(E.rows(h) == expected, "\(h.rows)")
            try await h.sendAndWait("And another.", tools: true)
            #expect(E.rows(h) == expected + ["user And another.", "assistant Next."], "\(h.rows)")
            let body = try #require(h.script.bodies.last)
            #expect(KWWKToolBridgeTests.toolTexts(body)["call_1"] == "Secret notes.", "\(KWWKBridgeTests.messages(body))")
        }
    }

    /// L-1 in the file: beside a branch that shows only a hint (`u1 ─ s0 ─ h0`), a deleted reply takes nothing else: the
    /// tool steps of a retry stay (either way), and so does the stop hint below a retry that used no tool (commit 11's
    /// hints, the same rule). With a version that has a reply (a1) beside them too, the version goes.
    @Test
    func `a branch that shows only a hint is no other version`() throws {
        for withReply in [false, true] {
            for way in Way.allCases {
                let what = "\(withReply ? "a1 too" : "only the hint"), \(way.testDescription)"
                var records = [
                    Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                    R10.turnSystem("s0", parent: "u1"),
                    R10.hint("h0", parent: "s0", "Stopped."),
                ]
                if withReply { records.append(Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first"))) }
                records += [
                    R10.turnSystem("s1", parent: "u1"),
                    E.calls("c1", parent: "s1", "call_1"),
                    Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
                    Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
                ]
                try R10.withStore(records) { store throws in
                    #expect(R10.shown(store) == ["u1", "s1", "c1", "r1", "b1"], "\(what): \(R10.shown(store))")
                    switch way {
                    case .delete:
                        let left = try R10.delete("b1", in: store)
                        #expect(left == Set(withReply ? ["s1", "c1", "r1"] : []), "\(what): \(left.sorted())")
                    case .deleteThisAndAfter:
                        try store.eraseSubtree(from: "b1")
                    }
                    #expect(R10.shown(store) == (withReply ? ["u1", "a1"] : ["u1", "s1", "c1", "r1"]), "\(what): \(R10.shown(store))")
                    #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty, "\(what)")
                }
            }
        }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            R10.hint("h0", parent: "u1", "Stopped."),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "partial")),
            R10.hint("h1", parent: "b1", "Stopped."),
        ]) { store throws in
            #expect(try R10.delete("b1", in: store).isEmpty)
            #expect(R10.shown(store) == ["u1", "h1"], "\(R10.shown(store))")
        }
    }

    // MARK: L-2: The Files Of Deleted Conversations, By The End Of Their Name

    /// Ato's L-2: every conversation was matched against every package. The packages are now sorted once by the id their
    /// name ends with (`-<id8>.fdconv`, in their order), and a conversation looks up its own; a name with no such end is
    /// left out, as before.
    @Test
    func `the packages are looked up by the end of their name`() {
        let root = URL(fileURLWithPath: "/root", isDirectory: true)
        let first = root.appendingPathComponent("2026-12/2026-12-01/08-00-00-5664b5c4.fdconv")
        let second = root.appendingPathComponent("2026-12/2026-12-16/20-53-59-5664b5c4.fdconv")
        let other = root.appendingPathComponent("2026-12/2026-12-16/21-00-00-abcdef12.fdconv")
        let unnamed = root.appendingPathComponent("2026-12/2026-12-16/notes.fdconv")
        let ending = root.appendingPathComponent("2026-12/2026-12-16/20-53-59-5664b5c4.fdconv.zip")
        let byShortId = Storage.packagesByShortId([first, second, other, unnamed, ending])
        #expect(byShortId == ["5664b5c4": [first, second], "abcdef12": [other]], "\(byShortId)")
        #expect(byShortId[ConversationPackage.shortId("5664B5C4-0000-4000-8000-000000000000")] == [first, second])
    }
}
