@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 12's fixes of the review of commit 11 (Ato) in the conversation itself: a retried reply that used tools, its
/// text deleted, opens the reply before the retry, its calls, results and hints gone with it (M-1, and the PM's case of
/// tools switched on before the retry, msg 5409); a turn with no reply left shows no switcher of the next, and a message of the
/// user after the first record of a branch starts the next turn (L-a). On the 6.0 path with the development switch on.
/// The files of deleted conversations (L-b, L-c) are in `FDConvReviewElevenFilesTests`, the request timeout in
/// `FDConvReviewElevenNetworkTests`.
@Suite(.serialized, .globalAppState)
struct FDConvReviewElevenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias R9 = FDConvReviewNineTests
    typealias R10 = FDConvReviewTenTests
    typealias St = FDConvStreamingTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script
    typealias Call = FDConvSessionTests.Call
    typealias Harness = FDConvSessionTests.Harness
    typealias P = FDConvPromptCacheTests

    /// The two ways the menu deletes a reply.
    enum Way: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case delete
        case deleteThisAndAfter

        var testDescription: String { self == .delete ? "Delete" : "Delete This And After" }

        @MainActor
        func run(_ id: String, _ h: Harness) {
            switch self {
            case .delete: h.session.delete(messageIdentifier: id)
            case .deleteThisAndAfter: h.session.deleteCurrentAndAfter(messageIdentifier: id)
            }
        }
    }

    struct ToolCase: Sendable, CustomTestStringConvertible {
        let dynamicInfo: Bool
        let rounds: Int
        var testDescription: String { "Dynamic System Info \(dynamicInfo ? "on" : "off"), \(rounds) round\(rounds == 1 ? "" : "s") of tools" }
    }

    static let toolCases = [ToolCase(dynamicInfo: true, rounds: 1), ToolCase(dynamicInfo: false, rounds: 1), ToolCase(dynamicInfo: true, rounds: 2), ToolCase(dynamicInfo: false, rounds: 2)]

    /// A reply that calls the notes tool (`PromptCacheTools.privateNotes`, which answers "Secret notes.").
    static func calling(_ id: String) -> Script.Reply {
        .stream(Script.calls([Call(id, "private_notes", #"{"reason":"Read my notes"}"#)]))
    }

    /// The rows with a switcher, each with the versions it lists.
    @MainActor
    static func switchers(_ h: Harness) -> [String] {
        zip(h.rows, h.session.messages).compactMap { row, message in
            let versions = h.session.previousVersions(of: message).map(\.document)
            return versions.isEmpty ? nil : "\(row): \(versions.joined(separator: ", "))"
        }
    }

    /// Retry from the message menu with the composer's tools on, until the reply `ending` shows.
    @MainActor
    static func retry(_ h: Harness, _ reply: String, until ending: String) async throws {
        ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
        defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }
        h.session.retry(byClearAfter: try A.row(h, "assistant \(reply)").objectId)
        try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant \(ending)") && h.session.currentTask == nil }
    }

    /// The rows without the prompt cache's hints (a request that no longer starts with the one before writes one, as
    /// today's path does: `FDConvPromptCacheTests`).
    @MainActor
    static func rows(_ h: Harness) -> [String] { h.rows.filter { !$0.hasPrefix("hint Inference cache reset") } }

    /// Whether a request carries a tool call or a tool's result.
    static func carriesTools(_ body: Data) -> Bool {
        KWWKBridgeTests.messages(body).contains { message in
            message["role"] as? String == "tool" || !((message["tool_calls"] as? [Any]) ?? []).isEmpty
        }
    }

    // MARK: M-1: The Text Of A Retried Reply That Used Tools, Deleted

    /// Ato's M-1: a reply A, retried as B, which called a tool (one round or two) and then wrote its text; then B's text
    /// deleted (its only row with a menu), with Delete or with Delete This And After. B's calls and results stayed: the
    /// turn opened on its tool rows with no reply and no switcher, A could not be reached, and the next message went on
    /// below B's results, its request carrying B's calls. Now B's calls and results go with its text (and the system
    /// record the retry wrote for its tools, and its sections with Dynamic System Info): A shows without a switcher,
    /// after a reopen too, and the next message goes on below A with none of B's tool steps in its request.
    @Test(arguments: Way.allCases, Self.toolCases) @MainActor
    func `a retried reply that used tools, its text deleted, shows the reply before the retry`(way: Way, toolCase: ToolCase) async throws {
        let calls = (1 ... toolCase.rounds).map { Self.calling("call_\($0)") }
        let script = Script([.stream(Script.text("A."))] + calls + [.stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: toolCase.dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            try await Self.retry(h, "A.", until: "B.")
            let toolRows = Array(repeating: "toolHint ", count: toolCase.rounds)
            #expect(Self.rows(h) == ["user Read my notes."] + toolRows + ["assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.") == ["A."])
            let steps = A.liveRecords(h).filter { $0.hasPrefix("toolResult") || $0.contains(" calls ") }
            #expect(steps.count == 2 * toolCase.rounds, "\(A.liveRecords(h))")
            let b = try A.row(h, "assistant B.").objectId
            let firstCall = try #require(h.store.tree.activePath.first { S.describe($0).hasSuffix(" calls call_1") })
            let turnRecord = try #require(h.store.tree.path(to: firstCall.id).dropLast().last { !FDConvStore.isHint($0) })
            #expect(FDConvStore.isTurnSystemRecord(turnRecord), "the retry's system record (its tools): \(S.records(h.store.tree))")

            way.run(b, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(!h.rows.contains { $0.hasPrefix("toolHint") }, "\(h.rows)")
            #expect(!A.liveRecords(h).contains { $0.hasPrefix("toolResult") || $0.contains(" calls ") }, "B's calls and results go: \(A.liveRecords(h))")
            #expect(h.store.tree.entry(id: turnRecord.id)?.isErased == true, "B's system record goes: \(A.liveRecords(h))")
            #expect(h.rows == ["user Read my notes.", "assistant A."], "every row of B's version goes, its hints too: \(h.rows)")
            try await R10.expectTurnOn("A.", showing: ["user Read my notes.", "assistant A."], sent: ["A."], h)
            let body = try #require(h.script.bodies.last)
            #expect(!Self.carriesTools(body), "no call or result of B in the next request: \(KWWKBridgeTests.messages(body))")
            #expect(Self.rows(h) == ["user Read my notes.", "assistant A.", "user And another.", "assistant Next."], "\(h.rows)")
        }
    }

    /// The PM's case on commit 11's build (msg 5409): A answered with tools off; tools switched on in the composer, then
    /// a retry B, which shows the prompt cache's hint ("the available tools changed"), its tool row, then its text. B's
    /// text deleted (Delete, or Delete This And After) left the hint and the tool row, no reply and no switcher, a reopen
    /// the same, and the next message went on below the tool row. Now everything of B's version, from the fork down,
    /// goes with its text (its system record, the hint, the call and its result): A shows without a switcher, after a
    /// reopen too, and the next message goes on below A with none of B's tool steps in its request.
    @Test(arguments: Way.allCases, [true, false]) @MainActor
    func `a retry made after tools were switched on, its text deleted, shows the reply before the retry`(way: Way, dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), Self.calling("call_1"), .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.")
            #expect(h.rows == ["user Read my notes.", "assistant A."], "\(h.rows)")
            try await Self.retry(h, "A.", until: "B.")
            #expect(h.rows == ["user Read my notes.", "hint \(P.toolsChanged)", "toolHint ", "assistant B."], "\(h.rows)")
            #expect(try A.versions(h, "assistant B.") == ["A."])
            let version = h.store.tree.activePath.drop { S.describe($0) != "user Read my notes." }.dropFirst()
                .filter { ConversationTree.isInContext($0) && !FDConvStore.isSelect($0) }
            #expect(version.contains(where: FDConvStore.isHint) && version.contains(where: FDConvStore.isTurnSystemRecord), "\(S.records(h.store.tree))")
            #expect(version.filter { S.describe($0).hasPrefix("toolResult") || S.describe($0).contains(" calls ") }.count == 2, "\(S.records(h.store.tree))")
            let b = try A.row(h, "assistant B.").objectId

            way.run(b, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(h.rows == ["user Read my notes.", "assistant A."], "\(h.rows)")
            for entry in version {
                #expect(h.store.tree.entry(id: entry.id)?.isErased == true, "B's version goes whole: \(S.describe(entry)) stays")
            }
            #expect(!A.liveRecords(h).contains { $0.hasPrefix("toolResult") || $0.contains(" calls ") }, "\(A.liveRecords(h))")
            try await R10.expectTurnOn("A.", showing: ["user Read my notes.", "assistant A."], sent: ["A."], h)
            let body = try #require(h.script.bodies.last)
            #expect(!Self.carriesTools(body), "no call or result of B in the next request: \(KWWKBridgeTests.messages(body))")
        }
    }

    /// No regression, as today: the only reply of a turn, which called a tool and then wrote its text, the text deleted
    /// either way. No other reply of the turn is there to show: the call and its result stay (the tool row shows), after
    /// a reopen too, and the next message goes on below the result, its request carrying the call and the result.
    @Test(arguments: Way.allCases) @MainActor
    func `the only reply of a turn that used a tool keeps its tool row when its text is deleted, as today`(way: Way) async throws {
        let script = Script([Self.calling("call_1"), .stream(Script.text("B.")), .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: true, script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            #expect(Self.rows(h) == ["user Read my notes.", "toolHint ", "assistant B."], "\(h.rows)")
            let b = try A.row(h, "assistant B.").objectId

            way.run(b, h)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            #expect(Self.rows(h) == ["user Read my notes.", "toolHint "], "\(h.rows)")
            #expect(A.liveRecords(h).filter { $0.hasPrefix("toolResult") || $0.contains(" calls ") }.count == 2, "\(A.liveRecords(h))")
            await h.reopen()
            #expect(Self.rows(h) == ["user Read my notes.", "toolHint "], "\(h.rows)")
            #expect(h.session.messages.allSatisfy { h.session.previousVersions(of: $0).isEmpty })
            try await h.sendAndWait("And another.", tools: true)
            #expect(Self.rows(h) == ["user Read my notes.", "toolHint ", "user And another.", "assistant Next."], "\(h.rows)")
            let body = try #require(h.script.bodies.last)
            #expect(KWWKToolBridgeTests.toolTexts(body)["call_1"] == "Secret notes.", "\(KWWKBridgeTests.messages(body))")
        }
    }

    /// No regression, as today: a retried reply that used a tool, the conversation gone on below it, then its text
    /// deleted (Delete; Delete This And After takes what is below too). The call and its result stay, with the message
    /// and the reply below them, after a reopen too; the turn has no reply row left, so its switcher shows where it ends,
    /// as a message was written below (L-a; findings 9 and 10 of the review of the merge with 710). Then Delete This
    /// And After on the message below (review of commit 12, M-a: the walk went from its reply past the message into the
    /// turn above, erased B's call and result, and opened A): only the message's turn goes, the tool row stays. With
    /// Dynamic System Info on and off (review of commit 13).
    @Test(arguments: [true, false]) @MainActor
    func `a retried reply that used a tool keeps its tool row when the conversation went on below it`(dynamicInfo: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), Self.calling("call_1"), .stream(Script.text("B.")), .stream(Script.text("Two.")), .stream(Script.text("Next."))])
        try await S.run(tools: [PromptCacheTools.privateNotes], dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Read my notes.", tools: true)
            try await Self.retry(h, "A.", until: "B.")
            try await h.sendAndWait("Second.", tools: true)
            #expect(Self.rows(h) == ["user Read my notes.", "toolHint ", "assistant B.", "user Second.", "assistant Two."], "\(h.rows)")
            let b = try A.row(h, "assistant B.").objectId

            h.session.delete(messageIdentifier: b)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == b } }
            try await A.waitIdle(h)
            let expected = ["user Read my notes.", "toolHint ", "user Second.", "assistant Two."]
            #expect(Self.rows(h) == expected, "\(h.rows)")
            #expect(A.liveRecords(h).filter { $0.hasPrefix("toolResult") || $0.contains(" calls ") }.count == 2, "\(A.liveRecords(h))")
            #expect(Self.switchers(h) == ["user Read my notes.: A."], "\(h.rows)")
            await h.reopen()
            #expect(Self.rows(h) == expected, "\(h.rows)")
            #expect(Self.switchers(h) == ["user Read my notes.: A."], "\(h.rows)")

            let second = try A.row(h, "user Second.").objectId
            h.session.deleteCurrentAndAfter(messageIdentifier: second)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == second } }
            try await A.waitIdle(h)
            #expect(Self.rows(h) == ["user Read my notes.", "toolHint "], "the turn above stays as it was: \(h.rows)")
            #expect(A.liveRecords(h).filter { $0.hasPrefix("toolResult") || $0.contains(" calls ") }.count == 2, "\(A.liveRecords(h))")
            await h.reopen()
            #expect(Self.rows(h) == ["user Read my notes.", "toolHint "], "\(h.rows)")
        }
    }

    // MARK: M-1 In The File

    /// A reply that calls `call` and has nothing else.
    static func calls(_ id: String, parent: String, _ call: String, text: String? = nil) -> FDConvStore.Record {
        var content: [PIContentBlock] = text.map { [.text(PITextContent(text: $0))] } ?? []
        content.append(.toolCall(PIToolCallContent(id: call, name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))))
        return FDConvStore.Record(id: id, parentId: parent, body: .message(.assistant(PIAssistantMessage(
            content: content, api: "openai-completions", provider: "host", model: "m", stopReason: "toolUse", timestamp: 0,
        ))))
    }

    /// M-1 in the file: below a deleted text, the version's calls and results (two rounds), its system record, and the
    /// hint below the text go, the calls taken out of the records; the turn opens on the other version. Delete This And
    /// After the same.
    @Test(arguments: Way.allCases)
    func `the tool steps of a deleted version go with its text, beside another version`(way: Way) throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            Self.calls("c1", parent: "s2", "call_1"),
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            Self.calls("c2", parent: "r1", "call_2"),
            Store.record(T.result("r2", parent: "c2", ms: 0, call: "call_2")),
            Store.record(T.assistant("b1", parent: "r2", ms: 0, text: "retry")),
            R10.hint("h1", parent: "b1", "Stopped."),
        ]) { store in
            #expect(R10.shown(store) == ["u1", "s2", "c1", "r1", "c2", "r2", "b1", "h1"])
            switch way {
            case .delete:
                let left = try R10.delete("b1", in: store)
                #expect(left == ["s2", "c1", "r1", "c2", "r2", "h1"], "\(left.sorted())")
            case .deleteThisAndAfter:
                try store.eraseSubtree(from: "b1")
            }
            #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
            #expect(store.tree.branches(at: "u1").map(\.entryId) == ["a1"])
            for id in ["c1", "c2"] {
                let entry = try #require(store.tree.entry(id: id))
                #expect(entry.isErased && !ConversationTree.keepsToolCalls(entry), "\(id) keeps no call")
            }
            #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
        }
    }

    /// M-1 in the file, the PM's case: a retry's prompt cache hint, above its tool steps or above its reply alone (tools
    /// switched on, none called), goes with the reply's text beside another version, with its system record. With the
    /// conversation gone on below the reply (Delete: Delete This And After takes what is below too), they stay.
    @Test(arguments: Way.allCases)
    func `a retry's prompt cache hint goes with its text, beside another version`(way: Way) throws {
        for called in [true, false] {
            var records = [
                Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
                R10.turnSystem("s2", parent: "u1"),
                R10.hint("hc", parent: "s2", P.toolsChanged),
            ]
            if called { records += [Self.calls("c1", parent: "hc", "call_1"), Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1"))] }
            records.append(Store.record(T.assistant("b1", parent: called ? "r1" : "hc", ms: 0, text: "retry")))
            let version = ["s2", "hc"] + (called ? ["c1", "r1"] : [])
            try R10.withStore(records) { store throws in
                #expect(R10.shown(store) == ["u1", "s2", "hc"] + (called ? ["c1", "r1"] : []) + ["b1"])
                switch way {
                case .delete:
                    let left = try R10.delete("b1", in: store)
                    #expect(left == Set(version), "called: \(called), \(left.sorted())")
                case .deleteThisAndAfter:
                    try store.eraseSubtree(from: "b1")
                }
                #expect(R10.shown(store) == ["u1", "a1"], "called: \(called), \(R10.shown(store))")
                #expect(version.allSatisfy { store.tree.entry(id: $0)?.isErased == true }, "called: \(called)")
                #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
            }
        }
        guard way == .delete else { return }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            R10.turnSystem("s2", parent: "u1"),
            R10.hint("hc", parent: "s2", P.toolsChanged),
            Self.calls("c1", parent: "hc", "call_1"),
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
            Store.record(M.message("u2", parent: "b1", ms: 0, text: "more")),
            Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            #expect(try R10.delete("b1", in: store).isEmpty)
            #expect(R10.shown(store) == ["u1", "s2", "hc", "c1", "r1", "u2", "b2"], "\(R10.shown(store))")
        }
    }

    /// The tool steps that stay (as today): those of the only reply of a turn; those the conversation went on below (a
    /// message under the text); and those below a reply with text of its own before the calls, which still shows, with
    /// the switcher to the other version.
    @Test
    func `tool steps of the only reply, below which the conversation went on, or after a reply with text, stay`() throws {
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Self.calls("c1", parent: "u1", "call_1"),
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "only")),
        ]) { store throws in
            #expect(try R10.delete("b1", in: store).isEmpty)
            #expect(R10.shown(store) == ["u1", "c1", "r1"], "\(R10.shown(store))")
        }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Self.calls("c1", parent: "u1", "call_1"),
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
            Store.record(M.message("u2", parent: "b1", ms: 0, text: "more")),
            Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            #expect(try R10.delete("b1", in: store).isEmpty)
            #expect(R10.shown(store) == ["u1", "c1", "r1", "u2", "b2"], "\(R10.shown(store))")
        }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Self.calls("c1", parent: "u1", "call_1", text: "Let me look."),
            Store.record(T.result("r1", parent: "c1", ms: 0, call: "call_1")),
            Store.record(T.assistant("b1", parent: "r1", ms: 0, text: "retry")),
        ]) { store throws in
            #expect(try R10.delete("b1", in: store).isEmpty)
            #expect(R10.shown(store) == ["u1", "c1", "r1"], "\(R10.shown(store))")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree)["c1"]?.count == 1, "\(FDConvDisplayRows.branchVersions(of: store.tree))")
        }
    }

    // MARK: L-a: A Stopped Retry Deleted After The Conversation Went On

    /// Ato's L-a (the PM saw it too on commit 11's build, msg 5411): a reply A retried as B, B stopped mid-stream (its
    /// stop hint below it), then a message sent and answered below the hint, then B deleted. B goes, the hint, the
    /// message and its reply stay (as today); but the switcher of the first turn went on the next turn's reply, choosing
    /// A there hid the message and its reply. Now the next turn's reply has only its own (here, after a retry of it). The
    /// first turn, with no reply row left, has its switcher where it ends, after a reopen too: a message was written below
    /// it, so A and that message can each be opened from the other (findings 9 and 10 of the review of the merge with
    /// 710). A opened before the delete (and the branch opened again from A's switcher) lists B's stopped reply, its
    /// turn's; A opened after the delete lists what stands below the hint.
    @Test(arguments: [true, false], [false, true]) @MainActor
    func `a stopped retry deleted after the conversation went on leaves no switcher on the next turn`(dynamicInfo: Bool, lookedAtA: Bool) async throws {
        let script = Script([.stream(Script.text("A.")), .held(St.partial, then: St.rest), .stream(Script.text("Two.")), .stream(Script.text("Two again."))])
        try await S.run(dynamicInfo: dynamicInfo, script: script) { h in
            try await h.sendAndWait("Name a fruit.")
            let a = try A.row(h, "assistant A.").objectId
            h.session.retry(byClearAfter: a)
            try await St.waitForPartial(h)
            h.session.cancelCurrentTask {}
            let cancelled = InferenceUserCancellationError().localizedDescription
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("hint \(cancelled)") }
            try await A.waitIdle(h)
            try await h.sendAndWait("Another fruit.")
            let before = ["user Name a fruit.", "assistant Partial", "hint \(cancelled)", "user Another fruit.", "assistant Two."]
            #expect(Self.rows(h) == before, "\(h.rows)")
            #expect(try A.versions(h, "assistant Partial") == ["A."])
            #expect(try A.versions(h, "assistant Two.").isEmpty)
            let partial = try A.row(h, "assistant Partial").objectId

            if lookedAtA {
                let versionA = try #require(h.session.previousVersions(of: try A.row(h, "assistant Partial")).first { $0.document == "A." })
                h.session.restorePreviousVersion(id: versionA.id, for: partial)
                try await ConvTest.waitUntil { h.rows.contains("assistant A.") }
                try await A.waitIdle(h)
                #expect(Self.rows(h) == ["user Name a fruit.", "assistant A."], "\(h.rows)")
                #expect(try A.versions(h, "assistant A.") == ["Partial"], "A lists its turn's other reply, never the next turn's")
                let versionB = try #require(h.session.previousVersions(of: try A.row(h, "assistant A.")).first { $0.document == "Partial" })
                h.session.restorePreviousVersion(id: versionB.id, for: a)
                try await ConvTest.waitUntil { h.rows.contains("assistant Two.") }
                try await A.waitIdle(h)
                #expect(Self.rows(h) == before, "the branch opens again where it was: \(h.rows)")
            }

            h.session.delete(messageIdentifier: partial)
            try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == partial } }
            try await A.waitIdle(h)
            let expected = ["user Name a fruit.", "hint \(cancelled)", "user Another fruit.", "assistant Two."]
            #expect(Self.rows(h) == expected, "\(h.rows)")
            #expect(Self.switchers(h) == ["user Name a fruit.: A."], "\(h.rows)")
            await h.reopen()
            #expect(Self.rows(h) == expected, "\(h.rows)")
            #expect(Self.switchers(h) == ["user Name a fruit.: A."], "after a reopen: \(h.rows)")

            h.session.retry(byClearAfter: try A.row(h, "assistant Two.").objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.rows.contains("assistant Two again.") && h.session.currentTask == nil }
            #expect(Self.rows(h) == ["user Name a fruit.", "hint \(cancelled)", "user Another fruit.", "assistant Two again."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Two again.") == ["Two."], "only the second turn's own switcher")

            // A's branch open: its switcher leads back to the message.
            try h.store.select(leaf: a)
            await h.reopen()
            #expect(Self.rows(h) == ["user Name a fruit.", "assistant A."], "\(h.rows)")
            #expect(Self.switchers(h) == ["assistant A.: Two again."], "\(h.rows)")
        }
    }

    /// L-a in the file: below the fork, a turn whose reply was deleted (or that never had one: a stop before the reply),
    /// then a message and its reply. The message starts the next turn: no switcher on its reply, but where the first turn
    /// ends (findings 9 and 10 of the review of the merge with 710). A message of the user
    /// deleted after the turn's reply ends the turn too: the switcher stays on the turn's own reply. And with the other
    /// version open, what stands below the hint is there for the branch.
    @Test
    func `a message of the user after the first record of a branch starts the next turn`() throws {
        for stoppedBeforeReply in [false, true] {
            var records = [
                Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
                Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
                R10.turnSystem("s2", parent: "u1"),
            ]
            records += stoppedBeforeReply ? [] : [Store.record(T.assistant("b1", parent: "s2", ms: 0, text: "partial"))]
            records += [
                R10.hint("h1", parent: stoppedBeforeReply ? "s2" : "b1", "Stopped."),
                Store.record(M.message("u2", parent: "h1", ms: 0, text: "more")),
                Store.record(T.assistant("r2", parent: "u2", ms: 0, text: "two")),
            ]
            try R10.withStore(records) { store throws in
                if !stoppedBeforeReply { try store.erase(["b1"]) }
                #expect(R10.shown(store) == ["u1", "s2", "h1", "u2", "r2"], "\(R10.shown(store))")
                let below = FDConvDisplayRows.branchVersions(of: store.tree)
                #expect(below.mapValues { $0.map { $0["document"] as? String } } == ["u1": ["first"]], "\(below)")
                try store.select(leaf: "a1")
                #expect(R10.shown(store) == ["u1", "a1"], "\(R10.shown(store))")
                let back = FDConvDisplayRows.branchVersions(of: store.tree)
                #expect(back.mapValues { $0.map { $0["document"] as? String } } == ["a1": ["two"]], "\(back)")
            }
        }
        try R10.withStore([
            Store.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Store.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Store.record(T.assistant("b1", parent: "u1", ms: 0, text: "retry")),
            Store.record(M.message("u2", parent: "b1", ms: 0, text: "more")),
            Store.record(T.assistant("r2", parent: "u2", ms: 0, text: "two")),
        ]) { store throws in
            try store.erase(["u2"])
            #expect(R10.shown(store) == ["u1", "b1", "r2"], "\(R10.shown(store))")
            let versions = FDConvDisplayRows.branchVersions(of: store.tree)
            #expect(Array(versions.keys) == ["b1"] && versions["b1"]?.map { $0["document"] as? String } == ["first"], "\(versions)")
        }
    }
}
