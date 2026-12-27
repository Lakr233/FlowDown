import Foundation
@testable import Storage
import Testing

@Suite
struct ConversationTreeTests {
    typealias M = ConversationMergeTests

    static func custom(_ id: String, parent: String?, ms: Int64, type: String, data: ConversationJSON? = nil) -> ConversationEntry {
        ConversationEntry(id: id, parentId: parent, timestamp: M.ts(ms), body: .custom(customType: type, data: data))
    }

    static func entry(_ id: String, parent: String?, ms: Int64, _ body: ConversationEntryBody) -> ConversationEntry {
        ConversationEntry(id: id, parentId: parent, timestamp: M.ts(ms), body: body)
    }

    static func assistant(_ id: String, parent: String?, ms: Int64, text: String, calls: [String] = []) -> ConversationEntry {
        var content: [PIContentBlock] = [.text(PITextContent(text: text))]
        content += calls.map { .toolCall(PIToolCallContent(id: $0, name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))) }
        return entry(id, parent: parent, ms: ms, .message(.assistant(PIAssistantMessage(
            content: content, api: "openai-completions", provider: "host", model: "m\(id)", stopReason: calls.isEmpty ? "stop" : "toolUse", timestamp: ms,
        ))))
    }

    static func result(_ id: String, parent: String?, ms: Int64, call: String) -> ConversationEntry {
        entry(id, parent: parent, ms: ms, .message(.toolResult(PIToolResultMessage(toolCallId: call, toolName: "tool", content: [.text(PITextContent(text: "out \(call)"))], isError: false, timestamp: ms))))
    }

    static func tree(_ entries: [ConversationEntry]) throws -> ConversationTree {
        let file = try M.file(entries)
        // Every tree built here is also indexed both ways (one walk, and a view per leaf as before): same result.
        ConversationTreeIndexingTests.expectSameIndexing(file)
        ConversationTreeIndexingTests.expectWalkMatchesViews(file)
        return ConversationTree(data: file)
    }

    @Test
    func `the leaf is the latest entry that is not a side entry, ties go by id, and select chooses a branch`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            M.message("a1", parent: "u1", ms: 2, text: "first", role: "assistant"),
            M.message("a2", parent: "u1", ms: 3, text: "second", role: "assistant"),
            Self.entry("title", parent: "a2", ms: 9, .sessionInfo(name: "T")),
            Self.custom("meta", parent: "title", ms: 10, type: ConversationFileFormat.CustomType.meta, data: .object(["isFavorite": .bool(true)])),
            Self.entry("label", parent: "a1", ms: 11, .label(targetId: "a1", label: "x")),
        ]
        var tree = try Self.tree(entries)
        #expect(tree.activeLeafId == "a2")
        #expect(tree.activePath.map(\.id) == ["u1", "a2"])
        #expect(tree.branchPoints(on: tree.activePath) == ["u1"])
        #expect(tree.title == "T" && tree.meta["isFavorite"] == .bool(true))

        // Selecting the older reply: a select entry under it is the latest non-side entry.
        tree = try Self.tree(entries + [Self.custom("sel", parent: "a1", ms: 12, type: ConversationFileFormat.CustomType.select)])
        #expect(tree.activeLeafId == "sel" && tree.activePath.map(\.id) == ["u1", "a1", "sel"])
        // Side entries never make a fork: a1 has a label and a select below it, one counts.
        #expect(tree.branchPoints(on: tree.activePath) == ["u1"])

        // Same timestamp: the larger id wins.
        tree = try Self.tree([M.message("x", parent: nil, ms: 5, text: "x"), M.message("y", parent: nil, ms: 5, text: "y")])
        #expect(tree.activeLeafId == "y")

        // A reply written in the same millisecond as the hint it hangs on, with a smaller id, is still the leaf: the
        // parent comes first in the file, and pi opens the file at the reply (seen in a generated seed conversation).
        let sameMillisecond = [
            M.message("u1", parent: nil, ms: 5, text: "q"),
            Self.custom("h9", parent: "u1", ms: 7, type: ConversationFileFormat.CustomType.hint, data: .object(["text": .string("trimmed")])),
            M.message("a1", parent: "h9", ms: 7, text: "reply", role: "assistant"),
            Self.entry("title", parent: "a1", ms: 8, .sessionInfo(name: "T")),
        ]
        let file = try ConversationMerge.normalize(M.file(sameMillisecond))
        tree = ConversationTree(data: file)
        #expect(ConversationFileContents.parse(file).lines.compactMap(\.id) == ["u1", "h9", "a1", "title"])
        #expect(tree.activeLeafId == "a1" && tree.activePath.map(\.id) == ["u1", "h9", "a1"])
        #expect(FDConv.piLastLinePath(tree) == FDConv.livePath(tree))
    }

    @Test
    func `title and meta take the last written values and erased entries do not count`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.entry("t1", parent: "u1", ms: 2, .sessionInfo(name: "Old")),
            Self.custom("m1", parent: "t1", ms: 3, type: ConversationFileFormat.CustomType.meta, data: .object(["icon": .string("a.png"), "isFavorite": .bool(false)])),
            Self.custom("m2", parent: "m1", ms: 4, type: ConversationFileFormat.CustomType.meta, data: .object(["isFavorite": .bool(true)])),
            Self.entry("t2", parent: "m2", ms: 5, .sessionInfo(name: "New")),
        ]
        let file = try M.file(entries)
        var tree = ConversationTree(data: file)
        #expect(tree.title == "New")
        #expect(tree.meta == ["icon": .string("a.png"), "isFavorite": .bool(true)])
        tree = ConversationTree(data: ConversationErasure.erase(ids: ["t2", "m2"], rev: 9, in: file))
        #expect(tree.title == "Old" && tree.meta["isFavorite"] == .bool(false))
    }

    @Test
    func `projection follows pi: latest compaction, kept range without system messages, latest context edit per entry`() throws {
        let system = PISystemMessage(content: .text("compacted system prompt"), timestamp: 50)
        let entries = [
            Self.entry("s0", parent: nil, ms: 1, .message(.system(PISystemMessage(content: .text("system v1"), timestamp: 1)))),
            M.message("u1", parent: "s0", ms: 2, text: "old question"),
            Self.assistant("a1", parent: "u1", ms: 3, text: "old answer"),
            M.message("u2", parent: "a1", ms: 4, text: "kept question"),
            Self.entry("s1", parent: "u2", ms: 5, .message(.system(PISystemMessage(content: .text("system v2"), timestamp: 5)))),
            Self.assistant("a2", parent: "s1", ms: 6, text: "kept answer"),
            Self.entry("c1", parent: "a2", ms: 7, .compaction(ConversationCompaction(summary: "summary", firstKeptEntryId: "u2", tokensBefore: 1234, systemMessage: system))),
            Self.entry("e1", parent: "c1", ms: 8, .contextEdit(targetId: "u2", replacement: ConversationContextReplacement(content: .text("first edit")))),
            Self.entry("e2", parent: "e1", ms: 9, .contextEdit(targetId: "u2", replacement: ConversationContextReplacement(content: .text("second edit")))),
            Self.entry("e3", parent: "e2", ms: 10, .contextEdit(targetId: "a2", replacement: ConversationContextReplacement(content: .text("edited answer")))),
            Self.entry("h1", parent: "e3", ms: 11, .custom(customType: ConversationFileFormat.CustomType.hint, data: .object(["text": .string("hint")]))),
            Self.entry("cm", parent: "h1", ms: 12, .customMessage(ConversationCustomMessage(customType: "note", content: .text("custom"), details: nil, display: true))),
            M.message("u3", parent: "cm", ms: 13, text: "new question"),
            Self.entry("e4", parent: "u3", ms: 14, .contextEdit(targetId: "u3", replacement: nil)),
            Self.entry("t", parent: "e4", ms: 15, .modelChange(provider: "p", modelId: "m")),
            Self.entry("th", parent: "t", ms: 16, .thinkingLevelChange(thinkingLevel: "high")),
        ]
        let tree = try Self.tree(entries)
        let projection = tree.projection()
        #expect(projection.entries.map(\.entry.id) == ["c1", "u2", "a2", "e1", "e2", "e3", "h1", "cm", "u3", "e4", "t", "th"])
        let messages = projection.messages
        #expect(messages.map { $0["role"]?.stringValue } == ["system", "compactionSummary", "user", "assistant", "custom"])
        #expect(messages[0]["content"] == .string("compacted system prompt"))
        #expect(messages[1] == .object(["role": .string("compactionSummary"), "summary": .string("summary"), "tokensBefore": .int(1234), "timestamp": .int(1_765_756_800_007)]))
        #expect(messages[2]["content"] == .string("second edit"))
        #expect(messages[3]["content"] == .array([.object(["type": .string("text"), "text": .string("edited answer")])]))
        #expect(messages[4]["customType"] == .string("note") && messages[4]["display"] == .bool(true) && messages[4]["details"] == nil)
        #expect(projection.thinkingLevel == "high" && projection.model?.modelId == "m")

        // An erase request on the compaction changes nothing (a compaction cannot be erased); an erased edit points at
        // itself, so its target falls back to the edit before it.
        let file = try M.file(entries)
        let erasedFile = ConversationErasure.erase(ids: ["c1", "e2"], rev: 1, in: file)
        let rawLine = { (data: Data, id: String) in ConversationFileContents.parse(data).lines.first { $0.id == id }?.raw }
        #expect(rawLine(erasedFile, "c1") == rawLine(file, "c1"))
        #expect(FDConv.entry(erasedFile, id: "e2") == .object([
            "type": .string("context_edit"), "id": .string("e2"), "parentId": .string("e1"), "timestamp": .string(M.ts(9)),
            "targetId": .string("e2"), "replacement": .null, "fd": .object(["erased": .bool(true), "rev": .int(1)]),
        ]))
        let erased = ConversationTree(data: erasedFile).projection()
        #expect(erased.messages.map { $0["role"]?.stringValue } == ["system", "compactionSummary", "user", "assistant", "custom"])
        #expect(erased.messages[2]["content"] == .string("first edit"))
    }

    @Test
    func `an erased retry is neither the leaf nor a fork, and erased entries are the leaf only when nothing else is left`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "first"),
            Self.assistant("a2", parent: "u1", ms: 3, text: "retry"),
            Self.entry("title", parent: "a2", ms: 4, .sessionInfo(name: "T")),
        ]
        let file = try M.file(entries)
        let before = ConversationTree(data: file)
        #expect(before.activeLeafId == "a2" && before.branchPoints(on: before.activePath) == ["u1"])

        let erasedFile = ConversationErasure.erase(ids: ["a2"], rev: 9, in: file)
        let tree = ConversationTree(data: erasedFile)
        #expect(tree.activeLeafId == "a1")
        #expect(tree.activePath.map(\.id) == ["u1", "a1"])
        #expect(tree.branchPoints(on: tree.activePath).isEmpty, "a2 and everything below it is erased: no fork at u1")
        #expect(tree.displayItems().map(\.entry.id) == ["u1", "a1"])
        #expect(tree.projection().messages.compactMap { $0["content"]?.arrayValue?.first?["text"]?.stringValue } == ["q", "first"])

        // Review round 4, item 3: pi opens the file at its last line, the title under the erased retry, so pi stops at
        // the erased retry while FlowDown is at a1. The pi check counts this file as "last line off FlowDown's branch".
        #expect(ConversationFileContents.parse(erasedFile).lines.last?.id == "title")
        #expect(FDConv.piLastLinePath(tree) == ["u1"] && FDConv.livePath(tree) == ["u1", "a1"])
        try FDConv.export("latest-retry-deleted", jsonl: erasedFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)
        // The rule for writers (mapping v4): after erasing, a last line off the active branch gets a select under the
        // active leaf appended, and pi opens the file on FlowDown's branch.
        let selected = try ConversationFileWriter.appending(Self.custom("sel", parent: "a1", ms: 10, type: ConversationFileFormat.CustomType.select), to: erasedFile)
        let selectedTree = ConversationTree(data: selected)
        #expect(selectedTree.activeLeafId == "sel" && selectedTree.branchPoints(on: selectedTree.activePath).isEmpty)
        #expect(FDConv.piLastLinePath(selectedTree) == FDConv.livePath(selectedTree))
        #expect(selectedTree.projection().messages == tree.projection().messages)
        try FDConv.export("latest-retry-deleted-select", jsonl: selected, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // An erased child with something live below it still leads somewhere: that is a fork.
        let continued = try M.file(entries + [M.message("u2", parent: "a2", ms: 5, text: "go on")])
        let forked = ConversationTree(data: ConversationErasure.erase(ids: ["a2"], rev: 9, in: continued))
        #expect(forked.activeLeafId == "u2" && forked.branchPoints(on: forked.activePath) == ["u1"])

        // Every candidate erased: the latest of them, deterministically; nothing is shown or sent.
        let gone = ConversationTree(data: ConversationErasure.erase(ids: ["u1", "a1", "a2"], rev: 9, in: file))
        #expect(gone.activeLeafId == "a2")
        #expect(gone.displayItems().isEmpty && gone.projection().messages.isEmpty)
    }

    /// S3 and N4 with pi: an erased edit means nothing to pi either, an erase request leaves a compaction as it is, and
    /// an edit applies from its own line (pi keeps fields such as `cache_control` on known blocks). Exported for
    /// `fdconv_pi_compat.ts`, which checks pi's projection without erased entries against ours.
    @Test
    func `context edits and compaction: pi without erased entries equals our projection, and the view shows the edit`() throws {
        let base = [
            M.message("u1", parent: nil, ms: 1, text: "question"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "answer"),
        ]
        let edit1 = #"{"fd":{"rev":3},"id":"e1","parentId":"a1","replacement":{"content":[{"cache_control":{"type":"ephemeral"},"text":"edited question","type":"text"}]},"targetId":"u1","timestamp":"\#(M.ts(3))","type":"context_edit"}"#
        var file = try M.file(base)
        file.append(Data((edit1 + "\n").utf8))
        file = try ConversationFileWriter.appending(Self.entry("e2", parent: "e1", ms: 4, .contextEdit(targetId: "u1", replacement: ConversationContextReplacement(content: .text("later edit")))), to: file)
        file = try ConversationFileWriter.appending(Self.entry("e3", parent: "e2", ms: 5, .contextEdit(targetId: "a1", replacement: nil)), to: file)
        file = try ConversationFileWriter.appending(M.message("u2", parent: "e3", ms: 6, text: "next"), to: file)

        // Before erasing: the latest edit shows, and a null replacement hides its target from the view and the model.
        let live = ConversationTree(data: file)
        #expect(live.projection().messages.map { $0["role"]?.stringValue } == ["user", "user"])
        #expect(live.projection().messages.first?["content"] == .string("later edit"))
        let liveDisplay = live.displayItems()
        #expect(liveDisplay.map(\.entry.id) == ["u1", "u2"], "context edits are applied, not listed")
        guard case let .user(shown)? = liveDisplay.first?.message, case let .text(text) = shown.content else {
            Issue.record("u1 should show the edited text")
            return
        }
        #expect(text == "later edit")
        try FDConv.export("context-edit", jsonl: file, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // Erasing e2 and e3: e1 applies again from its own line, cache_control included, and a1 is back.
        let erasedFile = ConversationErasure.erase(ids: ["e2", "e3"], rev: 9, in: file)
        let erased = ConversationTree(data: erasedFile)
        let messages = erased.projection().messages
        #expect(messages.map { $0["role"]?.stringValue } == ["user", "assistant", "user"])
        #expect(messages[0]["content"] == .array([.object([
            "type": .string("text"), "text": .string("edited question"), "cache_control": .object(["type": .string("ephemeral")]),
        ])]))
        let display = erased.displayItems()
        #expect(display.map(\.entry.id) == ["u1", "a1", "u2"])
        guard case let .user(edited)? = display.first?.message, case let .blocks(blocks) = edited.content, case let .text(block)? = blocks.first else {
            Issue.record("u1 should show e1's text")
            return
        }
        #expect(block.text == "edited question")
        try FDConv.export("context-edit-erased", jsonl: erasedFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // A compaction: an erase request is a no-op, byte for byte; a compaction line flagged erased by hand still
        // compacts, as it does in pi.
        let system = PISystemMessage(content: .text("compacted system prompt"), timestamp: 50)
        let compacted = try M.file([
            Self.entry("s0", parent: nil, ms: 1, .message(.system(PISystemMessage(content: .text("system v1"), timestamp: 1)))),
            M.message("u1", parent: "s0", ms: 2, text: "old question"),
            Self.assistant("a1", parent: "u1", ms: 3, text: "old answer"),
            M.message("u2", parent: "a1", ms: 4, text: "kept question"),
            Self.assistant("a2", parent: "u2", ms: 5, text: "kept answer"),
            Self.entry("c1", parent: "a2", ms: 6, .compaction(ConversationCompaction(summary: "summary", firstKeptEntryId: "u2", tokensBefore: 99, systemMessage: system))),
            M.message("u3", parent: "c1", ms: 7, text: "new question"),
            Self.assistant("a3", parent: "u3", ms: 8, text: "new answer"),
        ])
        #expect(ConversationErasure.erase(ids: ["c1"], rev: 9, in: compacted) == compacted)
        let expectedRoles = ["system", "compactionSummary", "user", "assistant", "user", "assistant"]
        #expect(ConversationTree(data: compacted).projection().messages.map { $0["role"]?.stringValue } == expectedRoles)
        try FDConv.export("compaction-erase-noop", jsonl: ConversationErasure.erase(ids: ["c1"], rev: 9, in: compacted), conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)
        var flagged = ConversationFileContents.parse(compacted)
        flagged.lines = flagged.lines.map { line in
            guard line.id == "c1", case var .object(fields) = line.json else { return line }
            fields["fd"] = .object(["erased": .bool(true), "rev": .int(9)])
            return ConversationLine(json: .object(fields))
        }
        let flaggedTree = ConversationTree(data: flagged.serialized())
        #expect(flaggedTree.entry(id: "c1")?.isErased == false && flaggedTree.line(id: "c1")?.isErased == false)
        #expect(flaggedTree.projection().messages == ConversationTree(data: compacted).projection().messages)
        try FDConv.export("compaction-flagged-erased", jsonl: flagged.serialized(), conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)
    }

    @Test
    func `erased entries leave the projection and tool calls and results are only kept in pairs`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "calling", calls: ["c1", "c2", "c3"]),
            Self.result("r1", parent: "a1", ms: 3, call: "c1"),
            Self.result("r2", parent: "r1", ms: 4, call: "c2"),
            Self.result("r9", parent: "r2", ms: 5, call: "c9"),
            M.message("u2", parent: "r9", ms: 6, text: "next"),
        ]
        let file = ConversationErasure.erase(ids: ["r2"], rev: 7, in: try M.file(entries))
        let tree = ConversationTree(data: file)
        let projection = tree.projection()
        #expect(projection.entries.map(\.entry.id) == ["u1", "a1", "r1", "r9", "u2"])
        let assistant = try #require(projection.messages.first { $0["role"]?.stringValue == "assistant" })
        #expect(assistant["content"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["c1"])
        #expect(projection.messages.filter { $0["role"]?.stringValue == "toolResult" }.compactMap { $0["toolCallId"]?.stringValue } == ["c1"])
        #expect(projection.droppedToolCallIds == ["c2", "c3"] && projection.droppedToolResultIds == ["c9"])
        // pi's own projection (before pairing) still has them; the erased result is gone.
        #expect(projection.unpairedMessages.filter { $0["role"]?.stringValue == "toolResult" }.count == 2)

        let display = tree.displayItems()
        #expect(display.map(\.entry.id) == ["u1", "a1", "r1", "u2"])
        guard case let .assistant(shown) = display[1].message else {
            Issue.record("assistant expected")
            return
        }
        let shownCalls = shown.content.compactMap { block -> String? in
            guard case let .toolCall(call) = block else { return nil }
            return call.id
        }
        #expect(shownCalls == ["c1"])
    }

    static func roles(_ messages: [ConversationJSON]) -> [String?] { messages.map { $0["role"]?.stringValue } }

    static func blockTypes(_ message: PIAgentMessage?) -> [String] {
        guard case let .assistant(assistant)? = message else { return [] }
        return assistant.content.map { block -> String in
            switch block {
            case .toolCall: "toolCall"
            case .text: "text"
            case .thinking: "thinking"
            default: "other"
            }
        }
    }

    /// Review item 1: deleting an assistant that called tools clears its text and reasoning only. Its calls stay, so
    /// they and their results still reach the model and the view (pi reads the same erased line with its calls).
    @Test
    func `an erased assistant keeps its tool calls in the projection and the view, without its text`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "calling", calls: ["c1", "c2"]),
            Self.result("r1", parent: "a1", ms: 3, call: "c1"),
            Self.result("r2", parent: "r1", ms: 4, call: "c2"),
            Self.assistant("a2", parent: "r2", ms: 5, text: "done"),
        ]
        let file = ConversationErasure.erase(ids: ["a1"], rev: 9, in: try M.file(entries))
        let tree = ConversationTree(data: file)
        let erasedEntry = try #require(tree.entry(id: "a1"))
        #expect(erasedEntry.isErased && ConversationTree.keepsToolCalls(erasedEntry) && ConversationTree.isInContext(erasedEntry))
        let projection = tree.projection()
        #expect(projection.entries.map(\.entry.id) == ["u1", "a1", "r1", "r2", "a2"])
        #expect(projection.droppedToolCallIds.isEmpty && projection.droppedToolResultIds.isEmpty)
        #expect(Self.roles(projection.messages) == ["user", "assistant", "toolResult", "toolResult", "assistant"])
        let erased = projection.messages[1]
        #expect(erased["content"]?.arrayValue?.map { $0["type"]?.stringValue } == ["toolCall", "toolCall"], "no text, no reasoning")
        #expect(erased["stopReason"]?.stringValue == "toolUse" && erased["model"]?.stringValue == "ma1")
        #expect(projection.unpairedMessages == projection.messages)
        let display = tree.displayItems()
        #expect(display.map(\.entry.id) == ["u1", "a1", "r1", "r2", "a2"])
        #expect(Self.blockTypes(display[1].message) == ["toolCall", "toolCall"])
        try FDConv.export("erased-assistant-keeps-calls", jsonl: file, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // Erased with its calls dropped: the calls and their results leave together; the erased reply is not shown.
        let droppedFile = ConversationErasure.erase(ids: ["a1"], rev: 9, in: try M.file(entries), dropToolCalls: ["a1"])
        let dropped = ConversationTree(data: droppedFile)
        #expect(dropped.entry(id: "a1").map(ConversationTree.isInContext) == false)
        #expect(Self.roles(dropped.projection().messages) == ["user", "assistant"])
        #expect(dropped.projection().droppedToolResultIds == ["c1", "c2"])
        #expect(dropped.displayItems().map(\.entry.id) == ["u1", "a2"])
    }

    /// Review item 3: a result pairs only with a call of the closest assistant before it (after its call, before the
    /// next assistant). Providers that number calls `call_0` every turn are never paired across turns.
    @Test
    func `tool results pair with the closest assistant before them, so ids reused across turns never pair across turns`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "first turn"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "calling", calls: ["call_0"]),
            Self.result("r1", parent: "a1", ms: 3, call: "call_0"),
            Self.assistant("a1b", parent: "r1", ms: 4, text: "first done"),
            M.message("u2", parent: "a1b", ms: 5, text: "second turn"),
            Self.assistant("a2", parent: "u2", ms: 6, text: "calling again", calls: ["call_0"]),
            Self.result("r2", parent: "a2", ms: 7, call: "call_0"),
            Self.assistant("a2b", parent: "r2", ms: 8, text: "second done"),
        ]
        let file = try M.file(entries)
        let live = ConversationTree(data: file).projection()
        #expect(live.droppedToolCallIds.isEmpty && live.droppedToolResultIds.isEmpty)
        #expect(Self.roles(live.messages) == ["user", "assistant", "toolResult", "assistant", "user", "assistant", "toolResult", "assistant"])

        // The first turn's result is erased: its call goes (it has no result in its own turn), the second turn keeps both.
        let erasedFile = ConversationErasure.erase(ids: ["r1"], rev: 9, in: file)
        let tree = ConversationTree(data: erasedFile)
        let projection = tree.projection()
        #expect(projection.droppedToolCallIds == ["call_0"] && projection.droppedToolResultIds.isEmpty)
        let a1 = try #require(projection.entries.first { $0.entry.id == "a1" }?.messages.first)
        #expect(a1["content"]?.arrayValue?.map { $0["type"]?.stringValue } == ["text"], "the first turn's call is not sent")
        let a2 = try #require(projection.entries.first { $0.entry.id == "a2" }?.messages.first)
        #expect(a2["content"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["call_0"])
        #expect(projection.entries.first { $0.entry.id == "r2" }?.messages.count == 1)
        #expect(Self.blockTypes(tree.displayItems().first { $0.entry.id == "a1" }?.message) == ["text"])
        try FDConv.export("duplicate-call-ids-across-turns", jsonl: erasedFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // A result after the next assistant answers nothing: the call and the result both go.
        let late = try Self.tree([
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "calling", calls: ["c1"]),
            Self.assistant("a2", parent: "a1", ms: 3, text: "talking"),
            Self.result("r1", parent: "a2", ms: 4, call: "c1"),
        ]).projection()
        #expect(late.droppedToolCallIds == ["c1"] && late.droppedToolResultIds == ["c1"])
        #expect(Self.roles(late.messages) == ["user", "assistant", "assistant"])
    }

    /// Review item 5: the compaction rules are part of the format. `systemMessage` is required, `firstKeptEntryId` must
    /// not name a tool result, and an empty summary sends no summary message.
    @Test
    func `a compaction needs its system message, never keeps from a tool result, and sends no empty summary`() throws {
        let system = PISystemMessage(content: .text("compacted system prompt"), timestamp: 50)
        let file = try M.file([
            M.message("u1", parent: nil, ms: 1, text: "old question"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "calling", calls: ["c1"]),
            Self.result("r1", parent: "a1", ms: 3, call: "c1"),
            Self.assistant("a2", parent: "r1", ms: 4, text: "answer"),
            M.message("u2", parent: "a2", ms: 5, text: "kept question"),
        ])
        let uncompacted = ConversationTree(data: file).projection().messages
        #expect(Self.roles(uncompacted) == ["user", "assistant", "toolResult", "assistant", "user"])

        // No systemMessage: the line is not a compaction (an unknown entry, kept as it is): nothing is cut or sent.
        let noSystem = #"{"firstKeptEntryId":"u2","id":"c1","parentId":"u2","summary":"summary","timestamp":"\#(M.ts(6))","tokensBefore":10,"type":"compaction"}"#
        let noSystemFile = file + Data((noSystem + "\n").utf8)
        let noSystemTree = ConversationTree(data: noSystemFile)
        var isUnknown = false
        if case let .unknown(type, _)? = noSystemTree.entry(id: "c1")?.body { isUnknown = type == "compaction" }
        #expect(isUnknown, "a compaction without a system message does not decode as one")
        #expect(noSystemTree.projection().messages == uncompacted)
        #expect(throws: (any Error).self) { try ConversationJSONCoding.decode(ConversationCompaction.self, from: ConversationJSON.parse(Data(noSystem.utf8))) }
        try FDConv.export("compaction-without-system-message", jsonl: noSystemFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // Review round 4: flagged erased, such a line is still not erased (a compaction line never is, by its type), for
        // the entry and the line alike; an erase request leaves it as it is.
        let flaggedNoSystem = #"{"fd":{"erased":true,"rev":9},"firstKeptEntryId":"u2","id":"c1","parentId":"u2","summary":"summary","timestamp":"\#(M.ts(6))","tokensBefore":10,"type":"compaction"}"#
        let flaggedFile = file + Data((flaggedNoSystem + "\n").utf8)
        let flaggedTree = ConversationTree(data: flaggedFile)
        let flaggedLine = try #require(flaggedTree.line(id: "c1"))
        #expect(flaggedTree.entry(id: "c1")?.isErased == false && flaggedLine.isErased == false)
        #expect(ConversationErasure.erasedLine(flaggedLine).raw == flaggedLine.raw)
        #expect(flaggedTree.activeLeafId == "c1")
        #expect(flaggedTree.projection().entries.map(\.entry.id).contains("c1"))
        #expect(flaggedTree.projection().messages == uncompacted)
        try FDConv.export("compaction-without-system-message-flagged-erased", jsonl: flaggedFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // Review round 4: a systemMessage whose role is not "system" is no system message: not a compaction either.
        let wrongRole = #"{"firstKeptEntryId":"u2","id":"c5","parentId":"u2","summary":"summary","systemMessage":{"content":"not a system prompt","role":"user","timestamp":50},"timestamp":"\#(M.ts(6))","tokensBefore":10,"type":"compaction"}"#
        let wrongRoleFile = file + Data((wrongRole + "\n").utf8)
        let wrongRoleTree = ConversationTree(data: wrongRoleFile)
        var wrongRoleIsUnknown = false
        if case let .unknown(type, _)? = wrongRoleTree.entry(id: "c5")?.body { wrongRoleIsUnknown = type == "compaction" }
        #expect(wrongRoleIsUnknown, "a compaction whose system message has another role does not decode as one")
        #expect(wrongRoleTree.projection().messages == uncompacted && wrongRoleTree.projection().invalidCompactionIds.isEmpty)
        #expect(throws: (any Error).self) { try ConversationJSONCoding.decode(ConversationCompaction.self, from: ConversationJSON.parse(Data(wrongRole.utf8))) }
        try FDConv.export("compaction-system-message-wrong-role", jsonl: wrongRoleFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // firstKeptEntryId names a toolResult: the writer refuses it (in memory and on disk); written by hand, it is not applied.
        let keepsResult = Self.entry("c2", parent: "u2", ms: 6, .compaction(ConversationCompaction(summary: "summary", firstKeptEntryId: "r1", tokensBefore: 10, systemMessage: system)))
        #expect(throws: ConversationTree.CompactionProblem.firstKeptIsToolResult("r1")) { try ConversationFileWriter.appending(keepsResult, to: file) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-compaction-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try file.write(to: url)
        #expect(throws: ConversationTree.CompactionProblem.firstKeptIsToolResult("r1")) { try ConversationFileWriter.append(keepsResult, toFileAt: url) }
        #expect(try Data(contentsOf: url) == file, "nothing written")
        var handWritten = file
        handWritten.append(try ConversationLine(encoding: keepsResult).raw)
        handWritten.append(0x0A)
        let handTree = ConversationTree(data: handWritten)
        #expect(handTree.projection().invalidCompactionIds == ["c2"])
        #expect(handTree.projection().messages == uncompacted)
        try FDConv.export("compaction-keeps-tool-result", jsonl: handWritten, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)
        // Kept from the assistant that made the call instead: written and applied.
        let fromCall = Self.entry("c3", parent: "u2", ms: 6, .compaction(ConversationCompaction(summary: "summary", firstKeptEntryId: "a1", tokensBefore: 10, systemMessage: system)))
        let fromCallTree = ConversationTree(data: try ConversationFileWriter.appending(fromCall, to: file))
        #expect(fromCallTree.projection().invalidCompactionIds.isEmpty)
        #expect(Self.roles(fromCallTree.projection().messages) == ["system", "compactionSummary", "assistant", "toolResult", "assistant", "user"])

        // firstKeptEntryId names a tool result on another branch: only the compaction's own path counts, so it is no
        // problem; the compaction applies and keeps nothing before it, as in pi (the pi check looks it up the same way).
        let sideBranch = try ConversationFileWriter.appending(Self.result("rx", parent: "ax", ms: 8, call: "cx"), to: ConversationFileWriter.appending(Self.assistant("ax", parent: "u1", ms: 7, text: "other", calls: ["cx"]), to: file))
        let elsewhere = Self.entry("c6", parent: "u2", ms: 9, .compaction(ConversationCompaction(summary: "summary", firstKeptEntryId: "rx", tokensBefore: 10, systemMessage: system)))
        let elsewhereFile = try ConversationFileWriter.appending(elsewhere, to: sideBranch)
        let elsewhereTree = ConversationTree(data: elsewhereFile)
        #expect(elsewhereTree.activeLeafId == "c6" && elsewhereTree.projection().invalidCompactionIds.isEmpty)
        #expect(Self.roles(elsewhereTree.projection().messages) == ["system", "compactionSummary"])
        try FDConv.export("compaction-first-kept-on-another-branch", jsonl: elsewhereFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        // An empty summary: the system message, and no summary message.
        let empty = Self.entry("c4", parent: "u2", ms: 6, .compaction(ConversationCompaction(summary: "", firstKeptEntryId: "u2", tokensBefore: 10, systemMessage: system)))
        let emptyFile = try ConversationFileWriter.appending(empty, to: file)
        let emptyMessages = ConversationTree(data: emptyFile).projection().messages
        #expect(Self.roles(emptyMessages) == ["system", "user"])
        #expect(emptyMessages.first?["content"] == .string("compacted system prompt"))
        try FDConv.export("compaction-empty-summary", jsonl: emptyFile, conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)
    }

    static func callOnly(_ id: String, parent: String?, ms: Int64, calls: [String]) -> ConversationEntry {
        entry(id, parent: parent, ms: ms, .message(.assistant(PIAssistantMessage(
            content: calls.map { .toolCall(PIToolCallContent(id: $0, name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))) },
            api: "", provider: "", model: "", stopReason: "toolUse", timestamp: ms,
        ))))
    }

    /// Review round 4, item 2: a hollow assistant (tool calls and nothing else, none of them answered in its window) is
    /// neither shown nor sent and makes no fork; its calls are not counted as dropped. Answered, it is a reply like any
    /// other; partly answered, the unanswered call is dropped and counted as before.
    @Test
    func `a hollow assistant is neither shown nor sent and makes no fork`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.callOnly("stand", parent: "u1", ms: 2, calls: ["c1"]),
            Self.assistant("a1", parent: "u1", ms: 3, text: "calling", calls: ["c1"]),
            Self.result("r1", parent: "a1", ms: 4, call: "c1"),
            Self.assistant("a2", parent: "r1", ms: 5, text: "done"),
        ]
        let tree = try Self.tree(entries)
        #expect(tree.activePath.map(\.id) == ["u1", "a1", "r1", "a2"])
        #expect(tree.branchPoints(on: tree.activePath).isEmpty, "the hollow assistant is no fork")
        #expect(tree.projection().hollowAssistantIds.isEmpty)
        let hollow = tree.projection(leafId: "stand")
        #expect(hollow.hollowAssistantIds == ["stand"] && hollow.droppedToolCallIds.isEmpty && hollow.droppedToolResultIds.isEmpty)
        #expect(Self.roles(hollow.messages) == ["user"])
        #expect(hollow.unpairedMessages.count == 2, "pi's projection still has it")
        #expect(tree.displayItems(leafId: "stand").map(\.entry.id) == ["u1"])

        // Answered on its own branch: a reply like any other, and so a fork.
        let answered = try Self.tree(entries + [Self.result("r9", parent: "stand", ms: 6, call: "c1")])
        #expect(answered.activeLeafId == "r9" && answered.branchPoints(on: answered.activePath) == ["u1"])
        #expect(Self.roles(answered.projection().messages) == ["user", "assistant", "toolResult"])
        #expect(answered.projection().hollowAssistantIds.isEmpty)

        // Partly answered: the unanswered call is dropped and counted, the reply stays.
        let partly = try Self.tree([
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.callOnly("two", parent: "u1", ms: 2, calls: ["c1", "c2"]),
            Self.result("r1", parent: "two", ms: 3, call: "c1"),
        ]).projection()
        #expect(partly.droppedToolCallIds == ["c2"] && partly.hollowAssistantIds.isEmpty)
        #expect(Self.roles(partly.messages) == ["user", "assistant", "toolResult"])

        // A result after the next assistant does not answer it: still hollow, and the result is dropped as before.
        let late = try Self.tree([
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.callOnly("stand", parent: "u1", ms: 2, calls: ["c1"]),
            Self.assistant("a1", parent: "stand", ms: 3, text: "talking"),
            Self.result("r1", parent: "a1", ms: 4, call: "c1"),
        ])
        #expect(late.projection().hollowAssistantIds == ["stand"] && late.projection().droppedToolResultIds == ["c1"])
        #expect(Self.roles(late.projection().messages) == ["user", "assistant"])
        #expect(late.displayItems().map(\.entry.id) == ["u1", "a1"])
    }

    /// Review round 5, item 1: a hollow assistant written last (a stand-in left without results after merging, or a
    /// reply cut off between its calls and their results) does not take the leaf: the reply beside it stays on the
    /// active branch, and the hollow one is no fork. Also further down, and with only side entries below it.
    @Test
    func `a hollow assistant written last does not hide the reply beside it`() throws {
        let entries = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            M.message("a1", parent: "u1", ms: 2, text: "first", role: "assistant"),
            Self.callOnly("h", parent: "u1", ms: 3, calls: ["c1"]),
        ]
        let tree = try Self.tree(entries)
        #expect(tree.activeLeafId == "a1")
        #expect(tree.activePath.map(\.id) == ["u1", "a1"])
        #expect(tree.displayItems().map(\.entry.id) == ["u1", "a1"])
        #expect(Self.roles(tree.projection().messages) == ["user", "assistant"])
        #expect(tree.branchPoints(on: tree.activePath).isEmpty, "the hollow assistant is no fork")
        #expect(tree.branches(at: "u1") == [ConversationTree.Branch(entryId: "a1", leafId: "a1")], "a switch at u1 offers only a1")
        try FDConv.export("hollow-reply-written-last", jsonl: M.file(entries), conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        let deeper = try Self.tree([
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "answer"),
            M.message("u2", parent: "a1", ms: 3, text: "again"),
            Self.assistant("a2", parent: "u2", ms: 4, text: "second answer"),
            Self.callOnly("h", parent: "u2", ms: 5, calls: ["c1"]),
            Self.entry("label", parent: "h", ms: 6, .label(targetId: "h", label: "x")),
            Self.custom("meta", parent: "h", ms: 7, type: ConversationFileFormat.CustomType.meta, data: .object([:])),
        ])
        #expect(deeper.activeLeafId == "a2")
        #expect(deeper.activePath.map(\.id) == ["u1", "a1", "u2", "a2"])
        #expect(deeper.branchPoints(on: deeper.activePath).isEmpty)
        #expect(deeper.displayItems().map(\.entry.id) == ["u1", "a1", "u2", "a2"])
    }

    /// Review round 5: one rule for what is hollow, the view's. A context edit that replaces the only result of a
    /// call-only reply with null leaves the reply hollow on that branch (the view and the request leave it out): the
    /// branch shows nothing, so it is no fork and not the leaf. Replaced with text instead, the result still answers the
    /// call: a fork, and the leaf (the edit is the latest entry).
    @Test
    func `a branch that a context edit leaves hollow is no fork and not the leaf`() throws {
        let base = [
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "first"),
            Self.callOnly("x", parent: "u1", ms: 3, calls: ["c1"]),
            Self.result("r", parent: "x", ms: 4, call: "c1"),
        ]
        let nulledEntries = base + [Self.entry("e", parent: "r", ms: 5, .contextEdit(targetId: "r", replacement: nil))]
        let nulled = try Self.tree(nulledEntries)
        // On its own branch the view shows nothing below u1: x is hollow once r is gone.
        #expect(nulled.displayItems(leafId: "e").map(\.entry.id) == ["u1"])
        #expect(nulled.projection(leafId: "e").hollowAssistantIds == ["x"])
        #expect(nulled.activeLeafId == "a1")
        #expect(nulled.branchPoints(on: nulled.activePath).isEmpty, "x's branch shows nothing: no fork")
        #expect(nulled.displayItems().map(\.entry.id) == ["u1", "a1"])
        // Review round 6, item 2: below x there is a leaf, but x is no branch a switch at u1 can offer.
        #expect(nulled.leafId(below: "x") == "e")
        #expect(nulled.branches(at: "u1").map(\.entryId) == ["a1"])
        #expect(nulled.branches(at: "u1") == [ConversationTree.Branch(entryId: "a1", leafId: "a1")])
        try FDConv.export("context-edit-leaves-reply-hollow", jsonl: M.file(nulledEntries), conversationId: M.sessionId, creationMilliseconds: 1_765_756_800_000)

        let edited = try Self.tree(base + [Self.entry("e", parent: "r", ms: 5, .contextEdit(targetId: "r", replacement: ConversationContextReplacement(content: .text("short"))))])
        #expect(edited.activeLeafId == "e" && edited.branchPoints(on: edited.activePath) == ["u1"])
        #expect(edited.branches(at: "u1") == [
            ConversationTree.Branch(entryId: "a1", leafId: "a1"), ConversationTree.Branch(entryId: "x", leafId: "e"),
        ], "oldest first, each with the leaf to select")
        #expect(edited.branches(at: "x") == [ConversationTree.Branch(entryId: "r", leafId: "e")])
        #expect(edited.branches(at: "e").isEmpty && edited.branches(at: "missing").isEmpty)
        #expect(edited.displayItems().map(\.entry.id) == ["u1", "x", "r"])
        #expect(edited.projection().hollowAssistantIds.isEmpty)
    }

    @Test
    func `flowdown compaction projects like native compaction, tracks postCompactionEntryIds, suppresses older compactions, validates firstKeptEntryId, and can be erased`() throws {
        let sys1 = PISystemMessage(content: .text("system snapshot 1"), sections: ["s": .string("1")], timestamp: 50)
        let sys2 = PISystemMessage(content: .text("system snapshot 2"), sections: ["s": .string("2")], toolsAdded: [.object(["name": .string("t")])], timestamp: 80)
        let c1Payload = ConversationCompaction(summary: "first summary", firstKeptEntryId: "u2", tokensBefore: 5000, tokensAfter: 900, systemMessage: sys1)
        let c2Payload = ConversationCompaction(summary: "second summary", firstKeptEntryId: "u2", tokensBefore: 9000, tokensAfter: 1500, systemMessage: sys2)

        let entries = [
            Self.entry("s0", parent: nil, ms: 1, .message(.system(PISystemMessage(content: .text("old sys"), timestamp: 1)))),
            M.message("u1", parent: "s0", ms: 2, text: "old q"),
            Self.assistant("a1", parent: "u1", ms: 3, text: "old a"),
            M.message("u2", parent: "a1", ms: 4, text: "kept q"),
            Self.entry("s1", parent: "u2", ms: 5, .message(.system(PISystemMessage(content: .text("drop sys"), timestamp: 5)))),
            Self.assistant("a2", parent: "s1", ms: 6, text: "kept a"),
            Self.custom("c1", parent: "a2", ms: 7, type: ConversationFileFormat.CustomType.compaction, data: try ConversationJSONCoding.encode(c1Payload)),
            M.message("u3", parent: "c1", ms: 8, text: "mid q"),
            Self.assistant("a3", parent: "u3", ms: 9, text: "mid a"),
            Self.custom("c2", parent: "a3", ms: 10, type: ConversationFileFormat.CustomType.compaction, data: try ConversationJSONCoding.encode(c2Payload)),
            M.message("u4", parent: "c2", ms: 11, text: "new q"),
            Self.assistant("a4", parent: "u4", ms: 12, text: "new a"),
        ]
        let file = try M.file(entries)
        let tree = try Self.tree(entries)
        let projection = tree.projection()
        #expect(Self.roles(projection.messages) == ["system", "compactionSummary", "user", "assistant", "user", "assistant", "user", "assistant"])
        #expect(projection.messages[0]["content"] == .string("system snapshot 2"))
        #expect(projection.messages[1]["summary"] == .string("second summary"))
        #expect(projection.postCompactionEntryIds == Set(["u4", "a4"]))
        #expect(!projection.postCompactionEntryIds.contains("a2") && !projection.postCompactionEntryIds.contains("a3"))
        #expect(tree.displayItems().map(\.entry.id) == ["s0", "u1", "a1", "u2", "s1", "a2", "c1", "u3", "a3", "c2", "u4", "a4"])

        // Erasing c2 falls back cleanly to c1.
        let erasedC2 = ConversationTree(data: ConversationErasure.erase(ids: ["c2"], rev: 20, in: file))
        let fallback = erasedC2.projection()
        #expect(fallback.messages[0]["content"] == .string("system snapshot 1"))
        #expect(fallback.messages[1]["summary"] == .string("first summary"))
        #expect(fallback.postCompactionEntryIds == Set(["u3", "a3", "c2", "u4", "a4"]))

        // Invalid flowdown.compaction targeting a toolResult is rejected by writer and recorded in invalidCompactionIds.
        let toolFile = try M.file([
            M.message("u1", parent: nil, ms: 1, text: "q"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "call", calls: ["k1"]),
            Self.result("r1", parent: "a1", ms: 3, call: "k1"),
            Self.assistant("a2", parent: "r1", ms: 4, text: "ans"),
        ])
        let bad = Self.custom(
            "cBad",
            parent: "a2",
            ms: 5,
            type: ConversationFileFormat.CustomType.compaction,
            data: try ConversationJSONCoding.encode(ConversationCompaction(summary: "bad", firstKeptEntryId: "r1", tokensBefore: 100, systemMessage: sys1)),
        )
        #expect(throws: ConversationTree.CompactionProblem.firstKeptIsToolResult("r1")) {
            try ConversationFileWriter.appending(bad, to: toolFile)
        }
        var rawBad = toolFile
        rawBad.append(try ConversationLine(encoding: bad).raw)
        rawBad.append(0x0A)
        let badTree = ConversationTree(data: rawBad)
        #expect(badTree.projection().invalidCompactionIds == ["cBad"])
        #expect(badTree.projection().messages == ConversationTree(data: toolFile).projection().messages)
    }
}
