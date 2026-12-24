import Foundation
@testable import Storage
import Testing

/// The 6.0 path's file store (`FDConvStore`): writes, the time and last-line rules, "delete this and after",
/// interrupted replies, and the first open of a conversation that only has database rows.
@Suite
struct FDConvStoreTests {
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests

    final class Clock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
    }

    static let creation = Date(timeIntervalSince1970: 1_765_756_800.123)
    static let creationMs: Int64 = 1_765_756_800_123
    static let conversationId = "5F3C2A10-0000-4000-8000-00000000ABCD"

    static func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func open(_ root: URL, clock: Clock? = nil) throws -> FDConvStore {
        let clock = clock ?? Clock(creation.addingTimeInterval(1))
        return try FDConvStore.open(conversationId: conversationId, creation: creation, root: root, now: { clock.date })
    }

    /// A record with the entry's id, parent, `fd` and body (the store sets the time).
    static func record(_ entry: ConversationEntry) -> FDConvStore.Record {
        FDConvStore.Record(id: entry.id, parentId: entry.parentId, fd: entry.fd, body: entry.body)
    }

    static func isSelect(_ line: ConversationLine?) -> Bool {
        line?.json["customType"] == .string(ConversationFileFormat.CustomType.select)
    }

    static func ids(_ path: [ConversationEntry]) -> [String] { path.map(\.id) }

    @Test
    func `a new package, appends with the time rule, select, and the same tree after reopening`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // A clock a minute behind the file's header.
        let clock = Clock(Self.creation.addingTimeInterval(-60))
        let store = try Self.open(root, clock: clock)
        #expect(store.conversationId == Self.conversationId.lowercased())
        #expect(store.packageURL == ConversationPackage.packageURL(root: root, conversationId: store.conversationId, creationMilliseconds: Self.creationMs))
        #expect(store.contents.header?.id == store.conversationId && store.contents.header?.timestampMilliseconds == Self.creationMs)
        #expect(store.contents.lines.isEmpty && store.activeLeafId == nil)

        try store.append(Self.record(M.message("u1", parent: nil, ms: 0, text: "q")))
        try store.append(Self.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")))
        // Never before the latest time in the file (the header here) or the parent.
        #expect(store.contents.lines.compactMap(\.timestampMilliseconds) == [Self.creationMs + 1, Self.creationMs + 2])
        clock.date = Self.creation.addingTimeInterval(3600)
        try store.append(Self.record(T.assistant("a2", parent: "u1", ms: 0, text: "retry")))
        #expect(store.contents.lines.last?.timestampMilliseconds == Self.creationMs + 3_600_000)
        #expect(store.activeLeafId == "a2" && store.tree.branches(at: "u1").map(\.entryId) == ["a1", "a2"])
        #expect(!store.contents.lines.contains { Self.isSelect($0) }, "every write so far ends on the active branch")

        // Opening the older branch: a select record under its leaf.
        try store.select(leaf: "a1")
        let select = try #require(store.contents.lines.last)
        #expect(Self.isSelect(select) && select.parentId == "a1")
        #expect(store.activeLeafId == select.id && Self.ids(store.tree.activePath) == ["u1", "a1", select.id ?? ""])
        let count = store.contents.lines.count
        try store.select(leaf: try #require(store.activeLeafId))
        #expect(store.contents.lines.count == count, "the active leaf already: nothing written")
        #expect(throws: FDConvStore.StoreError.unknownEntry("nope")) { try store.select(leaf: "nope") }
        #expect(throws: FDConvStore.StoreError.unknownEntry("nope")) { try store.append(Self.record(M.message("x", parent: "nope", ms: 0, text: "x"))) }
        #expect(store.contents.lines.count == count)

        // Several records in one call, the second under the first.
        let written = try store.append([
            Self.record(M.message("u2", parent: select.id, ms: 0, text: "next")),
            Self.record(T.assistant("a3", parent: "u2", ms: 0, text: "answer")),
        ])
        #expect(written.map(\.id) == ["u2", "a3"] && written.map(\.parentId) == [select.id, "u2"])
        #expect(store.activeLeafId == "a3" && Self.ids(store.tree.activePath) == ["u1", "a1", select.id ?? "", "u2", "a3"])

        // The file and memory agree, and reopening (the id in any case) gives the same file and tree.
        let disk = try Data(contentsOf: store.jsonlURL)
        #expect(disk == store.contents.serialized())
        let reopened = try FDConvStore.open(conversationId: Self.conversationId.lowercased(), creation: Self.creation, root: root)
        #expect(reopened.packageURL == store.packageURL && reopened.contents.serialized() == disk)
        #expect(reopened.activeLeafId == "a3" && reopened.tree.branches(at: "u1").map(\.entryId) == ["a1", "a2"])
        #expect(FDConv.piLastLinePath(reopened.tree) == FDConv.livePath(reopened.tree))
        let times = reopened.contents.lines.compactMap(\.timestampMilliseconds)
        #expect(times.count == reopened.contents.lines.count && zip(times, times.dropFirst()).allSatisfy { $0 < $1 })

        // A package holding another conversation is not opened.
        let other = try FDConvStore.open(conversationId: "other", creation: Self.creation, root: root)
        try FileManager.default.removeItem(at: other.jsonlURL)
        try FileManager.default.copyItem(at: store.jsonlURL, to: other.jsonlURL)
        #expect(throws: FDConvStore.StoreError.sessionMismatch(existing: store.conversationId, expected: "other")) {
            try FDConvStore.open(conversationId: "other", creation: Self.creation, root: root)
        }
    }

    @Test
    func `the last line stays on the active branch: erasing the latest retry writes a select under the leaf`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.open(root)
        try store.append([
            Self.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Self.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Self.record(T.assistant("a2", parent: "u1", ms: 0, text: "retry")),
        ])
        #expect(store.activeLeafId == "a2")
        try store.erase(["a2"])
        #expect(store.tree.entry(id: "a2")?.isErased == true)
        let last = try #require(store.contents.lines.last)
        #expect(Self.isSelect(last) && last.parentId == "a1", "pi would open the file at the erased retry")
        #expect(store.activeLeafId == last.id && store.tree.branchPoints(on: store.tree.activePath).isEmpty)
        #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
        #expect(store.tree.displayItems().compactMap(\.message).count == 2)
        #expect(try Data(contentsOf: store.jsonlURL) == store.contents.serialized())
    }

    /// A turn writes the reply with its tool calls before their results. In between the reply is hollow (only
    /// unanswered calls), so the turn defers the last-line rule to its end; applied at once, it would put a select
    /// beside the reply.
    @Test
    func `a tool turn defers the last-line rule to its end and leaves no select beside the reply`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.open(root)
        try store.append(Self.record(M.message("u1", parent: nil, ms: 0, text: "q")))
        try store.append(Self.record(T.callOnly("t1", parent: "u1", ms: 0, calls: ["call_0"])), keepingLastLineOnActiveBranch: false)
        try store.append(Self.record(T.result("r1", parent: "t1", ms: 0, call: "call_0")), keepingLastLineOnActiveBranch: false)
        try store.append(Self.record(T.assistant("a1", parent: "r1", ms: 0, text: "done")), keepingLastLineOnActiveBranch: false)
        try store.keepLastLineOnActiveBranch()
        #expect(!store.contents.lines.contains { Self.isSelect($0) })
        #expect(Self.ids(store.tree.activePath) == ["u1", "t1", "r1", "a1"] && store.tree.branchPoints(on: store.tree.activePath).isEmpty)

        let eager = try FDConvStore.open(conversationId: "eager", creation: Self.creation, root: root)
        try eager.append(Self.record(M.message("u1", parent: nil, ms: 0, text: "q")))
        try eager.append(Self.record(T.callOnly("t1", parent: "u1", ms: 0, calls: ["call_0"])))
        #expect(Self.isSelect(eager.contents.lines.last) && eager.contents.lines.last?.parentId == "u1")
    }

    /// Ato 5291: "delete this and after" erases the record and everything below it on every branch. Nothing is left
    /// hanging under an erased record, the fork below it is gone, and the active branch ends at its parent.
    @Test
    func `delete this and after erases every branch below the record and ends the active branch at its parent`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.open(root)
        try store.append([
            Self.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Self.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Self.record(M.message("u2", parent: "a1", ms: 0, text: "second question")),
            Self.record(T.assistant("a2", parent: "u2", ms: 0, text: "answer")),
            Self.record(M.message("u3", parent: "a2", ms: 0, text: "more")),
            Self.record(T.assistant("a3", parent: "u3", ms: 0, text: "more answer")),
            Self.record(T.entry("title", parent: "a3", ms: 0, .sessionInfo(name: "T"))),
            Self.record(T.entry("label", parent: "a2", ms: 0, .label(targetId: "a2", label: "x"))),
            Self.record(T.assistant("a2b", parent: "u2", ms: 0, text: "retry")),
            Self.record(M.message("u3b", parent: "a2b", ms: 0, text: "more on the retry")),
            Self.record(T.assistant("a3b", parent: "u3b", ms: 0, text: "retry answer")),
            Self.record(T.assistant("t2", parent: "u2", ms: 0, text: "calling", calls: ["call_0"])),
            Self.record(T.result("r2", parent: "t2", ms: 0, call: "call_0")),
            Self.record(T.assistant("a2c", parent: "r2", ms: 0, text: "after the tool")),
        ])
        #expect(store.activeLeafId == "a2c")
        #expect(store.tree.branches(at: "u2").map(\.entryId) == ["a2", "a2b", "t2"])
        #expect(store.tree.branchPoints(on: store.tree.activePath) == ["u2"])

        try store.eraseSubtree(from: "u2")
        let below = ["u2", "a2", "u3", "a3", "label", "a2b", "u3b", "a3b", "t2", "r2", "a2c"]
        for id in below { #expect(store.tree.entry(id: id)?.isErased == true, "\(id)") }
        #expect(store.tree.entry(id: "title")?.isErased == false && store.tree.title == "T", "the conversation's title stays")
        #expect(store.tree.line(id: "t2")?.json["message"]?["content"] == .array([]), "no tool calls kept below the record")
        #expect(store.activeLeafId == "a1" && Self.ids(store.tree.activePath) == ["u1", "a1"])
        #expect(!store.contents.lines.contains { Self.isSelect($0) }, "the parent is the active leaf already")

        // Reopened: no branch below the record, no fork, nothing live under an erased record.
        let reopened = try Self.open(root)
        let tree = reopened.tree
        #expect(tree.activeLeafId == "a1" && tree.branchPoints(on: tree.activePath).isEmpty)
        #expect(tree.branches(at: "a1").isEmpty && tree.branches(at: "u2").isEmpty && tree.leafId(below: "u2") == nil)
        #expect(tree.displayItems().map(\.entry.id) == ["u1", "a1"])
        #expect(T.roles(tree.projection().messages) == ["user", "assistant"])
        for entry in tree.entries where !entry.isErased && !ConversationTree.isSideEntry(entry) {
            let underErased = tree.path(to: entry.id).contains { $0.isErased }
            #expect(!underErased, "\(entry.id) hangs under an erased record")
        }
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))
    }

    @Test
    func `delete this and after: a select keeps the active branch at the parent, through the replies it keeps`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.open(root)
        try store.append([
            Self.record(M.message("u1", parent: nil, ms: 0, text: "q")),
            Self.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")),
            Self.record(M.message("u2", parent: "a1", ms: 0, text: "one way")),
            Self.record(M.message("u2b", parent: "a1", ms: 0, text: "another way")),
            Self.record(T.assistant("a2", parent: "u2", ms: 0, text: "answer")),
            Self.record(T.assistant("a2x", parent: "u2", ms: 0, text: "second answer")),
            Self.record(M.message("u3", parent: "a2", ms: 0, text: "more")),
        ])
        #expect(store.activeLeafId == "u3" && store.tree.branches(at: "u2").map(\.entryId) == ["a2", "a2x"])
        try store.eraseSubtree(from: "a2")
        #expect(store.tree.entry(id: "a2")?.isErased == true && store.tree.entry(id: "u3")?.isErased == true)
        #expect(store.tree.entry(id: "a2x")?.isErased == false, "a sibling of the record is not below it")
        // The parent keeps another reply: the active branch goes on through it (a select under u2 itself would make a
        // branch beside a2x). pi would open the file at the erased u3, so the last line gets a select under a2x.
        let first = try #require(store.contents.lines.last)
        #expect(Self.isSelect(first) && first.parentId == "a2x")
        #expect(Self.ids(store.tree.activePath) == ["u1", "a1", "u2", "a2x", first.id ?? ""])
        #expect(store.tree.branches(at: "u2").map(\.entryId) == ["a2x"] && store.tree.branchPoints(on: store.tree.activePath) == ["a1"])

        try store.eraseSubtree(from: "a2x")
        // Now u2b (newer than u2) would open: a select under u2 keeps the branch at the record's parent.
        let last = try #require(store.contents.lines.last)
        #expect(Self.isSelect(last) && last.parentId == "u2")
        #expect(Self.ids(store.tree.activePath) == ["u1", "a1", "u2", last.id ?? ""])
        #expect(store.tree.branches(at: "a1").map(\.entryId) == ["u2", "u2b"])
        #expect(store.tree.displayItems().filter { $0.message != nil }.map(\.entry.id) == ["u1", "a1", "u2"])
        #expect(FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
    }

    /// Ato 5291: a reply cut short is written as one record with stopReason "aborted" and the text exactly as
    /// received; when the same reply completes later, the interrupted record is erased in place and the complete one
    /// written at the same parent: one reply, no extra branch.
    @Test
    func `an interrupted reply is written as received and replaced in place by the complete reply`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.open(root)
        try store.append(Self.record(M.message("u1", parent: nil, ms: 0, text: "q")))
        let partialText = "Hello, wor  \n\n**bo"
        let partial = PIAssistantMessage(
            content: [.thinking(PIThinkingContent(thinking: "plan")), .text(PITextContent(text: partialText))],
            api: "openai-completions", provider: "host", model: "m", stopReason: "stop", timestamp: 5,
        )
        let interrupted = try store.appendInterruptedReply(partial, parentId: "u1", id: "p1")
        #expect(interrupted.parentId == "u1" && store.activeLeafId == "p1")
        let line = try #require(store.tree.line(id: "p1"))
        #expect(line.json["message"]?["stopReason"] == .string("aborted"))
        #expect(line.json["message"]?["content"]?.arrayValue?.last?["text"] == .string(partialText))
        #expect(store.tree.displayItems().map(\.entry.id) == ["u1", "p1"])

        let complete = PIAssistantMessage(
            content: [.thinking(PIThinkingContent(thinking: "plan")), .text(PITextContent(text: "Hello, world. **bold**"))],
            api: "openai-completions", provider: "host", model: "m", stopReason: "stop", timestamp: 9,
        )
        let replaced = try store.replaceInterruptedReply("p1", with: complete, id: "c1")
        #expect(replaced.parentId == "u1" && store.activeLeafId == "c1")
        #expect(store.tree.entry(id: "p1")?.isErased == true)
        #expect(store.tree.branches(at: "u1").map(\.entryId) == ["c1"] && store.tree.branchPoints(on: store.tree.activePath).isEmpty)
        #expect(store.tree.displayItems().map(\.entry.id) == ["u1", "c1"])
        #expect(T.roles(store.tree.projection().messages) == ["user", "assistant"])
        #expect(store.tree.line(id: "c1")?.json["message"]?["stopReason"] == .string("stop"))
        #expect(!store.contents.lines.contains { Self.isSelect($0) })
        let reopened = try Self.open(root)
        #expect(reopened.activeLeafId == "c1" && reopened.tree.displayItems().map(\.entry.id) == ["u1", "c1"])

        #expect(throws: FDConvStore.StoreError.notAnInterruptedReply("p1")) { try store.replaceInterruptedReply("p1", with: complete) }
        #expect(throws: FDConvStore.StoreError.notAnInterruptedReply("c1")) { try store.replaceInterruptedReply("c1", with: complete) }
        #expect(throws: FDConvStore.StoreError.notAnInterruptedReply("u1")) { try store.replaceInterruptedReply("u1", with: complete) }

        // The conversation went on below the interrupted reply: replacing it would leave that under an erased record.
        try store.append(Self.record(M.message("u2", parent: "c1", ms: 0, text: "go on")))
        try store.appendInterruptedReply(partial, parentId: "u2", id: "p2")
        try store.append(Self.record(M.message("u3", parent: "p2", ms: 0, text: "and?")))
        #expect(throws: FDConvStore.StoreError.interruptedReplyContinued("p2")) { try store.replaceInterruptedReply("p2", with: complete) }
    }

    @Test
    func `replacing an interrupted reply that was selected beside a retry erases its select too`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.open(root)
        try store.append(Self.record(M.message("u1", parent: nil, ms: 0, text: "q")))
        let partial = PIAssistantMessage(content: [.text(PITextContent(text: "par"))], api: "", provider: "", model: "", stopReason: "error", timestamp: 1)
        try store.appendInterruptedReply(partial, parentId: "u1", id: "p1")
        try store.append(Self.record(T.assistant("a2", parent: "u1", ms: 0, text: "retry")))
        try store.select(leaf: "p1")
        let select = try #require(store.contents.lines.last?.id)
        #expect(store.tree.branches(at: "u1").map(\.entryId) == ["p1", "a2"])

        let complete = PIAssistantMessage(content: [.text(PITextContent(text: "partial no more"))], api: "", provider: "", model: "", stopReason: "stop", timestamp: 2)
        try store.replaceInterruptedReply("p1", with: complete, id: "c1")
        #expect(store.tree.entry(id: "p1")?.isErased == true && store.tree.entry(id: select)?.isErased == true)
        #expect(store.tree.branches(at: "u1").map(\.entryId) == ["a2", "c1"], "still two replies at u1")
        #expect(store.activeLeafId == "c1" && FDConv.piLastLinePath(store.tree) == FDConv.livePath(store.tree))
    }

    /// The first open of a conversation that has only database rows converts them into its package; the rows are only
    /// read, and writes after that go to the file alone (Ato decision 4).
    @Test @MainActor
    func `first open converts the database rows once and leaves them untouched`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-store-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("Conversations", isDirectory: true)
        let seeder = try SQLiteTestSeeder(databaseDir: directory)
        let conversation = try seeder.conversationMake { $0.update(\.title, to: "First open") }
        try ConversationRequestParityTests.insert(LegacyScenarios.rich().factory.snapshot, into: conversation.id, seeder: seeder)
        try seeder.checkpointAndClose()
        let reader = seeder.makeReader()
        let before = try #require(try reader.legacyConversationSnapshot(identifier: conversation.id))
        let expected = try LegacyConversationConverter.convert(before, models: reader.legacyModelLookup())
        // The creation time as the session reads it from the database.
        let creation = before.conversation.creation

        let store = try FDConvStore.open(conversationId: conversation.id, creation: creation, root: root, storage: reader)
        #expect(store.conversationId == conversation.id.lowercased())
        #expect(store.packageURL == root.appendingPathComponent(expected.relativePath, isDirectory: true))
        #expect(try Data(contentsOf: store.jsonlURL) == expected.jsonl, "the converter's bytes, as converted")
        for name in expected.attachments.keys {
            #expect(FileManager.default.fileExists(atPath: ConversationPackage.attachmentURL(package: store.packageURL, fileName: name).path))
        }
        #expect(store.activeLeafId == ConversationTree(data: expected.jsonl).activeLeafId && store.activeLeafId != nil)

        let leaf = try #require(store.activeLeafId)
        try store.append(Self.record(M.message("new-user", parent: leaf, ms: 0, text: "a new question")))
        let after = try #require(try reader.legacyConversationSnapshot(identifier: conversation.id))
        #expect(after.conversation == before.conversation && after.messages == before.messages && after.attachments == before.attachments)
        #expect(reader.listMessages(within: conversation.id).count == before.messages.filter { !$0.removed }.count)

        // Opened again: the package is read, not converted again.
        let reopened = try FDConvStore.open(conversationId: conversation.id, creation: creation, root: root, storage: reader)
        #expect(reopened.activeLeafId == "new-user" && reopened.contents.serialized() == store.contents.serialized())
    }

    /// Review item 10 of commit 7: a first open that fails leaves no package it made, and a package folder that was there
    /// before it (files without a jsonl) stays as it was; once the rows can be read, the open converts into it.
    @Test @MainActor
    func `a first open that fails leaves nothing it made and keeps a folder that was there`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-store-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("Conversations", isDirectory: true)
        let seeder = try SQLiteTestSeeder(databaseDir: directory)
        let conversation = try seeder.conversationMake { $0.update(\.title, to: "First open fails") }
        try ConversationRequestParityTests.insert(LegacyScenarios.rich().factory.snapshot, into: conversation.id, seeder: seeder)
        try seeder.checkpointAndClose()
        var reader = seeder.makeReader()
        let snapshot = try #require(try reader.legacyConversationSnapshot(identifier: conversation.id))
        let creation = snapshot.conversation.creation
        let package = FDConvStore.packageURL(conversationId: conversation.id, creation: creation, root: root)
        let web = try #require(snapshot.messages.first { $0.role == "webSearch" }).objectId
        let direct = try ConversationFixtureTests.DirectCounts(reader)
        try direct.sqlite.exec("UPDATE Message SET webSearchStatus = X'7B6E6F74' WHERE objectId = '\(web)'")
        reader = LegacySQLiteReader(databaseDir: directory)

        #expect(throws: (any Error).self) { try FDConvStore.open(conversationId: conversation.id, creation: creation, root: root, storage: reader) }
        #expect(!FileManager.default.fileExists(atPath: package.path), "no package is left")

        let kept = package.appendingPathComponent("attachments/kept.bin", isDirectory: false)
        try FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: kept)
        #expect(throws: (any Error).self) { try FDConvStore.open(conversationId: conversation.id, creation: creation, root: root, storage: reader) }
        #expect(try Data(contentsOf: kept) == Data("kept".utf8), "the folder that was there stays")
        #expect(!FileManager.default.fileExists(atPath: ConversationPackage.jsonlURL(package: package).path))

        try direct.sqlite.exec("UPDATE Message SET webSearchStatus = X'' WHERE objectId = '\(web)'")
        reader = LegacySQLiteReader(databaseDir: directory)
        let store = try FDConvStore.open(conversationId: conversation.id, creation: creation, root: root, storage: reader)
        #expect(store.packageURL == package && FileManager.default.fileExists(atPath: store.jsonlURL.path))
        #expect(FileManager.default.fileExists(atPath: kept.path))
    }

    /// Review item 7 of commit 7: a copy that fails part way (an attachment that cannot be read) leaves no folder behind;
    /// the same copy made once it can be read is whole.
    @Test
    func `a duplicate that fails leaves no folder behind`() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.open(root)
        try store.append(Self.record(M.message("u1", parent: nil, ms: 0, text: "q")))
        let name = try #require(try store.storeAttachment(Data("secret".utf8), type: ConversationAttachmentFile.text))
        try store.append(Self.record(M.message("u2", parent: "u1", ms: 0, text: name)))
        let file = ConversationPackage.attachmentURL(package: store.packageURL, fileName: name)
        let copyCreation = Self.creation.addingTimeInterval(86400 * 40)
        let copy = FDConvStore.packageURL(conversationId: "copy-of-it", creation: copyCreation, root: root)

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        if !FileManager.default.isReadableFile(atPath: file.path) {
            #expect(throws: (any Error).self) { try store.duplicate(as: "copy-of-it", creation: copyCreation, root: root) }
            #expect(!FileManager.default.fileExists(atPath: copy.path), "the copy's folder is removed")
        } else {
            Issue.record("the attachment stays readable (running as root?): the failing copy was not tried")
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let made = try store.duplicate(as: "copy-of-it", creation: copyCreation, root: root)
        #expect(made.standardizedFileURL.path == copy.standardizedFileURL.path)
        let copied = try FDConvStore.open(conversationId: "copy-of-it", creation: copyCreation, root: root)
        #expect(copied.attachmentData(name) == Data("secret".utf8) && copied.contents.lines.count == store.contents.lines.count)
        #expect(FDConvStore.conversationId(ofPackage: made) == "copy-of-it")
        #expect(FDConvStore.packages(root: root).map(\.lastPathComponent).sorted() == [copy.lastPathComponent, store.packageURL.lastPathComponent].sorted())
    }
}
