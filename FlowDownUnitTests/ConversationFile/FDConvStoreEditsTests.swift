import Foundation
@testable import Storage
import Testing

/// What commit 7's actions need from the store and the tree: content edits (`editMessage`), edits carried to a new
/// branch (`carryEdits`), the root branches and the branch switcher (`branchVersions`), a compaction left in an erased
/// subtree, and the package itself (`duplicate`, `close`, `unavailable`, `deletePackage`).
@Suite
struct FDConvStoreEditsTests {
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias S = FDConvStoreTests

    static func user(_ id: String, parent: String?, text: String, context: String = "<context>12:00</context>") -> ConversationEntry {
        let blocks: [PIContentBlock] = [.text(PITextContent(text: context, fd: BlockFD(kind: "context"))), .text(PITextContent(text: text))]
        return T.entry(id, parent: parent, ms: 0, .message(.user(PIUserMessage(content: .blocks(blocks), timestamp: 0))))
    }

    static func reply(_ id: String, parent: String?, thinking: String, texts: [String], call: String? = nil) -> ConversationEntry {
        var content: [PIContentBlock] = [.thinking(PIThinkingContent(thinking: thinking))]
        content += texts.map { .text(PITextContent(text: $0)) }
        if let call { content.append(.toolCall(PIToolCallContent(id: call, name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}")))) }
        return T.entry(id, parent: parent, ms: 0, .message(.assistant(PIAssistantMessage(
            content: content, api: "openai-completions", provider: "host", model: "m", stopReason: call == nil ? "stop" : "toolUse", timestamp: 0,
        ))))
    }

    static func shownReply(_ tree: ConversationTree, _ id: String, leafId: String? = nil) throws -> PIAssistantMessage {
        try ConversationJSONCoding.decode(PIAssistantMessage.self, from: try #require(tree.shownMessage(of: id, leafId: leafId)))
    }

    static func shownUser(_ tree: ConversationTree, _ id: String, leafId: String? = nil) throws -> PIUserMessage {
        try ConversationJSONCoding.decode(PIUserMessage.self, from: try #require(tree.shownMessage(of: id, leafId: leafId)))
    }

    static func projectedRoles(_ tree: ConversationTree, leafId: String? = nil) -> [String] {
        tree.projection(leafId: leafId ?? tree.activeLeafId).messages.compactMap { $0["role"]?.stringValue }
    }

    // MARK: Content Edits

    /// Edit (mapping v2 section 6): a context edit under the active leaf; the text blocks become the new text where the
    /// first was, thinking is replaced (dropped when emptied), and the context the message was sent with, its tool calls
    /// and the raw record stay as they are. The model sees the edit too. Only a user or assistant message can be edited.
    @Test
    func `edit: a context edit replaces the text or the thinking and keeps every other block`() throws {
        let root = try S.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try S.open(root)
        let original = Self.reply("a1", parent: "u1", thinking: "hmm", texts: ["one", " two"], call: "c1")
        try store.append([
            S.record(Self.user("u1", parent: nil, text: "question")), S.record(original), S.record(T.result("r1", parent: "a1", ms: 0, call: "c1")),
        ])

        let edit = try store.editMessage("a1", text: "edited")
        #expect(edit.parentId == "r1" && store.activeLeafId == edit.id)
        var reply = try Self.shownReply(store.tree, "a1")
        #expect(FDConvDisplayRows.texts(reply.content) == "edited" && FDConvDisplayRows.thinkingText(reply.content) == "hmm")
        #expect(reply.content.filter { if case .text = $0 { true } else { false } }.count == 1, "the texts are one block now")
        #expect(reply.content.contains { if case let .toolCall(call) = $0 { call.id == "c1" } else { false } }, "the call stays")

        try store.editMessage("a1", thinking: "")
        reply = try Self.shownReply(store.tree, "a1")
        #expect(FDConvDisplayRows.texts(reply.content) == "edited" && FDConvDisplayRows.thinkingText(reply.content).isEmpty, "the latest edit builds on the one before")
        try store.editMessage("a1", thinking: "again")
        #expect(FDConvDisplayRows.thinkingText(try Self.shownReply(store.tree, "a1").content) == "again")

        try store.editMessage("u1", text: "new question")
        let user = try Self.shownUser(store.tree, "u1")
        #expect(FDConvDisplayRows.texts(user.content.blocks) == "new question")
        #expect(user.content.blocks.contains { if case let .text(text) = $0 { text.fd?.kind == "context" && text.text == "<context>12:00</context>" } else { false } })

        #expect(store.tree.entry(id: "a1")?.body == original.body, "the record itself is as written")
        let sent = store.tree.projection().messages
        let users = sent.filter { $0["role"]?.stringValue == "user" }.compactMap { try? ConversationJSONCoding.decode(PIUserMessage.self, from: $0) }
        #expect(users.map { FDConvDisplayRows.texts($0.content.blocks) } == ["new question"], "the model gets the edits")
        let replies = sent.filter { $0["role"]?.stringValue == "assistant" }.compactMap { try? ConversationJSONCoding.decode(PIAssistantMessage.self, from: $0) }
        #expect(replies.map { FDConvDisplayRows.texts($0.content) } == ["edited"])

        #expect(throws: FDConvStore.StoreError.notEditable("r1")) { try store.editMessage("r1", text: "x") }
        #expect(throws: FDConvStore.StoreError.notEditable("nope")) { try store.editMessage("nope", text: "x") }

        let reopened = try S.open(root)
        #expect(FDConvDisplayRows.texts(try Self.shownReply(reopened.tree, "a1").content) == "edited")
        #expect(FDConv.piLastLinePath(reopened.tree) == FDConv.livePath(reopened.tree))
    }

    /// A branch started below an edited message (retry, a message written again) carries the latest edit of every entry
    /// above where it starts; nothing for an edit of an entry below that point; nothing at all where there is none.
    @Test
    func `a new branch carries the latest edits of what it keeps`() throws {
        let root = try S.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try S.open(root)
        try store.append([
            S.record(Self.user("u1", parent: nil, text: "q1")), S.record(Self.reply("a1", parent: "u1", thinking: "", texts: ["one"])),
            S.record(Self.user("u2", parent: "a1", text: "q2")), S.record(Self.reply("a2", parent: "u2", thinking: "", texts: ["two"])),
        ])
        #expect(try store.carryEdits(toBranchAt: "u2") == "u2", "no edit: the branch goes under the message")
        try store.editMessage("a1", text: "first edit")
        let latest = try store.editMessage("a1", text: "second edit")
        try store.editMessage("a2", text: "two edited")

        let parent = try #require(try store.carryEdits(toBranchAt: "u2"))
        let carried = try #require(store.tree.entry(id: parent))
        guard case let .contextEdit(targetId, replacement) = carried.body, case let .contextEdit(_, latestReplacement)? = store.tree.entry(id: latest.id)?.body else {
            Issue.record("not a context edit: \(carried.body)")
            return
        }
        #expect(carried.parentId == "u2" && targetId == "a1" && replacement == latestReplacement, "one record: the latest edit of a1, not a2's")
        #expect(store.activeLeafId != parent, "not the active branch until the turn writes on it")
        try store.append(S.record(T.assistant("a2b", parent: parent, ms: 0, text: "two again")))
        #expect(store.activeLeafId == "a2b")
        #expect(FDConvDisplayRows.texts(try Self.shownReply(store.tree, "a1").content) == "second edit")
        #expect(store.tree.branches(at: "u2").count == 2)
        #expect(try store.carryEdits(toBranchAt: "u1") == "u1", "a1's edit is below u1: a branch there starts without it")
        #expect(try store.carryEdits(toBranchAt: nil) == nil)
    }

    // MARK: Branches

    /// Two messages with no parent (the first message written again) are two root branches; the switcher puts the other
    /// one on the reply shown, as a version whose id is the leaf to open.
    @Test
    func `root branches and the switcher between them`() throws {
        let tree = try T.tree([
            M.message("u1", parent: nil, ms: 1, text: "q"), T.assistant("a1", parent: "u1", ms: 2, text: "first"),
            M.message("u1b", parent: nil, ms: 3, text: "q edited"), T.assistant("a1b", parent: "u1b", ms: 4, text: "second"),
        ])
        #expect(tree.rootBranches().map(\.entryId) == ["u1", "u1b"] && tree.activeLeafId == "a1b")
        let versions = FDConvDisplayRows.branchVersions(of: tree)
        #expect(Array(versions.keys) == ["a1b"])
        #expect(versions["a1b"]?.map { $0["id"] as? String } == ["a1"] && versions["a1b"]?.first?["document"] as? String == "first")
        let other = FDConvDisplayRows.branchVersions(of: tree, leafId: "a1")
        #expect(other["a1"]?.map { $0["id"] as? String } == ["a1b"])
    }

    /// Retries and a message written again: the versions are newest first; a branch without a reply shows its message.
    @Test
    func `the switcher: newest first, a branch without a reply shows its message`() throws {
        let tree = try T.tree([
            M.message("u1", parent: nil, ms: 1, text: "q"), T.assistant("a1", parent: "u1", ms: 2, text: "first"),
            T.assistant("a2", parent: "u1", ms: 3, text: "second"), T.assistant("a3", parent: "u1", ms: 4, text: "third"),
            M.message("u2", parent: "a3", ms: 5, text: "next"), T.assistant("b1", parent: "u2", ms: 6, text: "answer"),
            M.message("u2b", parent: "a3", ms: 7, text: "next, again"),
            M.message("u2c", parent: "a3", ms: 8, text: "next, third time"), T.assistant("b3", parent: "u2c", ms: 9, text: "answer three"),
        ])
        #expect(tree.activeLeafId == "b3")
        let versions = FDConvDisplayRows.branchVersions(of: tree)
        #expect(versions["a3"]?.compactMap { $0["document"] as? String } == ["second", "first"])
        #expect(versions["b3"]?.compactMap { $0["document"] as? String } == ["next, again", "answer"])
        #expect(versions["b3"]?.compactMap { $0["id"] as? String } == ["u2b", "b1"])
    }

    /// The compaction rule (decided in commit 7): "delete this and after" over a compaction leaves the compaction line as
    /// it is (`ConversationErasure` never erases one), but it no longer makes a branch, a leaf or a summary for what is
    /// written next; it still applies below it where its own ancestor is live.
    @Test
    func `a compaction left in an erased subtree makes no branch and is never sent`() throws {
        let system = PISystemMessage(content: .text("compacted"), timestamp: 0)
        let compaction = ConversationCompaction(summary: "the summary", firstKeptEntryId: "u2", tokensBefore: 10, systemMessage: system)
        for from in ["a1", "u1"] {
            let root = try S.temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try S.open(root)
            try store.append([
                S.record(M.message("u1", parent: nil, ms: 0, text: "q1")), S.record(T.assistant("a1", parent: "u1", ms: 0, text: "one")),
                S.record(T.entry("c1", parent: "a1", ms: 0, .compaction(compaction))),
                S.record(M.message("u2", parent: "c1", ms: 0, text: "q2")), S.record(T.assistant("a2", parent: "u2", ms: 0, text: "two")),
            ])
            #expect(Self.projectedRoles(store.tree).contains("compactionSummary"), "live, it applies")
            try store.eraseSubtree(from: from)
            let tree = store.tree
            #expect(tree.entry(id: "c1")?.isErased == false, "the compaction line stays")
            #expect(!["c1", "u2", "a2"].contains(tree.activeLeafId ?? ""), "\(from): \(String(describing: tree.activeLeafId))")
            #expect(!tree.activePath.contains { $0.id == "c1" })
            #expect(tree.branchPoints(on: tree.activePath).isEmpty)
            #expect(!Self.projectedRoles(tree).contains("compactionSummary"))
            try store.append(S.record(M.message("u3", parent: store.activeLeafId, ms: 0, text: "fresh")))
            #expect(store.activeLeafId == "u3")
            #expect(!Self.projectedRoles(store.tree).contains("compactionSummary"), "what is written next never sends the summary")
            #expect(FDConvDisplayRows.branchVersions(of: store.tree).isEmpty)
            let reopened = try S.open(root)
            #expect(reopened.activeLeafId == "u3")
        }
    }

    // MARK: The Package

    /// Duplicate: the same lines under the copy's header, the attachments copied; never over another package.
    @Test
    func `duplicate: the copy's header, the same lines, the attachments`() throws {
        let root = try S.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try S.open(root)
        let name = try #require(try store.storeAttachment(Data("notes".utf8), type: ConversationAttachmentFile.text))
        try store.append([S.record(M.message("u1", parent: nil, ms: 0, text: name)), S.record(T.assistant("a1", parent: "u1", ms: 0, text: "one"))])
        let original = try Data(contentsOf: store.jsonlURL)
        let creation = Date(timeIntervalSince1970: 1_765_800_000.5)
        let package = try store.duplicate(as: "COPY-0001", creation: creation, root: root)
        #expect(package == FDConvStore.packageURL(conversationId: "copy-0001", creation: creation, root: root))
        let copy = try FDConvStore.open(conversationId: "COPY-0001", creation: creation, root: root)
        #expect(copy.contents.header?.id == "copy-0001" && copy.contents.header?.timestampMilliseconds == 1_765_800_000_500)
        #expect(copy.contents.lines.map(\.raw) == store.contents.lines.map(\.raw), "the same lines, byte for byte")
        #expect(copy.activeLeafId == "a1" && copy.attachmentData(name) == Data("notes".utf8))
        #expect(try Data(contentsOf: store.jsonlURL) == original, "the original is untouched")
        #expect(throws: FDConvStore.StoreError.self) { try store.duplicate(as: "copy-0001", creation: creation, root: root) }
    }

    /// Closed (the conversation is being deleted) or unavailable (its file cannot be opened): nothing is written.
    @Test
    func `closed and unavailable stores write nothing, and deleting removes the package`() throws {
        let root = try S.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try S.open(root)
        try store.append([S.record(M.message("u1", parent: nil, ms: 0, text: "q")), S.record(T.assistant("a1", parent: "u1", ms: 0, text: "one"))])
        let bytes = try Data(contentsOf: store.jsonlURL)
        store.close()
        #expect(store.isClosed)
        let closed = FDConvStore.StoreError.closed(store.conversationId)
        #expect(throws: closed) { try store.append(S.record(M.message("u2", parent: "a1", ms: 0, text: "more"))) }
        #expect(throws: closed) { try store.erase(["a1"]) }
        #expect(throws: closed) { try store.storeAttachment(Data("x".utf8), type: ConversationAttachmentFile.text) }
        #expect(throws: closed) { try store.editMessage("a1", text: "x") }
        #expect(try Data(contentsOf: store.jsonlURL) == bytes)

        let unavailable = FDConvStore.unavailable(conversationId: store.conversationId, packageURL: store.packageURL)
        #expect(unavailable.isClosed && unavailable.tree.entries.isEmpty && unavailable.activeLeafId == nil)
        #expect(throws: closed) { try unavailable.append(S.record(M.message("u9", parent: nil, ms: 0, text: "x"))) }
        #expect(try Data(contentsOf: store.jsonlURL) == bytes)

        #expect(FDConvStore.hasPackage(conversationId: S.conversationId, creation: S.creation, root: root))
        try store.deletePackage()
        #expect(!FileManager.default.fileExists(atPath: store.packageURL.path))
        #expect(!FDConvStore.hasPackage(conversationId: S.conversationId, creation: S.creation, root: root))
    }
}
