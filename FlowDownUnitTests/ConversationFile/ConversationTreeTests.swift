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
        ConversationTree(data: try M.file(entries))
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

        // Erasing the compaction undoes it; erasing an edit drops it.
        let erased = ConversationTree(data: ConversationErasure.erase(ids: ["c1", "e2"], rev: 1, in: try M.file(entries)))
        let full = erased.projection()
        #expect(full.messages.map { $0["role"]?.stringValue } == ["system", "user", "assistant", "user", "system", "assistant", "custom"])
        #expect(full.messages[3]["content"] == .string("first edit"))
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
}
