@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Commit 20: the PM's review of commit 19. `FDConvStore.supplementRows(before:)` walks the roles of the items shown
/// (`FDConvDisplayRows.rowRole(of:)`, `rows(of:)`'s rules) instead of building the rows (Low 2): every item gets the role
/// of the row the view builds for it. The tests Low 3 asked for: the run before a record of a branch not shown (a), and
/// the web searches (a tool's result with the search, a legacy step) and a converted attachment's hint, in the store and
/// through the session: the store takes what the session passes (b).
@Suite(.serialized, .globalAppState)
struct FDConvReviewNineteenTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias RT = FDConvReviewTests
    typealias R10 = FDConvReviewTenTests
    typealias R14 = FDConvReviewFourteenTests
    typealias R17 = FDConvReviewSeventeenTests
    typealias R18 = FDConvReviewEighteenTests
    typealias E = FDConvReviewElevenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias Script = FDConvSessionTests.Script

    /// The rows the view builds for the branch that ends at `leafId` (the active branch when nil).
    static func rows(_ tree: ConversationTree, leafId: String? = nil) -> [Message] {
        FDConvDisplayRows.rows(of: tree, conversationId: "c", leafId: leafId, attachmentData: { _ in nil }).messages
    }

    /// The session's walk on the rows it shows (`FDConvSession.delete`, `deleteCurrentAndAfter`): back from the row of
    /// `id`, while the rows are supplement rows.
    static func walk(_ rows: [Message], before id: String) -> Set<String> {
        guard let index = rows.firstIndex(where: { $0.objectId == id }) else { return [] }
        var result: Set<String> = []
        for row in rows[..<index].reversed() {
            guard row.role.isSupplementKind else { break }
            result.insert(row.objectId)
        }
        return result
    }

    /// `rowRole(of:)` gives every item shown on the branch that ends at `leafId` the role of the row the view builds for
    /// it, nil when it builds none, in the same order. The roles, in the order shown.
    @discardableResult
    static func expectRoles(_ tree: ConversationTree, leafId: String? = nil, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) -> [Message.Role?] {
        let rows = Self.rows(tree, leafId: leafId)
        let built = Dictionary(uniqueKeysWithValues: rows.map { ($0.objectId, $0.role) })
        let items = tree.displayItems(leafId: leafId)
        let roles = items.map(FDConvDisplayRows.rowRole(of:))
        let shown = zip(items, roles).compactMap { item, role in role.map { "\(item.entry.id) \($0.rawValue)" } }
        #expect(shown == rows.map { "\($0.objectId) \($0.role.rawValue)" }, "\(what)", sourceLocation: sourceLocation)
        for (item, role) in zip(items, roles) {
            #expect(role == built[item.entry.id], "\(what): \(item.entry.id)", sourceLocation: sourceLocation)
        }
        return roles
    }

    /// For every record of the branch that ends at `leafId` (the branch each of them is shown on), the store's run
    /// before it is the session's walk on the view's rows of that branch, and the roles match (`expectRoles`).
    @discardableResult
    static func expectAgree(_ store: FDConvStore, leafId: String? = nil, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) -> [Message.Role?] {
        let roles = expectRoles(store.tree, leafId: leafId, what, sourceLocation: sourceLocation)
        let rows = Self.rows(store.tree, leafId: leafId)
        for entry in store.tree.path(to: leafId ?? store.tree.activeLeafId) {
            let walked = walk(rows, before: entry.id)
            #expect(store.supplementRows(before: entry.id) == walked, "\(what): before \(entry.id), \(walked)", sourceLocation: sourceLocation)
        }
        return roles
    }

    // MARK: (a) A Branch Not Shown

    /// Commit 19's `branchRecords()` with ux sent below the older reply's hint: `u1 ─ x1 ─ hx ─ ux`, a branch not shown
    /// (the branch shown is `u1 ─ a1 ─ hA ─ u2 ─ b2 ─ h3 ─ u3 ─ b3`, written last).
    static func sideRecords() -> [FDConvStore.Record] {
        var records = R18.branchRecords()
        let index = (records.firstIndex { $0.id == "hx" } ?? 0) + 1
        records.insert(Store.record(M.message("ux", parent: "hx", ms: 0, text: "again")), at: index)
        return records
    }

    /// The review's Low 3 (a): before ux, on a branch not shown, the run is the hint right before it on that branch
    /// (`shownPath(through:)` opens it there), not empty: hx. The rest of that branch and the branch shown agree with
    /// the view's rows of each, and nothing is written.
    @Test
    func `the run before a record of a branch not shown is the supplement rows right before it on that branch`() throws {
        try R14.withStore(Self.sideRecords()) { store, _ throws in
            let lines = store.tree.entries.count
            #expect(R17.live(store) == ["u1", "a1", "hA", "u2", "b2", "h3", "u3", "b3"], "\(R17.live(store))")
            #expect(store.supplementRows(before: "ux") == ["hx"])
            #expect(store.supplementRows(before: "hx").isEmpty, "x1, a reply, is right before it")
            #expect(store.supplementRows(before: "u3") == ["h3"])
            #expect(Self.expectAgree(store, leafId: "ux", "the branch not shown") == [.user, .assistant, .hint, .user])
            Self.expectAgree(store, "the branch shown")
            #expect(store.tree.entries.count == lines, "nothing written")
            #expect(R17.live(store).last == "b3")
        }
    }

    // MARK: (b) Web Searches And A Converted Attachment's Hint

    /// What the converter writes for today's rows, in a file: `u1 ─ lt ─ hk ─ cw ─ rw ─ ls ─ b1 ─ hb ─ u2 ─ b2`. lt a
    /// legacy tool step (`kind: tool`, a toolHint row), hk a converted attachment's hint (`kind: legacyAttachment`, a
    /// userAttachmentHint row), cw a reply with only the call rw answers (no row), rw the search's result
    /// (`details.fd.webSearch`, a webSearch row), ls a search from before searching was a tool call (a legacy step,
    /// `kind: webSearch`, a webSearch row), hb a hint.
    static func searchRecords() -> [FDConvStore.Record] {
        let search = LegacyConversationConverter.Builder.webSearchJSON(LegacyScenarios.webSearchStatus)
        let step = { (id: String, parent: String, data: ConversationJSON) in
            FDConvStore.Record(id: id, parentId: parent, body: .custom(customType: ConversationFileFormat.CustomType.legacyStep, data: data))
        }
        return [
            Store.record(M.message("u1", parent: nil, ms: 0, text: "What is new?")),
            step("lt", "u1", .object(["kind": .string("tool"), "toolName": .string("old_tool"), "state": .int(1), "displayText": .string("Old tool finished")])),
            FDConvStore.Record(id: "hk", parentId: "lt", body: .custom(customType: ConversationFileFormat.CustomType.hint, data: .object([
                "text": .string("Attached 1 file."), "kind": .string("legacyAttachment"),
            ]))),
            E.calls("cw", parent: "hk", "call_w"),
            FDConvStore.Record(id: "rw", parentId: "cw", body: .message(.toolResult(PIToolResultMessage(
                toolCallId: "call_w", toolName: "web_search", content: [.text(PITextContent(text: "results"))],
                details: .object(["fd": .object(["webSearch": search])]), isError: false, timestamp: 0,
            )))),
            step("ls", "rw", .object(["kind": .string("webSearch"), "toolName": .string(""), "state": .int(0), "webSearch": search])),
            Store.record(T.assistant("b1", parent: "ls", ms: 0, text: "Here is the news.")),
            R10.hint("hb", parent: "b1", "Model switched."),
            Store.record(M.message("u2", parent: "hb", ms: 0, text: "Thanks.")),
            Store.record(T.assistant("b2", parent: "u2", ms: 0, text: "You are welcome.")),
        ]
    }

    /// The review's Low 3 (b), in the file: the web search rows and the attachment's hint are supplement rows in the run,
    /// as in the view's rows (the session's walk); the hidden call is passed, a legacy tool step ends the run. Delete This
    /// And After of b1, with what the session passes, takes all of it and ignores nothing.
    @Test
    func `web searches and a converted attachment's hint are in the run before a record, as in the view's rows`() throws {
        try R14.withStore(Self.searchRecords()) { store, root throws in
            #expect(Self.rows(store.tree).map(\.objectId) == ["u1", "lt", "hk", "rw", "ls", "b1", "hb", "u2", "b2"])
            let roles = Self.expectAgree(store, "the converted shapes")
            #expect(roles == [.user, .toolHint, .userAttachmentHint, nil, .webSearch, .webSearch, .assistant, .hint, .user, .assistant], "\(roles)")
            #expect(store.supplementRows(before: "b1") == ["hk", "rw", "ls"])
            #expect(store.supplementRows(before: "ls") == ["hk", "rw"])
            #expect(store.supplementRows(before: "rw") == ["hk"], "past the call, which makes no row")
            #expect(store.supplementRows(before: "hk").isEmpty, "a legacy tool step ends the run")
            #expect(store.supplementRows(before: "cw").isEmpty, "the call makes no row")
            #expect(store.supplementRows(before: "u2") == ["hb"])

            store.ignoresBefore = { Issue.record("only the rows right before b1: \($0.sorted())") }
            try store.eraseSubtree(from: "b1", with: Self.walk(Self.rows(store.tree), before: "b1"))
            for file in [store, try Store.open(root)] {
                for id in ["hk", "rw", "ls", "b1", "hb", "u2", "b2"] {
                    #expect(file.tree.entry(id: id)?.isErased == true, "\(id) goes")
                }
                #expect(Self.rows(file.tree).map(\.objectId) == ["u1", "lt"], "\(Self.rows(file.tree).map(\.objectId))")
                #expect(FDConv.piLastLinePath(file.tree) == FDConv.livePath(file.tree))
            }
        }
    }

    /// Today's rows for (b) through the converter: a question with a converted attachment's hint, a web search with a
    /// call, one from before searching was a tool call (a legacy step), the reply, and a turn below.
    static func convertedSearches() -> LegacyFactory {
        var factory = LegacyFactory(title: "Searches")
        var second = LegacyScenarios.webSearchStatus
        second.id = UUID(uuidString: "11111111-2222-4333-8444-666666666666")!
        factory.add("user", "What is new?")
        factory.add("userAttachmentHint", "Attached 1 file.")
        factory.add("webSearch", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_web", name: "web_search", args: #"{"query":"flowdown news"}"#),
        ], webSearch: LegacyScenarios.webSearchStatus)
        factory.add("webSearch", webSearch: second)
        factory.add("assistant", "Here is the news.", metadata: ["model_id": "cloud-model"])
        factory.add("user", "Thanks.")
        factory.add("assistant", "You are welcome.")
        return factory
    }

    /// The review's Low 3 (b) through the session, on conversations converted from today's rows: for every row the
    /// session shows, the store's run before it is the session's walk on those rows (the converter's shapes:
    /// `convertedSearches()`, and the parity fixtures `rich()` and `legacySteps()`, with tool groups, holders, hints and
    /// steps). Delete This And After of the reply after the searches, from the session: the store keeps every row the
    /// session passes (none is ignored), and the searches and the attachment's hint go with the reply, as today.
    @Test @MainActor
    func `in the session, the store takes the web searches and the converted attachment's hint the session passes`() async throws {
        try await S.run(script: Script([])) { h in
            let fixtures: [(String, LegacyFactory, Set<Message.Role>)] = [
                ("rich", LegacyScenarios.rich().factory, [.webSearch, .hint, .userAttachmentHint, .toolHint]),
                ("legacy steps", LegacyScenarios.legacySteps(removing: false).factory, [.webSearch, .toolHint]),
            ]
            for (name, factory, kinds) in fixtures {
                try await RT.withConverted(factory, h) { session in
                    let store = try #require(session.engine?.store)
                    let rows = session.messages
                    #expect(kinds.isSubset(of: Set(rows.map(\.role))), "\(name): \(RT.rows(session))")
                    for row in rows {
                        #expect(store.supplementRows(before: row.objectId) == Self.walk(rows, before: row.objectId), "\(name): before \(S.describe(row))")
                    }
                    Self.expectAgree(store, name)
                }
            }
            try await RT.withConverted(Self.convertedSearches(), h) { session in
                let store = try #require(session.engine?.store)
                let rows = session.messages
                #expect(rows.map(\.role) == [.user, .userAttachmentHint, .webSearch, .webSearch, .assistant, .user, .assistant], "\(RT.rows(session))")
                guard rows.count == 7 else { return }
                let (hint, result, step, reply) = (rows[1].objectId, rows[2].objectId, rows[3].objectId, rows[4].objectId)
                if case let .custom(_, data) = store.tree.entry(id: hint)?.body {
                    #expect(data?["kind"] == .string("legacyAttachment"))
                } else {
                    Issue.record("the attachment's hint is a hint record")
                }
                if case let .message(.toolResult(search)) = store.tree.entry(id: result)?.body {
                    #expect(search.details?["fd"]?["webSearch"] != nil, "the search's result holds the search")
                } else {
                    Issue.record("the search with a call is a tool's result")
                }
                #expect(store.tree.entry(id: step)?.customType == ConversationFileFormat.CustomType.legacyStep)
                for row in rows {
                    #expect(store.supplementRows(before: row.objectId) == Self.walk(rows, before: row.objectId), "before \(S.describe(row))")
                }
                #expect(store.supplementRows(before: reply) == [hint, result, step])
                Self.expectAgree(store, "converted searches")

                store.ignoresBefore = { Issue.record("the session passed \($0.sorted()), which the store left alone") }
                session.deleteCurrentAndAfter(messageIdentifier: reply)
                try await ConvTest.waitUntil { !session.messages.contains { $0.objectId == reply } }
                #expect(RT.rows(session) == ["user What is new?"], "\(RT.rows(session))")
                for id in [hint, result, step, reply] {
                    #expect(store.tree.entry(id: id)?.isErased == true, "\(id) goes")
                }
                #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
            }
        }
    }

    // MARK: Low 2: The Roles Without The Rows

    /// The review's Low 2: `rowRole(of:)`, which the store walks now, gives every item the role of the row the view
    /// builds for it, and nil when it builds none, on every shape at hand: the converter's (every role, tool groups,
    /// holders, legacy steps, versions, attachments), commit 19's (hidden calls, turn system records, a prompt cache
    /// hint), and system records with and without text.
    @Test
    func `the role of each item shown is the role of the row the view builds for it`() throws {
        var seen: Set<String> = []
        let factories = [
            ("rich", LegacyScenarios.rich().factory), ("tool group", LegacyScenarios.toolGroup().factory),
            ("legacy steps", LegacyScenarios.legacySteps(removing: false).factory), ("legacy steps removed", LegacyScenarios.legacySteps().factory),
            ("versions", LegacyScenarios.versions().factory), ("attachments", LegacyScenarios.attachments().factory),
        ]
        for (name, factory) in factories {
            let tree = try ConversationTree(data: LegacyConverterTests.convert(factory).jsonl)
            for role in Self.expectRoles(tree, name) { seen.insert(role?.rawValue ?? "none") }
        }
        let system = { (id: String, parent: String?, text: String) in
            FDConvStore.Record(id: id, parentId: parent, body: .message(.system(PISystemMessage(content: .text(text), timestamp: 0))))
        }
        let compactSystem = PISystemMessage(content: .text("sys"), timestamp: 0)
        let compactData = try ConversationJSONCoding.encode(ConversationCompaction(summary: "s", firstKeptEntryId: "u1", tokensBefore: 500, tokensAfter: 120, systemMessage: compactSystem))
        let shapes: [(String, [FDConvStore.Record], [String?])] = [
            ("the cache hint", R18.cacheRecords(), [nil]),
            ("branches", R18.branchRecords(), [nil, "x1", "hx"]),
            ("a branch not shown", Self.sideRecords(), [nil, "ux"]),
            ("the searches", Self.searchRecords(), [nil]),
            ("a call-only retry", R17.records(dynamicInfo: true), [nil, "a1"]),
            ("system records", [
                system("s0", nil, "Be brief."), Store.record(M.message("u1", parent: "s0", ms: 0, text: "q")),
                system("s1", "u1", ""), Store.record(T.assistant("a1", parent: "s1", ms: 0, text: "first")),
            ], [nil]),
            ("compaction markers", [
                Store.record(M.message("u1", parent: nil, ms: 0, text: "q1")),
                R10.hint("h1", parent: "u1", "before"),
                FDConvStore.Record(id: "c1", parentId: "h1", body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: compactData)),
                Store.record(M.message("u2", parent: "c1", ms: 0, text: "q2")),
                FDConvStore.Record(id: "c2", parentId: "u2", body: .compaction(ConversationCompaction(summary: "ext", firstKeptEntryId: "u2", tokensBefore: 600, systemMessage: compactSystem))),
                Store.record(T.assistant("a2", parent: "c2", ms: 0, text: "ans")),
            ], [nil]),
        ]
        for (name, records, leaves) in shapes {
            try R14.withStore(records) { store, _ throws in
                for leaf in leaves {
                    for role in Self.expectAgree(store, leafId: leaf, "\(name), \(leaf ?? "active")") { seen.insert(role?.rawValue ?? "none") }
                }
                if name == "compaction markers" {
                    #expect(store.supplementRows(before: "u2").isEmpty, "compaction stops supplementRows")
                    #expect(store.supplementRows(before: "a2").isEmpty, "native compaction stops supplementRows")
                    #expect(store.supplementRows(before: "c1") == ["h1"])
                }
            }
        }
        let every = Set(["none", "system", "user", "assistant", "toolHint", "webSearch", "hint", "userAttachmentHint", "compaction"])
        #expect(every.isSubset(of: seen), "\(every.subtracting(seen).sorted())")
    }
}
