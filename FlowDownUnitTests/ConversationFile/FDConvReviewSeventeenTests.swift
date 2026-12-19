@preconcurrency @testable import FlowDown
import Combine
import Foundation
@testable import Storage
import Testing

/// Commit 18's fix of the PM's decision on commit 17's open point (msg 5466) and of the PM's review of commit 17 (msg
/// 5468), with the tests they asked for. The stop hint of a retry stopped after its tool call, before any result,
/// deleted beside another version, or erased as the row right before a message deleted below it: the retry then shows
/// nothing in its turn, so the rest of it goes (the reply with only the call, and the system record a retry writes when
/// the sections changed, as with Dynamic System Info on) and the other version opens, with no switcher: the version rule
/// (PM msg 5414). A retry that still shows something keeps everything, as before. In the file, as the session's two menu
/// actions reach it, and once in the session.
@Suite(.serialized, .globalAppState)
struct FDConvReviewSeventeenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R10 = FDConvReviewTenTests
    typealias R12 = FDConvReviewTwelveTests
    typealias R13 = FDConvReviewThirteenTests
    typealias R14 = FDConvReviewFourteenTests
    typealias R16 = FDConvReviewSixteenTests
    typealias E = FDConvReviewElevenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Way = FDConvReviewElevenTests.Way

    /// `u1 ─ a1` (A), then a retry stopped after its tool call, before any result: `u1 ─ s2 ─ c2 ─ h2` with Dynamic
    /// System Info on (s2 the system record the retry wrote: the sections changed), `u1 ─ c2 ─ h2` with it off. c2 holds
    /// only the call (hidden: no result), h2 is the stop hint. Without `another`, no A: the retry is the turn's only send.
    static func records(dynamicInfo: Bool, another: Bool = true) -> [FDConvStore.Record] {
        var records = [Store.record(M.message("u1", parent: nil, ms: 0, text: "q"))]
        if another { records.append(Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first"))) }
        if dynamicInfo { records.append(R10.turnSystem("s2", parent: "u1")) }
        records.append(E.calls("c2", parent: dynamicInfo ? "s2" : "u1", "call_2"))
        records.append(R10.hint("h2", parent: "c2", "Stopped."))
        return records
    }

    /// The retry's records above its stop hint.
    static func retry(dynamicInfo: Bool) -> [String] { (dynamicInfo ? ["s2"] : []) + ["c2"] }

    /// The live records of the active branch, selects and context edits left out: the rows the branch can show.
    static func live(_ store: FDConvStore) -> [String] {
        store.tree.activePath.filter { !$0.isErased && !FDConvStore.isSelect($0) && !FDConvStore.isContextEdit($0) }.map(\.id)
    }

    /// What the PM's rule leaves, after the delete and after a reopen: A shows, with no switcher; the retry and the
    /// records `gone` are erased, c2 with its call; at most one select was written, under a1 (`written`: without an edit
    /// of u1, the erased records are the file's last lines, and pi opens the branch of its last line, decision 1 of msg
    /// 5439), or on the active branch (below the edit of u1 written again under a1); u1 shows its edit.
    static func expectA(_ store: FDConvStore, root: URL, gone: [String], written: [String?], edit: Bool, _ what: String) throws {
        for file in [store, try Store.open(root)] {
            #expect(Self.live(file) == ["u1", "a1"], "\(what): \(Self.live(file))")
            for id in gone {
                #expect(file.tree.entry(id: id)?.isErased == true, "\(what): \(id) goes")
                #expect(R16.selects(under: id, file).isEmpty, "\(what): \(id)")
            }
            #expect(file.tree.entry(id: "c2").map(ConversationTree.isInContext) == false, "\(what): its call goes with it")
            #expect(file.tree.branches(at: "u1").map(\.entryId) == ["a1"], "\(what): \(file.tree.branches(at: "u1").map(\.entryId))")
            #expect(FDConvDisplayRows.branchVersions(of: file.tree).isEmpty, "\(what)")
            #expect(R13.shownText("u1", file) == (edit ? "q, edited" : "q"), "\(what)")
            if edit { #expect(R14.shownEdits(of: "u1", file).count == 1, "\(what)") }
            #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree), "\(what)")
        }
        #expect(written.count <= 1, "\(what): \(written)")
        for parent in written {
            #expect(store.tree.activePath.contains { $0.id == parent }, "\(what): \(written)")
        }
        if !edit { #expect(written == ["a1"], "\(what): \(written)") }
    }

    // MARK: The Stop Hint Of A Retry With Only A Tool Call, Deleted

    /// The PM's case (msgs 5466 and 5468, 1, 2 and 4): A, and a retry stopped after its call (`records`). The stop hint
    /// h2 deleted, either way: the retry shows nothing in its turn, so what is left of it goes, s2 and c2 (c2 with its
    /// call: no call is left unanswered), and A opens, with no switcher, the same with Dynamic System Info on or off. On
    /// commit 17, with it on, the lone s2 was the newest branch that leads: the turn opened on it, showing only the
    /// message, with a select under s2; with it off, c2 stayed (hidden) below u1 and A opened. With `edit`, the user's
    /// message rewritten while the hint showed (the edit hangs below the hint): it is carried to below a1, and s2's
    /// branch does not open again because of it.
    @Test(arguments: [false, true], Way.allCases)
    func `the stop hint of a retry with only a tool call, deleted, takes the retry and opens the version beside it`(dynamicInfo: Bool, way: Way) throws {
        for edit in [false, true] {
            let what = "Dynamic System Info \(dynamicInfo ? "on" : "off"), \(way), edit \(edit)"
            let retry = Self.retry(dynamicInfo: dynamicInfo)
            try R14.withStore(Self.records(dynamicInfo: dynamicInfo)) { store, root throws in
                #expect(Self.live(store) == ["u1"] + retry + ["h2"], "\(what): \(Self.live(store))")
                #expect(store.tree.branches(at: "u1").map(\.entryId) == ["a1", retry[0]], "\(what)")
                if edit { _ = try store.editMessage("u1", text: "q, edited") }
                let written = try R14.selectsWritten(store) { try R14.delete("h2", way, in: store) }
                try Self.expectA(store, root: root, gone: retry + ["h2"], written: written, edit: edit, what)
            }
        }
    }

    // MARK: The Message Sent Below The Stop Hint, Deleted

    /// The PM's second path (msg 5468, 3): the user sent u2 below the stop hint (the active leaf), then deleted u2. The
    /// session erases the hint right before u2 with it (today deletes the supplement rows before a message): Delete This
    /// And After on u2 (answered or not) erases it in the same write now (`eraseSubtree(from:with:)`; it went in a write
    /// of its own, which never reached the rule), a single Delete of u2 with no reply in the same ids. The retry then
    /// shows nothing in turn 1: it goes, and A opens, Dynamic System Info on or off alike. On commit 17, with it on, turn
    /// 1 showed only the question.
    @Test(arguments: [false, true], Way.allCases)
    func `the message sent below the stop hint, deleted, takes the retry and opens the version beside it`(dynamicInfo: Bool, way: Way) throws {
        for answered in way == .delete ? [false] : [false, true] {
            let what = "Dynamic System Info \(dynamicInfo ? "on" : "off"), \(way), u2 answered \(answered)"
            let retry = Self.retry(dynamicInfo: dynamicInfo)
            var records = Self.records(dynamicInfo: dynamicInfo) + [Store.record(M.message("u2", parent: "h2", ms: 0, text: "more"))]
            if answered { records.append(Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "two"))) }
            try R14.withStore(records) { store, root throws in
                #expect(Self.live(store) == ["u1"] + retry + ["h2", "u2"] + (answered ? ["b2"] : []), "\(what): \(Self.live(store))")
                let written = try R14.selectsWritten(store) {
                    switch way {
                    case .delete: try store.erase(deleting: ["u2", "h2"])
                    case .deleteThisAndAfter: try store.eraseSubtree(from: "u2", with: ["h2"])
                    }
                }
                try Self.expectA(store, root: root, gone: retry + ["h2", "u2"] + (answered ? ["b2"] : []), written: written, edit: false, what)
            }
        }
    }

    // MARK: The Rule's Conditions

    /// The shapes where the hint deleted takes nothing else (msg 5468, 1, and the review's negatives).
    enum Unchanged: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// No A: the retry is the turn's only send.
        case noOtherVersion
        /// The stop hint of a reply with text: the reply row still shows, and the switcher still lists A.
        case textReply
        /// A message and its reply below the hint: the conversation went on (a single Delete of the hint only).
        case messageBelow
        /// The other branch shows only a hint too (a send stopped before any reply): it is no version.
        case otherOnlyAHint
        /// The call answered (stopped after the tool's result): its tool row still shows.
        case answeredCall

        var testDescription: String {
            switch self {
            case .noOtherVersion: "no other version"
            case .textReply: "the stop hint of a text reply"
            case .messageBelow: "a message below the hint"
            case .otherOnlyAHint: "the other branch only a hint"
            case .answeredCall: "the call answered"
            }
        }
    }

    /// The rule's conditions (msgs 5414 and 5468): the hint deleted, either way (a single Delete only with a message
    /// below it), takes nothing else when the turn has no other version with a reply row, when the retry still shows
    /// something (a reply row, a tool row), or when the conversation went on below it. Dynamic System Info on or off.
    /// At most one select is written, on the active branch. With no other version, or only a hint beside it (review of
    /// commit 18, Low 1 (e)), where the turn then ends is pinned too: at the message, or on the retry's system record
    /// (Dynamic System Info on: the tree opens the newest branch that leads, which a system record with nothing below it
    /// does, as on commit 17), or on the other branch's hint; the select goes under that leaf, as the erased hint is the
    /// file's last line (msg 5439, 1).
    @Test(arguments: Unchanged.allCases, [false, true])
    func `the stop hint deleted takes nothing else when the rule does not apply`(shape: Unchanged, dynamicInfo: Bool) throws {
        var records = [Store.record(M.message("u1", parent: nil, ms: 0, text: "q"))]
        switch shape {
        case .noOtherVersion, .messageBelow, .otherOnlyAHint, .answeredCall:
            switch shape {
            case .noOtherVersion: break
            case .otherOnlyAHint: records.append(R10.hint("h1", parent: "u1", "Stopped."))
            default: records.append(Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")))
            }
            if dynamicInfo { records.append(R10.turnSystem("s2", parent: "u1")) }
            records.append(E.calls("c2", parent: dynamicInfo ? "s2" : "u1", "call_2"))
            if shape == .answeredCall {
                records.append(Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")))
                records.append(R10.hint("h2", parent: "r2", "Stopped."))
            } else {
                records.append(R10.hint("h2", parent: "c2", "Stopped."))
            }
            if shape == .messageBelow {
                records += [Store.record(M.message("u2", parent: "h2", ms: 0, text: "more")), Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "two"))]
            }
        case .textReply:
            records.append(Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")))
            if dynamicInfo { records.append(R10.turnSystem("s2", parent: "u1")) }
            records.append(Store.record(T.assistant("b2", parent: dynamicInfo ? "s2" : "u1", ms: 0, text: "partial")))
            records.append(R10.hint("h2", parent: "b2", "Stopped."))
        }
        let kept: [String] = switch shape {
        case .textReply: (dynamicInfo ? ["s2"] : []) + ["b2"]
        case .answeredCall: Self.retry(dynamicInfo: dynamicInfo) + ["r2"]
        default: Self.retry(dynamicInfo: dynamicInfo)
        }
        // Where the turn ends with no version beside the retry: the leaf, the live branch to it, and so the select.
        let leaf: String? = switch shape {
        case .noOtherVersion: dynamicInfo ? "s2" : "u1"
        case .otherOnlyAHint: dynamicInfo ? "s2" : "h1"
        default: nil
        }
        for way in shape == .messageBelow ? [Way.delete] : Way.allCases {
            let what = "\(shape), Dynamic System Info \(dynamicInfo ? "on" : "off"), \(way)"
            try R14.withStore(records) { store, root throws in
                #expect(Self.live(store).contains("h2"), "\(what): \(Self.live(store))")
                let written = try R14.selectsWritten(store) { try R14.delete("h2", way, in: store) }
                #expect(written.count <= 1, "\(what): \(written)")
                for parent in written {
                    #expect(store.tree.activePath.contains { $0.id == parent }, "\(what): \(written)")
                }
                if let leaf {
                    #expect(written == [leaf], "\(what): \(written)")
                }
                for file in [store, try Store.open(root)] {
                    #expect(file.tree.entry(id: "h2")?.isErased == true, "\(what)")
                    for id in kept {
                        #expect(file.tree.entry(id: id)?.isErased == false, "\(what): \(id) stays")
                    }
                    if shape != .textReply {
                        #expect(file.tree.entry(id: "c2").map(ConversationTree.isInContext) == true, "\(what): c2 keeps its call")
                    }
                    switch shape {
                    case .textReply:
                        #expect(Self.live(file) == ["u1"] + kept, "\(what): \(Self.live(file))")
                        #expect(Array(FDConvDisplayRows.branchVersions(of: file.tree).keys) == ["b2"], "\(what): the switcher lists A")
                    case .messageBelow:
                        #expect(Self.live(file) == ["u1"] + kept + ["u2", "b2"], "\(what): \(Self.live(file))")
                    case .answeredCall:
                        #expect(Self.live(file) == ["u1"] + kept, "\(what): its tool row still shows: \(Self.live(file))")
                    case .noOtherVersion, .otherOnlyAHint:
                        let path = ["u1"] + (leaf == "u1" ? [] : leaf.map { [$0] } ?? [])
                        #expect(Self.live(file) == path, "\(what): \(Self.live(file))")
                        #expect(FDConvDisplayRows.branchVersions(of: file.tree).isEmpty, "\(what)")
                    }
                    #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree), "\(what)")
                }
            }
        }
    }

    // MARK: In The Session

    /// Retries "A." with the composer's tools on (`R12.retry`) and stops the retry as soon as its call's tool row appears,
    /// before the tool runs (kwwk's `beforeToolCall` sees the stop): the reply with the call is written, and no result.
    @MainActor
    static func retryStoppedAtItsCall(_ h: FDConvSessionTests.Harness) async throws {
        var stopped = false
        let stopping = h.session.messagesDidChange.sink { value in
            guard !stopped, value.0.contains(where: { $0.role == .toolHint }) else { return }
            stopped = true
            MainActor.assumeIsolated { h.session.cancelCurrentTask {} }
        }
        defer { stopping.cancel() }
        try await R12.retry(h, from: "assistant A.") { h.rows.contains("hint \(R12.cancelled)") }
        stopping.cancel()
        #expect(stopped)
    }

    /// What is deleted after the stop: the stop hint, or the message sent below it (Delete This And After: answered).
    struct SessionCase: Sendable, CustomTestStringConvertible {
        let way: Way
        let dynamicInfo: Bool
        let message: Bool

        static let all = [false, true].flatMap { dynamicInfo in
            [SessionCase(way: .delete, dynamicInfo: dynamicInfo, message: false), SessionCase(way: .deleteThisAndAfter, dynamicInfo: dynamicInfo, message: false),
             SessionCase(way: .deleteThisAndAfter, dynamicInfo: dynamicInfo, message: true)]
        }

        var testDescription: String {
            "\(way.testDescription) on the \(message ? "message below the hint" : "stop hint"), Dynamic System Info \(dynamicInfo ? "on" : "off")"
        }
    }

    /// The PM's case in the session (msg 5468, tests): "Read my notes." answered (A), retried with tools on and stopped
    /// after the reply with the call was written, before the tool ran (the stop as the call's tool row appears: the call
    /// is never run, kwwk's `beforeToolCall` sees the stop). The file then really holds the call with no result, and the
    /// turn shows the stop hint, no switcher. The hint deleted, either way, or "Continue." sent below it and deleted with
    /// Delete This And After (the session's hint right before it goes in the same write): A shows, with no switcher, the
    /// call gone from the file, after a reopen too, and the next message goes on below A. At most one select is written
    /// by the delete, on the active branch (review of commit 18, Low 1 (e)).
    @Test(arguments: SessionCase.all) @MainActor
    func `in the session, a retry stopped before its call ran, its hint or the message below deleted, shows A`(c: SessionCase) async throws {
        var replies: [Script.Reply] = [.stream(Script.text("A.")), R12.calling("call_1")]
        if c.message { replies.append(.stream(Script.text("Two."))) }
        replies.append(.stream(Script.text("Next.")))
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: c.dynamicInfo, script: Script(replies)) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            try await Self.retryStoppedAtItsCall(h)
            let hint = "hint \(R12.cancelled)"
            #expect(E.rows(h) == ["user Read my notes.", hint], "\(h.rows)")
            #expect(h.records.contains("assistant toolUse  calls call_1"), "the file holds the call: \(h.records)")
            #expect(!A.liveRecords(h).contains { $0.hasPrefix("toolResult") }, "and no result: \(A.liveRecords(h))")
            #expect(h.script.bodies.count == 2, "the call never ran: no request after it")
            #expect(R12.noSwitcher(h))

            var target = try A.row(h, hint).objectId
            if c.message {
                try await h.sendAndWait("Continue.", tools: true)
                #expect(E.rows(h) == ["user Read my notes.", hint, "user Continue.", "assistant Two."], "\(h.rows)")
                target = try A.row(h, "user Continue.").objectId
            }
            let selects = R14.selects(h.store)
            c.way.run(target, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == target } }
            try await A.waitIdle(h)
            let written = R14.selects(h.store).subtracting(selects).map { h.store.tree.entry(id: $0)?.parentId }
            #expect(written.count <= 1, "\(written)")
            for parent in written {
                #expect(h.store.tree.activePath.contains { $0.id == parent }, "\(written)")
            }
            let shown = ["user Read my notes.", "assistant A."]
            #expect(E.rows(h) == shown, "\(h.rows)")
            #expect(R12.noSwitcher(h))
            #expect(!A.liveRecords(h).contains("assistant toolUse  calls call_1"), "the call goes: \(A.liveRecords(h))")
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))
            await h.reopen()
            #expect(E.rows(h) == shown, "\(h.rows)")
            #expect(R12.noSwitcher(h))

            try await h.sendAndWait("And another.", tools: true)
            #expect(E.rows(h) == shown + ["user And another.", "assistant Next."], "\(h.rows)")
            let body = try #require(h.script.bodies.last)
            #expect(!E.carriesTools(body), "no call on the path: \(KWWKBridgeTests.messages(body))")
        }
    }
}
