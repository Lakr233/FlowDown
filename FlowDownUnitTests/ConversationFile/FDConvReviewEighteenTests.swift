@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Commit 19: the PM's review of commit 18 (msg 5480). The shapes Low 1 found untested: a retry that also wrote the
/// prompt cache's hint (in the file and in the session), a message deleted below the hint of a retry whose call was
/// answered, an answered message deleted below a call-only retry's hint, and the hint of a retry whose reply says
/// something besides its call. And Low 2: `eraseSubtree(from:with:)` takes from `before` only the supplement rows shown
/// right before the record (`FDConvStore.supplementRows(before:)`), and leaves any other id alone.
@Suite(.serialized, .globalAppState)
struct FDConvReviewEighteenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias P = FDConvPromptCacheTests
    typealias R10 = FDConvReviewTenTests
    typealias R12 = FDConvReviewTwelveTests
    typealias R14 = FDConvReviewFourteenTests
    typealias R17 = FDConvReviewSeventeenTests
    typealias E = FDConvReviewElevenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Way = FDConvReviewElevenTests.Way

    /// The ids of the rows the view shows for the active branch.
    static func rows(_ file: FDConvStore) -> [String] {
        FDConvDisplayRows.rows(of: file.tree, conversationId: file.conversationId, attachmentData: { _ in nil }).messages.map(\.objectId)
    }

    /// At most one select written (`written`, by the record each hangs under), on the active branch.
    static func expectOneSelectAtMost(_ written: [String?], _ store: FDConvStore, _ what: String) {
        #expect(written.count <= 1, "\(what): \(written)")
        for parent in written {
            #expect(store.tree.activePath.contains { $0.id == parent }, "\(what): \(written)")
        }
    }

    // MARK: (a) A Retry That Also Wrote The Prompt Cache's Hint

    /// `u1 ─ a1` (A, answered with tools off), then a retry with tools on stopped after its call: `u1 ─ s2 ─ hc ─ c2 ─
    /// h2`. s2 is the system record of the tools added (written with Dynamic System Info on or off), hc the prompt
    /// cache's hint ("the available tools changed"), c2 only the call, h2 the stop hint.
    static func cacheRecords() -> [FDConvStore.Record] {
        [
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            R10.hint("hc", parent: "s2", P.toolsChanged),
            E.calls("c2", parent: "hc", "call_2"),
            R10.hint("h2", parent: "c2", "Stopped."),
        ]
    }

    /// The review's Low 1 (a), in the file: the stop hint deleted with the prompt cache's hint above it, as the session
    /// passes them (a single Delete collects hc, the supplement row right before h2, past the hidden c2; Delete This And
    /// After passes it in `before`): the retry then shows nothing, so it goes, and A opens, with one select, under a1.
    /// The stop hint alone: hc still shows, so nothing else goes, and the turn ends on hc (the PM's retest note).
    @Test(arguments: Way.allCases)
    func `a retry that also wrote the prompt cache's hint goes with both hints, and stays with the stop hint alone`(way: Way) throws {
        let what = "\(way), with the cache hint"
        try R14.withStore(Self.cacheRecords()) { store, root throws in
            #expect(Self.rows(store) == ["u1", "hc", "h2"], "\(what): \(Self.rows(store))")
            let written = try R14.selectsWritten(store) {
                switch way {
                case .delete: try store.erase(deleting: ["h2", "hc"])
                case .deleteThisAndAfter: try store.eraseSubtree(from: "h2", with: ["hc"])
                }
            }
            try R17.expectA(store, root: root, gone: ["s2", "hc", "c2", "h2"], written: written, edit: false, what)
        }
        let alone = "\(way), the stop hint alone"
        try R14.withStore(Self.cacheRecords()) { store, root throws in
            let written = try R14.selectsWritten(store) { try R14.delete("h2", way, in: store) }
            #expect(written == ["hc"], "\(alone): \(written)")
            for file in [store, try Store.open(root)] {
                #expect(file.tree.entry(id: "h2")?.isErased == true, "\(alone)")
                for id in ["s2", "hc", "c2"] {
                    #expect(file.tree.entry(id: id)?.isErased == false, "\(alone): \(id) stays")
                }
                #expect(file.tree.entry(id: "c2").map(ConversationTree.isInContext) == true, "\(alone): c2 keeps its call")
                #expect(R17.live(file) == ["u1", "s2", "hc"], "\(alone): \(R17.live(file))")
                #expect(Self.rows(file) == ["u1", "hc"], "\(alone): \(Self.rows(file))")
                #expect(file.tree.branches(at: "u1").map(\.entryId) == ["a1", "s2"], "\(alone)")
                #expect(FDConvDisplayRows.branchVersions(of: file.tree).isEmpty, "\(alone)")
                #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree), "\(alone)")
            }
        }
    }

    /// What is deleted after the stop, in the session, either way: the stop hint or the prompt cache's hint.
    struct CacheCase: Sendable, CustomTestStringConvertible {
        let way: Way
        let cacheHint: Bool
        let dynamicInfo: Bool

        static let all = [false, true].flatMap { dynamicInfo in
            [false, true].flatMap { cacheHint in Way.allCases.map { CacheCase(way: $0, cacheHint: cacheHint, dynamicInfo: dynamicInfo) } }
        }

        var testDescription: String {
            "\(way.testDescription) on the \(cacheHint ? "prompt cache's hint" : "stop hint"), Dynamic System Info \(dynamicInfo ? "on" : "off")"
        }
    }

    /// The review's Low 1 (a) in the session, its most common shape: "Read my notes." answered with tools off (A), then
    /// retried with tools on (the prompt cache's hint "the available tools changed" shows) and stopped as the call's
    /// tool row appears, before the tool runs. The stop hint deleted: a single Delete collects the cache hint too (the
    /// supplement row right before it, past the hidden call), Delete This And After passes it in the same write; the
    /// retry then shows nothing, so it goes: A shows, with no switcher, at most one select written, after a reopen too,
    /// and the next message goes on below A. The cache hint deleted instead: the stop hint still shows, so the retry
    /// stays (the PM's retest note). With Delete This And After the stop hint below it goes too, and the retry then shows
    /// nothing: A shows, as for the stop hint (review of commit 19, Low 3 (c)).
    @Test(arguments: CacheCase.all) @MainActor
    func `in the session, a retry with tools on after A without, stopped at its call: the stop hint deleted takes the cache hint and the retry`(c: CacheCase) async throws {
        let script = Script([.stream(Script.text("A.")), R12.calling("call_1"), .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: c.dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.")
            #expect(h.rows == ["user Read my notes.", "assistant A."], "\(h.rows)")
            try await R17.retryStoppedAtItsCall(h)
            let cache = "hint \(P.toolsChanged)"
            let stop = "hint \(R12.cancelled)"
            #expect(h.rows == ["user Read my notes.", cache, stop], "\(h.rows)")
            #expect(h.records.contains("assistant toolUse  calls call_1"), "the file holds the call: \(h.records)")
            #expect(!A.liveRecords(h).contains { $0.hasPrefix("toolResult") }, "and no result: \(A.liveRecords(h))")
            #expect(h.script.bodies.count == 2, "the call never ran: no request after it")
            #expect(R12.noSwitcher(h))

            let cacheId = try A.row(h, cache).objectId
            let stopId = try A.row(h, stop).objectId
            let target = c.cacheHint ? cacheId : stopId
            let selects = R14.selects(h.store)
            c.way.run(target, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == target } }
            try await A.waitIdle(h)
            Self.expectOneSelectAtMost(R14.selects(h.store).subtracting(selects).map { h.store.tree.entry(id: $0)?.parentId }, h.store, "\(c)")
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))
            if c.cacheHint, c.way == .delete {
                let shown = ["user Read my notes.", stop]
                #expect(h.rows == shown, "\(h.rows)")
                #expect(A.liveRecords(h).contains("assistant toolUse  calls call_1"), "the retry stays: \(A.liveRecords(h))")
                #expect(R12.noSwitcher(h))
                await h.reopen()
                #expect(h.rows == shown, "\(h.rows)")
                return
            }
            let shown = ["user Read my notes.", "assistant A."]
            #expect(h.rows == shown, "\(h.rows)")
            #expect(h.store.tree.entry(id: cacheId)?.isErased == true, "the cache hint goes")
            #expect(h.store.tree.entry(id: stopId)?.isErased == true, "the stop hint goes")
            #expect(!A.liveRecords(h).contains("assistant toolUse  calls call_1"), "the call goes: \(A.liveRecords(h))")
            #expect(R12.noSwitcher(h))
            await h.reopen()
            #expect(h.rows == shown, "\(h.rows)")
            #expect(R12.noSwitcher(h))

            try await h.sendAndWait("And another.", tools: true)
            #expect(E.rows(h) == shown + ["user And another.", "assistant Next."], "\(h.rows)")
            let body = try #require(h.script.bodies.last)
            #expect(!E.carriesTools(body), "no call on the path: \(KWWKBridgeTests.messages(body))")
        }
    }

    // MARK: (b) A Message Deleted Below The Hint Of A Retry Whose Call Was Answered

    /// The review's Low 1 (b), commit 12's M-a shape (the probe 1cc865bd of commit 18, now a test): `u0 ─ a0`, then a
    /// retry stopped after its tool's result, `u0 ─ (s1 ─) c1 ─ r1 ─ h1`, and u2 sent below its hint, not answered.
    /// u2 deleted, as the session reaches the store (a single Delete with the hint right before it; Delete This And
    /// After with it in `before`): only h1 and u2 go. The retry's tool row still shows, so it stays: c1 keeps its call,
    /// and the turn ends on r1, with no select. Dynamic System Info on (s1) and off.
    @Test(arguments: Way.allCases, [false, true])
    func `a message deleted below the hint of a retry whose call was answered keeps the retry`(way: Way, dynamicInfo: Bool) throws {
        let what = "\(way), Dynamic System Info \(dynamicInfo ? "on" : "off")"
        var records = [
            Store.record(M.message("u0", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a0", parent: "u0", ms: 0, text: "first")),
        ]
        if dynamicInfo { records.append(R10.turnSystem("s1", parent: "u0")) }
        records += [
            E.calls("c1", parent: dynamicInfo ? "s1" : "u0", "call_1"),
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            R10.hint("h1", parent: "r1", "Stopped."),
            Store.record(M.message("u2", parent: "h1", ms: 0, text: "more")),
        ]
        try R14.withStore(records) { store, root throws in
            let written = try R14.selectsWritten(store) {
                switch way {
                case .delete: try store.erase(deleting: ["u2", "h1"])
                case .deleteThisAndAfter: try store.eraseSubtree(from: "u2", with: ["h1"])
                }
            }
            #expect(written.isEmpty, "\(what): \(written)")
            let kept = (dynamicInfo ? ["s1"] : []) + ["c1", "r1"]
            for file in [store, try Store.open(root)] {
                #expect(R17.live(file) == ["u0"] + kept, "\(what): \(R17.live(file))")
                for id in kept {
                    #expect(file.tree.entry(id: id)?.isErased == false, "\(what): \(id) stays")
                }
                #expect(file.tree.entry(id: "c1").map(ConversationTree.isInContext) == true, "\(what): c1 keeps its call")
                #expect(file.tree.entry(id: "h1")?.isErased == true, "\(what)")
                #expect(file.tree.entry(id: "u2")?.isErased == true, "\(what)")
                #expect(Self.rows(file) == ["u0", "r1"], "\(what): \(Self.rows(file))")
                #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree), "\(what)")
            }
        }
    }

    // MARK: (c) An Answered Message Deleted Below A Call-Only Retry's Hint

    /// The review's Low 1 (c): A, a retry stopped after its call (`R17.records`), then u2 sent below the stop hint and
    /// answered (b2). u2 deleted with a single Delete, which takes the hint right before it (`["u2", "h2"]`, as the session
    /// passes them): b2 stays and still shows, so the conversation went on below the retry (`versionRest` sees b2 in a
    /// later turn) and turn 1 does not change: the retry stays, c2 with its call, and both branches still lead at u1. No
    /// select is written. Dynamic System Info on and off.
    @Test(arguments: [false, true])
    func `an answered message deleted below a call-only retry's hint leaves turn 1 as it was`(dynamicInfo: Bool) throws {
        let what = "Dynamic System Info \(dynamicInfo ? "on" : "off")"
        let retry = R17.retry(dynamicInfo: dynamicInfo)
        let records = R17.records(dynamicInfo: dynamicInfo)
            + [Store.record(M.message("u2", parent: "h2", ms: 0, text: "more")), Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "two"))]
        try R14.withStore(records) { store, root throws in
            let written = try R14.selectsWritten(store) { try store.erase(deleting: ["u2", "h2"]) }
            #expect(written.isEmpty, "\(what): \(written)")
            for file in [store, try Store.open(root)] {
                #expect(R17.live(file) == ["u1"] + retry + ["b2"], "\(what): \(R17.live(file))")
                for id in retry + ["b2"] {
                    #expect(file.tree.entry(id: id)?.isErased == false, "\(what): \(id) stays")
                }
                #expect(file.tree.entry(id: "c2").map(ConversationTree.isInContext) == true, "\(what): c2 keeps its call")
                #expect(file.tree.entry(id: "h2")?.isErased == true, "\(what)")
                #expect(file.tree.entry(id: "u2")?.isErased == true, "\(what)")
                #expect(file.tree.branches(at: "u1").map(\.entryId) == ["a1", retry[0]], "\(what)")
                #expect(Self.rows(file) == ["u1", "b2"], "\(what): \(Self.rows(file))")
                #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree), "\(what)")
            }
        }
    }

    // MARK: (d) The Hint Of A Retry Whose Reply Says Something Besides Its Call

    /// What the retry's reply holds besides its call, which has no result.
    enum Besides: String, CaseIterable, Sendable {
        case text
        case thinking
    }

    /// The review's Low 1 (d): A, then a retry stopped after a reply with text, or with thinking, and a call with no
    /// result (`u1 ─ (s2 ─) c2 ─ h2`). Its stop hint deleted, either way: the reply's row still shows, so nothing else
    /// goes: c2 keeps its call, the turn stays on it, the switcher lists A, and no select is written. Dynamic System Info
    /// on and off.
    @Test(arguments: Besides.allCases, Way.allCases)
    func `the hint of a retry whose reply says something besides its call takes nothing else`(besides: Besides, way: Way) throws {
        for dynamicInfo in [false, true] {
            let what = "\(besides), \(way), Dynamic System Info \(dynamicInfo ? "on" : "off")"
            let retry = R17.retry(dynamicInfo: dynamicInfo)
            var content: [PIContentBlock] = switch besides {
            case .text: [.text(PITextContent(text: "Let me look."))]
            case .thinking: [.thinking(PIThinkingContent(thinking: "Which notes?"))]
            }
            content.append(.toolCall(PIToolCallContent(id: "call_2", name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))))
            var records = [
                Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            ]
            if dynamicInfo { records.append(R10.turnSystem("s2", parent: "u1")) }
            records.append(FDConvStore.Record(id: "c2", parentId: dynamicInfo ? "s2" : "u1", body: .message(.assistant(PIAssistantMessage(
                content: content, api: "openai-completions", provider: "host", model: "m", stopReason: "toolUse", timestamp: 0,
            )))))
            records.append(R10.hint("h2", parent: "c2", "Stopped."))
            try R14.withStore(records) { store, root throws in
                #expect(Self.rows(store) == ["u1", "c2", "h2"], "\(what): \(Self.rows(store))")
                let written = try R14.selectsWritten(store) { try R14.delete("h2", way, in: store) }
                #expect(written.isEmpty, "\(what): \(written)")
                for file in [store, try Store.open(root)] {
                    #expect(file.tree.entry(id: "h2")?.isErased == true, "\(what)")
                    for id in retry {
                        #expect(file.tree.entry(id: id)?.isErased == false, "\(what): \(id) stays")
                    }
                    #expect(file.tree.entry(id: "c2").map(ConversationTree.isInContext) == true, "\(what): c2 keeps its call")
                    #expect(R17.live(file) == ["u1"] + retry, "\(what): \(R17.live(file))")
                    #expect(Self.rows(file) == ["u1", "c2"], "\(what): \(Self.rows(file))")
                    #expect(Array(FDConvDisplayRows.branchVersions(of: file.tree).keys) == ["c2"], "\(what): the switcher lists A")
                    #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree), "\(what)")
                }
            }
        }
    }

    // MARK: Low 2: The Rows Delete This And After Takes With The Record

    /// `u1 ─ x1 ─ hx` (an older reply and its hint: another branch), and the branch shown, `u1 ─ a1 ─ hA ─ u2 ─ b2 ─ h3 ─
    /// u3 ─ b3` (hA a hint below A, h3 the hint right before u3).
    static func branchRecords() -> [FDConvStore.Record] {
        [
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("x1", parent: "u1", ms: 0, text: "older")),
            R10.hint("hx", parent: "x1", "Stopped."),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.hint("hA", parent: "a1", "Stopped."),
            Store.record(M.message("u2", parent: "hA", ms: 0, text: "second")),
            Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "two")),
            R10.hint("h3", parent: "b2", "Stopped."),
            Store.record(M.message("u3", parent: "h3", ms: 0, text: "third")),
            Store.record(T.assistant("b3", parent: "u3", ms: 0, text: "three")),
        ]
    }

    /// The review's Low 2: `eraseSubtree(from:with:)` takes from `before` only the supplement rows shown right before the
    /// record, one run (`supplementRows(before:)`, what the session collects), and leaves any other id alone: a message
    /// of the user (u2), a hint further up (hA, with u2 and b2 between), a reply and a hint of another branch (x1, hx),
    /// an id the file does not have. Those would have been erased on their own, leaving what hangs below them. The store
    /// hands them to `ignoresBefore`, which logs them as an error in every build (Release included) and asserts in DEBUG;
    /// here the test takes the ids instead, to see the release path: the delete then does what it does with only h3, to
    /// the select. The run passes the records that make no row (a turn's system record, a reply with only calls): before
    /// u2 below a retry with the prompt cache's hint, it is h2 and hc.
    @Test
    func `Delete This And After takes from before only the supplement rows right before the record`() throws {
        try R14.withStore(Self.branchRecords()) { store, root throws in
            #expect(store.supplementRows(before: "u3") == ["h3"])
            #expect(store.supplementRows(before: "u2") == ["hA"])
            #expect(store.supplementRows(before: "b3").isEmpty)
            #expect(store.supplementRows(before: "x1").isEmpty)
            #expect(store.supplementRows(before: "missing").isEmpty)

            var ignored: [Set<String>] = []
            store.ignoresBefore = { ignored.append($0) }
            let written = try R14.selectsWritten(store) {
                try store.eraseSubtree(from: "u3", with: ["h3", "u2", "hA", "x1", "hx", "missing"])
            }
            #expect(ignored == [["u2", "hA", "x1", "hx", "missing"]], "\(ignored)")

            try R14.withStore(Self.branchRecords()) { twin, _ throws in
                twin.ignoresBefore = { Issue.record("only the rows right before u3: \($0)") }
                let twinWritten = try R14.selectsWritten(twin) { try twin.eraseSubtree(from: "u3", with: ["h3"]) }
                #expect(written.map { $0 ?? "" } == twinWritten.map { $0 ?? "" }, "\(written) \(twinWritten)")
                let erased = { (file: FDConvStore) in Set(file.tree.entries.filter { $0.isErased && !FDConvStore.isSelect($0) }.map(\.id)) }
                #expect(erased(store) == ["u3", "b3", "h3"], "\(erased(store))")
                #expect(erased(store) == erased(twin))
                for file in [store, try Store.open(root)] {
                    #expect(R17.live(file) == R17.live(twin), "\(R17.live(file))")
                    #expect(R17.live(file) == ["u1", "a1", "hA", "u2", "b2"], "\(R17.live(file))")
                    for id in ["x1", "hx", "a1", "hA", "u2", "b2"] {
                        #expect(file.tree.entry(id: id)?.isErased == false, "\(id) stays")
                    }
                    #expect(file.tree.branches(at: "u1").map(\.entryId) == ["x1", "a1"])
                    #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree))
                }
            }
        }
        try R14.withStore(Self.cacheRecords() + [Store.record(M.message("u2", parent: "h2", ms: 0, text: "more"))]) { store, _ throws in
            #expect(store.supplementRows(before: "u2") == ["h2", "hc"])
            #expect(store.supplementRows(before: "h2") == ["hc"])
            #expect(store.supplementRows(before: "hc").isEmpty)
        }
    }
}
