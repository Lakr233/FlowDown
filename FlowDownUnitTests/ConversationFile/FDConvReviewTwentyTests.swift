import Foundation
@testable import Storage
import Testing

/// Nit 4 of the PM's review of commit 20, pinned as the code is (no change in behaviour): `FDConvDisplayRows.rowRole(of:)`
/// gives nil, and `rows(of:)` builds no row, for every kind of item that makes none (their `default` branches: the message
/// kinds FlowDown does not show, and entries that are neither a hint nor a legacy step); a message that does not decode is
/// shown as no row (`PIAgentMessage.unknown`, as `displayItems` decodes it), and a line whose entry does not decode is not
/// in the tree at all (`FDConvStore.load`, `ConversationTree`). The store's run before a record passes all of them, as the
/// session's walk on the view's rows does.
@Suite
struct FDConvReviewTwentyTests {
    typealias R10 = FDConvReviewTenTests
    typealias R14 = FDConvReviewFourteenTests
    typealias R19 = FDConvReviewNineteenTests
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests

    /// An entry from the JSON of its body, as a line of the file holds it (the base fields added).
    static func entry(_ id: String, parent: String, _ body: String) throws -> ConversationEntry {
        try ConversationEntry(json: ConversationJSON.parse(#"{"id":"\#(id)","parentId":"\#(parent)","timestamp":"\#(M.ts(0))",\#(body)}"#))
    }

    /// The items that make no row, in the order written, each with what it is: the message kinds the view does not show
    /// (pi's custom, branch summary and compaction summary messages), messages that do not decode (a role FlowDown does
    /// not know, a user and an assistant message whose fields do not match), and entries that are not messages, hints or
    /// legacy steps (another custom type, pi's custom message entry, model and thinking level changes, a usage entry, a
    /// branch summary, a compaction, a type FlowDown does not know, a message entry whose message is not an object, a
    /// known type whose fields do not decode).
    static let rowLess: [(id: String, body: String, what: String)] = [
        ("mc", #""type":"message","message":{"role":"custom","customType":"other.note","content":"A note.","display":true,"timestamp":0}"#, "a custom message"),
        ("mb", #""type":"message","message":{"role":"branchSummary","summary":"Tried another way.","fromId":"u1","timestamp":0}"#, "a branch summary message"),
        ("mk", #""type":"message","message":{"role":"compactionSummary","summary":"Earlier turns.","tokensBefore":1200,"timestamp":0}"#, "a compaction summary message"),
        ("mr", #""type":"message","message":{"role":"bashExecution","command":"ls","output":"","timestamp":0}"#, "a message of a role FlowDown does not know"),
        ("mu", #""type":"message","message":{"role":"user","content":42,"timestamp":0}"#, "a user message that does not decode"),
        ("ma", #""type":"message","message":{"role":"assistant","content":"not blocks","timestamp":0}"#, "an assistant message that does not decode"),
        ("cx", #""type":"custom","customType":"other.tool","data":{"x":1}"#, "a custom entry of another type"),
        ("cm", #""type":"custom_message","customType":"other.note","content":"A note.","display":true"#, "a custom message entry"),
        ("mo", #""type":"model_change","provider":"host","modelId":"m""#, "a model change"),
        ("tl", #""type":"thinking_level_change","thinkingLevel":"high""#, "a thinking level change"),
        ("ug", #""type":"usage","kind":"turn","provider":"host","model":"m","usage":{"input":1,"output":2,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}}"#, "a usage entry"),
        ("bs", #""type":"branch_summary","fromId":"u1","summary":"Tried another way.""#, "a branch summary entry"),
        ("cp", #""type":"compaction","summary":"Earlier turns.","firstKeptEntryId":"u1","tokensBefore":1200,"systemMessage":{"role":"system","content":"","timestamp":0}"#, "a compaction"),
        ("fu", #""type":"future_kind","note":"x""#, "an entry of a type FlowDown does not know"),
        ("bm", #""type":"message","message":"not an object""#, "a message entry whose message is not an object"),
        ("bc", #""type":"model_change","provider":"host""#, "a known type whose fields do not decode"),
    ]

    /// `u1 ─ hA ─ (the row-less items) ─ h2 ─ a1 ─ sl`: a message, a hint, every item that makes no row, a hint, a reply,
    /// and a select (which makes no row either).
    static func records() throws -> [FDConvStore.Record] {
        var records = [Store.record(M.message("u1", parent: nil, ms: 0, text: "Draw a cat.")), R10.hint("hA", parent: "u1", "Model switched.")]
        var parent = "hA"
        for item in rowLess {
            records.append(Store.record(try entry(item.id, parent: parent, item.body)))
            parent = item.id
        }
        records.append(R10.hint("h2", parent: parent, "Some messages have been removed."))
        records.append(Store.record(T.assistant("a1", parent: "h2", ms: 0, text: "Here it is.")))
        records.append(FDConvStore.Record(id: "sl", parentId: "a1", body: .custom(customType: ConversationFileFormat.CustomType.select, data: nil)))
        return records
    }

    /// What `displayItems` decoded an item's message as, or the kind of entry it is.
    static func kind(_ item: ConversationTree.DisplayItem) -> String {
        switch item.message {
        case .system?: "system"
        case .user?: "user"
        case .assistant?: "assistant"
        case .toolResult?: "toolResult"
        case .custom?: "custom message"
        case .branchSummary?: "branch summary message"
        case .compactionSummary?: "compaction summary message"
        case .unknown?: "unknown message"
        case nil:
            switch item.entry.body {
            case let .custom(customType, _): customType
            case .customMessage: "custom message entry"
            case .modelChange: "model change"
            case .thinkingLevelChange: "thinking level change"
            case .usage: "usage"
            case .branchSummary: "branch summary entry"
            case .compaction: "compaction"
            case let .unknown(type, _): "unknown entry \(type)"
            default: "other entry"
            }
        }
    }

    /// Every kind of item that makes no row is shown as an item (none is dropped before the rules run), gets no role from
    /// `rowRole(of:)` and no row from `rows(of:)`; the rows around them are as without them. The store's run before the
    /// reply passes them all and takes both hints, as the session's walk on the rows does, and an item with no row has no
    /// run. Read again from the file, the same.
    @Test
    func `every kind of item that makes no row gets no role and no row`() throws {
        try R14.withStore(Self.records()) { store, root throws in
            let reopened = try Store.open(root)
            for current in [store, reopened] {
                let items = current.tree.displayItems()
                let ids = ["u1", "hA"] + Self.rowLess.map(\.id) + ["h2", "a1", "sl"]
                #expect(items.map(\.entry.id) == ids, "\(items.map(\.entry.id))")
                let kinds = Dictionary(uniqueKeysWithValues: items.map { ($0.entry.id, Self.kind($0)) })
                #expect(kinds["mc"] == "custom message" && kinds["mb"] == "branch summary message" && kinds["mk"] == "compaction summary message")
                #expect(kinds["mr"] == "unknown message" && kinds["mu"] == "unknown message" && kinds["ma"] == "unknown message", "\(kinds)")
                #expect(kinds["cx"] == "other.tool" && kinds["cm"] == "custom message entry" && kinds["mo"] == "model change")
                #expect(kinds["tl"] == "thinking level change" && kinds["ug"] == "usage" && kinds["bs"] == "branch summary entry" && kinds["cp"] == "compaction")
                #expect(kinds["fu"] == "unknown entry future_kind" && kinds["bm"] == "unknown entry message" && kinds["bc"] == "unknown entry model_change", "\(kinds)")
                #expect(kinds["sl"] == ConversationFileFormat.CustomType.select)
                for item in items where !["u1", "hA", "h2", "a1"].contains(item.entry.id) {
                    let what = Self.rowLess.first { $0.id == item.entry.id }?.what ?? "a select"
                    #expect(FDConvDisplayRows.rowRole(of: item) == nil, "\(what) makes no row")
                }
                let rows = R19.rows(current.tree)
                #expect(rows.map { "\($0.objectId) \($0.role.rawValue) \($0.document)" } == [
                    "u1 user Draw a cat.", "hA hint Model switched.", "h2 hint Some messages have been removed.", "a1 assistant Here it is.",
                ])
                let roles = R19.expectAgree(current, "the row-less kinds")
                #expect(roles.compactMap { $0 } == [.user, .hint, .hint, .assistant])
                #expect(current.supplementRows(before: "a1") == ["h2", "hA"], "the run passes every item with no row")
                for item in Self.rowLess { #expect(current.supplementRows(before: item.id).isEmpty, "\(item.what): no row, no run") }
            }
        }
    }

    /// Lines whose entry does not decode, added to the file by hand: one that is not JSON, one that is not an object, one
    /// with no id, a second header, and one with no type. The store opens the file as before: the first four are skipped
    /// as the file is read (`ConversationFileContents.parse`), the last is read as a line but is no entry of the tree
    /// (`FDConvStore.load`), so nothing below it hangs on it; the items and rows are those of the lines that decode.
    @Test
    func `a line whose entry does not decode is no entry of the tree and the rows are those of the rest`() throws {
        let records = [
            Store.record(M.message("u1", parent: nil, ms: 0, text: "Draw a cat.")), R10.hint("hA", parent: "u1", "Model switched."),
            Store.record(T.assistant("a1", parent: "hA", ms: 0, text: "Here it is.")),
        ]
        try R14.withStore(records) { store, root throws in
            let before = R19.rows(store.tree).map { "\($0.objectId) \($0.role.rawValue) \($0.document)" }
            let lines = store.contents.lines.count
            let added = [
                "not json at all",
                "[1, 2]",
                #"{"type":"message","parentId":"a1","timestamp":"\#(M.ts(0))","message":{"role":"user","content":"no id","timestamp":0}}"#,
                #"{"type":"session","id":"another-header","timestamp":"\#(M.ts(0))","version":3}"#,
                #"{"id":"nt","parentId":"a1","timestamp":"\#(M.ts(0))","message":{"role":"user","content":"no type","timestamp":0}}"#,
            ]
            let handle = try FileHandle(forWritingTo: store.jsonlURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(added.map { $0 + "\n" }.joined().utf8))
            try handle.close()

            let reopened = try Store.open(root)
            #expect(reopened.contents.skippedLineNumbers.count == 4, "\(reopened.contents.skippedLineNumbers)")
            #expect(reopened.contents.lines.count == lines + 1, "the line with no type is read as a line")
            #expect(reopened.contents.lines.last?.id == "nt")
            #expect(reopened.tree.entry(id: "nt") == nil, "but it is no entry")
            #expect(reopened.tree.activeLeafId == store.tree.activeLeafId)
            #expect(reopened.tree.displayItems().map(\.entry.id) == store.tree.displayItems().map(\.entry.id))
            #expect(R19.rows(reopened.tree).map { "\($0.objectId) \($0.role.rawValue) \($0.document)" } == before)
            R19.expectAgree(reopened, "lines that do not decode")
            #expect(reopened.supplementRows(before: "a1") == ["hA"])
        }
    }
}
