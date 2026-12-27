import Foundation
@testable import Storage
import Testing

@Suite(.serialized)
struct FlowDownCompactionStorageTests {
    static let sessionId = "compaction-session"
    static let baseMs: Int64 = 1_765_756_800_000
    static let header = #"{"cwd":"","id":"compaction-session","timestamp":"2025-12-15T00:00:00.000Z","type":"session","version":3}"#

    static func ts(_ offset: Int64) -> String {
        ConversationTimestamp.string(milliseconds: baseMs + offset)
    }

    static func user(_ id: String, parent: String?, ms: Int64, text: String, extraBlocks: [PIContentBlock] = []) -> ConversationEntry {
        ConversationEntry(
            id: id,
            parentId: parent,
            timestamp: ts(ms),
            body: .message(.user(PIUserMessage(content: .blocks([.text(PITextContent(text: text))] + extraBlocks), timestamp: baseMs + ms))),
        )
    }

    static func assistant(_ id: String, parent: String?, ms: Int64, text: String, calls: [String] = []) -> ConversationEntry {
        var content: [PIContentBlock] = [.text(PITextContent(text: text))]
        content += calls.map { .toolCall(PIToolCallContent(id: $0, name: "tool", arguments: .object([:]), fd: BlockFD(argumentsText: "{}"))) }
        return ConversationEntry(
            id: id,
            parentId: parent,
            timestamp: ts(ms),
            body: .message(.assistant(PIAssistantMessage(
                content: content,
                api: "openai-completions",
                provider: "host",
                model: "m-\(id)",
                stopReason: calls.isEmpty ? "stop" : "toolUse",
                timestamp: baseMs + ms,
            ))),
        )
    }

    static func toolResult(_ id: String, parent: String?, ms: Int64, call: String) -> ConversationEntry {
        ConversationEntry(
            id: id,
            parentId: parent,
            timestamp: ts(ms),
            body: .message(.toolResult(PIToolResultMessage(
                toolCallId: call,
                toolName: "tool",
                content: [.text(PITextContent(text: "result \(call)"))],
                isError: false,
                timestamp: baseMs + ms,
            ))),
        )
    }

    static func system(_ id: String, parent: String?, ms: Int64, text: String, sections: [String: ConversationJSON]? = nil, toolsAdded: [ConversationJSON]? = nil) -> ConversationEntry {
        ConversationEntry(
            id: id,
            parentId: parent,
            timestamp: ts(ms),
            body: .message(.system(PISystemMessage(
                content: .text(text),
                sections: sections,
                toolsAdded: toolsAdded,
                timestamp: baseMs + ms,
            ))),
        )
    }

    static func flowDownCompaction(_ id: String, parent: String?, ms: Int64, compaction: ConversationCompaction) throws -> ConversationEntry {
        let data = try ConversationJSONCoding.encode(compaction)
        return ConversationEntry(
            id: id,
            parentId: parent,
            timestamp: ts(ms),
            body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: data),
        )
    }

    static func nativeCompaction(_ id: String, parent: String?, ms: Int64, compaction: ConversationCompaction) -> ConversationEntry {
        ConversationEntry(
            id: id,
            parentId: parent,
            timestamp: ts(ms),
            body: .compaction(compaction),
        )
    }

    static func hint(_ id: String, parent: String?, ms: Int64, text: String) -> ConversationEntry {
        ConversationEntry(
            id: id,
            parentId: parent,
            timestamp: ts(ms),
            body: .custom(customType: ConversationFileFormat.CustomType.hint, data: .object(["text": .string(text)])),
        )
    }

    static func file(_ entries: [ConversationEntry]) throws -> Data {
        var data = Data((header + "\n").utf8)
        for entry in entries {
            data = try ConversationFileWriter.appending(entry, to: data)
        }
        return data
    }

    // MARK: 1. JSON Round-Trip & Model Contract

    @Test
    func `flowdown compaction encodes and decodes with tokensAfter, usage, sections, toolsAdded, and omits nil tokensAfter`() throws {
        #expect(ConversationFileFormat.CustomType.compaction == "flowdown.compaction")
        #expect(Message.Role.compaction.rawValue == "compaction")
        #expect(Message.Role.compaction.isSupplementKind == false)

        let systemMsg = PISystemMessage(
            content: .text("Base system prompt"),
            sections: [
                "memory": .string("User likes concise replies."),
                "timezone": .string("UTC"),
            ],
            toolsAdded: [
                .object(["name": .string("web_search"), "description": .string("Search web")]),
            ],
            timestamp: Self.baseMs + 10,
        )
        var usage = PIUsage()
        usage.input = 5000
        usage.output = 400
        usage.cacheRead = 1200
        usage.totalTokens = 6600

        // Verify all initializer call forms compile without ambiguity.
        let legacyInit = ConversationCompaction(summary: "s", firstKeptEntryId: "u2", tokensBefore: 100, systemMessage: systemMsg)
        #expect(legacyInit.tokensAfter == nil)
        let afterBeforeSystem = ConversationCompaction(
            summary: "Compacted summary",
            firstKeptEntryId: "u2",
            tokensBefore: 120_000,
            tokensAfter: 18_500,
            systemMessage: systemMsg,
            usage: usage,
        )
        let afterPostSystem = ConversationCompaction(
            summary: "Compacted summary",
            firstKeptEntryId: "u2",
            tokensBefore: 120_000,
            systemMessage: systemMsg,
            tokensAfter: 18_500,
            usage: usage,
        )
        #expect(afterBeforeSystem == afterPostSystem)

        let entry = try Self.flowDownCompaction("c1", parent: "a2", ms: 20, compaction: afterBeforeSystem)
        #expect(entry.isFlowDownCompaction == true)
        #expect(entry.isErased == false)
        #expect(entry.decodedCompaction == afterBeforeSystem)

        let line = try ConversationLine(encoding: entry)
        #expect(line.type == ConversationFileFormat.EntryType.custom)
        #expect(line.json["customType"] == .string("flowdown.compaction"))
        let encodedData = try #require(line.json["data"])
        #expect(encodedData["tokensBefore"] == .int(120_000))
        #expect(encodedData["tokensAfter"] == .int(18_500))
        #expect(encodedData["usage"]?["input"] == .int(5000))
        #expect(encodedData["usage"]?["output"] == .int(400))
        #expect(encodedData["systemMessage"]?["role"] == .string("system"))
        #expect(encodedData["systemMessage"]?["sections"]?["memory"] == .string("User likes concise replies."))
        #expect(encodedData["systemMessage"]?["toolsAdded"]?.arrayValue?.first?["name"] == .string("web_search"))

        let decodedEntry = try line.entry()
        #expect(decodedEntry == entry)
        #expect(decodedEntry.isFlowDownCompaction == true)
        #expect(decodedEntry.decodedCompaction == afterBeforeSystem)

        // When tokensAfter is nil, the field is omitted from JSON.
        let withoutTokensAfter = try Self.flowDownCompaction("c2", parent: "a2", ms: 21, compaction: legacyInit)
        let withoutLine = try ConversationLine(encoding: withoutTokensAfter)
        #expect(withoutLine.json["data"]?["tokensAfter"] == nil)
        #expect(try withoutLine.entry().decodedCompaction?.tokensAfter == nil)

        // Native compaction has decodedCompaction != nil but isFlowDownCompaction == false.
        let native = Self.nativeCompaction("c3", parent: "a2", ms: 22, compaction: legacyInit)
        #expect(native.isFlowDownCompaction == false)
        #expect(native.decodedCompaction == legacyInit)

        // Malformed flowdown.compaction entries return nil from decodedCompaction.
        let noData = ConversationEntry(id: "bad1", parentId: nil, timestamp: Self.ts(1), body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: nil))
        #expect(noData.isFlowDownCompaction == true && noData.decodedCompaction == nil)
        let wrongRole = ConversationEntry(
            id: "bad2",
            parentId: nil,
            timestamp: Self.ts(2),
            body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: .object([
                "summary": .string("s"),
                "firstKeptEntryId": .string("u1"),
                "tokensBefore": .int(10),
                "systemMessage": .object(["role": .string("user"), "content": .string("nope"), "timestamp": .int(1)]),
            ])),
        )
        #expect(wrongRole.isFlowDownCompaction == true && wrongRole.decodedCompaction == nil)
    }

    // MARK: 2. Projection, postCompactionEntryIds, Older Compaction Suppression, Validation & Erasure

    @Test
    func `projection with flowdown compaction emits snapshot system, summary, kept tail without older systems, and tracks postCompactionEntryIds`() throws {
        let snapSystem = PISystemMessage(
            content: .text("compacted system"),
            sections: ["time": .string("2026-12-28")],
            toolsAdded: [.object(["name": .string("calc")])],
            timestamp: Self.baseMs + 50,
        )
        let compaction = ConversationCompaction(
            summary: "Discussed alpha and beta.",
            firstKeptEntryId: "u2",
            tokensBefore: 80_000,
            tokensAfter: 12_000,
            systemMessage: snapSystem,
        )
        let entries = [
            Self.system("s0", parent: nil, ms: 1, text: "old base system"),
            Self.user("u1", parent: "s0", ms: 2, text: "old question"),
            Self.assistant("a1", parent: "u1", ms: 3, text: "old answer"),
            Self.user("u2", parent: "a1", ms: 4, text: "kept question"),
            Self.system("s1", parent: "u2", ms: 5, text: "", sections: ["old": .string("drop me")]),
            Self.assistant("a2", parent: "s1", ms: 6, text: "kept answer"),
            try Self.flowDownCompaction("c1", parent: "a2", ms: 7, compaction: compaction),
            Self.user("u3", parent: "c1", ms: 8, text: "post compaction question"),
            Self.assistant("a3", parent: "u3", ms: 9, text: "post compaction answer"),
        ]
        let tree = ConversationTree(data: try Self.file(entries))
        let projection = tree.projection()

        #expect(projection.entries.map(\.entry.id) == ["c1", "u2", "a2", "u3", "a3"])
        #expect(projection.messages.map { $0["role"]?.stringValue } == ["system", "compactionSummary", "user", "assistant", "user", "assistant"])
        #expect(projection.messages[0]["content"] == .string("compacted system"))
        #expect(projection.messages[0]["sections"]?["time"] == .string("2026-12-28"))
        #expect(projection.messages[0]["toolsAdded"]?.arrayValue?.first?["name"] == .string("calc"))
        #expect(projection.messages[1] == .object([
            "role": .string("compactionSummary"),
            "summary": .string("Discussed alpha and beta."),
            "tokensBefore": .int(80_000),
            "timestamp": .int(Self.baseMs + 7),
        ]))
        // postCompactionEntryIds excludes keptTail (u2, a2) and compaction itself (c1), includes only entries strictly after c1.
        #expect(projection.postCompactionEntryIds == Set(["u3", "a3"]))
        #expect(!projection.postCompactionEntryIds.contains("u2"))
        #expect(!projection.postCompactionEntryIds.contains("a2"))
        #expect(!projection.postCompactionEntryIds.contains("c1"))
        #expect(projection.invalidCompactionIds.isEmpty)

        // When leaf is the compaction itself, postCompactionEntryIds is empty.
        let atCompaction = tree.projection(leafId: "c1")
        #expect(atCompaction.postCompactionEntryIds.isEmpty)

        // When leaf is before the compaction (no valid compaction on path), postCompactionEntryIds contains all path IDs.
        let beforeCompaction = tree.projection(leafId: "a2")
        #expect(beforeCompaction.postCompactionEntryIds == Set(["s0", "u1", "a1", "u2", "s1", "a2"]))

        // displayItems retains 100% of pre-compaction messages (zero compaction cut).
        #expect(tree.displayItems().map(\.entry.id) == ["s0", "u1", "a1", "u2", "s1", "a2", "c1", "u3", "a3"])

        // Empty summary omits compactionSummary and emits only systemMessage.
        let emptySummary = ConversationCompaction(summary: "", firstKeptEntryId: "u2", tokensBefore: 1000, systemMessage: snapSystem)
        let emptyTree = ConversationTree(data: try Self.file([
            Self.user("u1", parent: nil, ms: 1, text: "old"),
            Self.user("u2", parent: "u1", ms: 2, text: "kept"),
            try Self.flowDownCompaction("cEmpty", parent: "u2", ms: 3, compaction: emptySummary),
        ]))
        #expect(emptyTree.projection().messages.map { $0["role"]?.stringValue } == ["system", "user"])
    }

    @Test
    func `older flowdown or native compactions in kept tail are suppressed so system and summary are emitted once`() throws {
        let sys1 = PISystemMessage(content: .text("sys-1"), timestamp: Self.baseMs + 10)
        let sys2 = PISystemMessage(content: .text("sys-2"), timestamp: Self.baseMs + 20)
        let firstCompaction = ConversationCompaction(summary: "first summary", firstKeptEntryId: "u1", tokensBefore: 1000, systemMessage: sys1)
        let secondCompaction = ConversationCompaction(summary: "second summary", firstKeptEntryId: "u1", tokensBefore: 2000, systemMessage: sys2)

        let pairs: [(String, Bool, Bool)] = [
            ("flowdown-then-flowdown", true, true),
            ("native-then-flowdown", false, true),
            ("flowdown-then-native", true, false),
            ("native-then-native", false, false),
        ]
        for (label, firstIsFlowDown, secondIsFlowDown) in pairs {
            let c1 = firstIsFlowDown
                ? try Self.flowDownCompaction("c1", parent: "a1", ms: 3, compaction: firstCompaction)
                : Self.nativeCompaction("c1", parent: "a1", ms: 3, compaction: firstCompaction)
            let c2 = secondIsFlowDown
                ? try Self.flowDownCompaction("c2", parent: "a2", ms: 6, compaction: secondCompaction)
                : Self.nativeCompaction("c2", parent: "a2", ms: 6, compaction: secondCompaction)
            let entries = [
                Self.user("u1", parent: nil, ms: 1, text: "q1"),
                Self.assistant("a1", parent: "u1", ms: 2, text: "r1"),
                c1,
                Self.user("u2", parent: "c1", ms: 4, text: "q2"),
                Self.assistant("a2", parent: "u2", ms: 5, text: "r2"),
                c2,
                Self.user("u3", parent: "c2", ms: 7, text: "q3"),
            ]
            let tree = ConversationTree(data: try Self.file(entries))
            let projection = tree.projection()
            let roles = projection.messages.map { $0["role"]?.stringValue }
            #expect(roles == ["system", "compactionSummary", "user", "assistant", "user", "assistant", "user"], "\(label): \(roles)")
            #expect(projection.messages[0]["content"] == .string("sys-2"), "\(label)")
            #expect(projection.messages[1]["summary"] == .string("second summary"), "\(label)")
            #expect(projection.postCompactionEntryIds == Set(["u3"]), "\(label)")
        }
    }

    @Test
    func `invalid flowdown compaction targeting toolResult is rejected by writer and skipped by projection, and erased flowdown compaction is ignored`() throws {
        let sys = PISystemMessage(content: .text("sys"), timestamp: Self.baseMs + 10)
        let baseEntries = [
            Self.user("u1", parent: nil, ms: 1, text: "q1"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "calling", calls: ["call-1"]),
            Self.toolResult("r1", parent: "a1", ms: 3, call: "call-1"),
            Self.assistant("a2", parent: "r1", ms: 4, text: "done"),
            Self.user("u2", parent: "a2", ms: 5, text: "q2"),
        ]
        let baseFile = try Self.file(baseEntries)
        let badCompaction = ConversationCompaction(summary: "bad", firstKeptEntryId: "r1", tokensBefore: 500, systemMessage: sys)
        let badEntry = try Self.flowDownCompaction("cBad", parent: "u2", ms: 6, compaction: badCompaction)

        #expect(throws: ConversationTree.CompactionProblem.firstKeptIsToolResult("r1")) {
            try ConversationFileWriter.appending(badEntry, to: baseFile)
        }
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("fd-storage-compact-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try baseFile.write(to: tempURL)
        #expect(throws: ConversationTree.CompactionProblem.firstKeptIsToolResult("r1")) {
            try ConversationFileWriter.append(badEntry, toFileAt: tempURL)
        }
        #expect(try Data(contentsOf: tempURL) == baseFile)

        // When injected raw on disk, projection records invalidCompactionIds and skips it.
        var handWritten = baseFile
        handWritten.append(try ConversationLine(encoding: badEntry).raw)
        handWritten.append(0x0A)
        let badTree = ConversationTree(data: handWritten)
        let badProjection = badTree.projection()
        #expect(badProjection.invalidCompactionIds == ["cBad"])
        #expect(badProjection.messages == ConversationTree(data: baseFile).projection().messages)
        #expect(badProjection.postCompactionEntryIds == Set(["u1", "a1", "r1", "a2", "u2", "cBad"]))

        // Erasing a valid flowdown.compaction causes projection to ignore it and fall back cleanly.
        let goodCompaction = ConversationCompaction(summary: "good", firstKeptEntryId: "u2", tokensBefore: 500, systemMessage: sys)
        let goodEntry = try Self.flowDownCompaction("cGood", parent: "u2", ms: 6, compaction: goodCompaction)
        let withGood = try ConversationFileWriter.appending(Self.assistant("a3", parent: "cGood", ms: 7, text: "after"), to: ConversationFileWriter.appending(goodEntry, to: baseFile))
        let erased = ConversationErasure.erase(ids: ["cGood"], rev: 99, in: withGood)
        let erasedTree = ConversationTree(data: erased)
        #expect(erasedTree.entry(id: "cGood")?.isErased == true)
        #expect(erasedTree.line(id: "cGood")?.isErased == true)
        let erasedProjection = erasedTree.projection()
        #expect(erasedProjection.messages.map { $0["role"]?.stringValue } == ["user", "assistant", "toolResult", "assistant", "user", "assistant"])
        #expect(erasedProjection.postCompactionEntryIds == Set(["u1", "a1", "r1", "a2", "u2", "cGood", "a3"]))
        #expect(erasedProjection.entryIdsAfterErasure.contains("a3"))
        #expect(!erasedProjection.entryIdsAfterErasure.contains("a2"))
    }

    @Test
    func `corrupt compaction at index 0 after all prior entries are erased is never projected`() throws {
        let sys = PISystemMessage(content: .text("corrupt sys"), timestamp: Self.baseMs + 10)
        let baseEntries = [
            Self.user("u1", parent: nil, ms: 1, text: "q1"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "calling", calls: ["call-1"]),
            Self.toolResult("r1", parent: "a1", ms: 3, call: "call-1"),
        ]
        var handWritten = try Self.file(baseEntries)
        let badCompaction = ConversationCompaction(summary: "should never project", firstKeptEntryId: "r1", tokensBefore: 500, systemMessage: sys)
        let badEntry = try Self.flowDownCompaction("cBadAtZero", parent: "r1", ms: 4, compaction: badCompaction)
        handWritten.append(try ConversationLine(encoding: badEntry).raw)
        handWritten.append(0x0A)
        let postUser = Self.user("u2", parent: "cBadAtZero", ms: 5, text: "after corrupt")
        handWritten.append(try ConversationLine(encoding: postUser).raw)
        handWritten.append(0x0A)

        // Erase every entry before cBadAtZero (dropping a1's tool calls) so cBadAtZero lands at index 0 of contextEntries.
        let erasedAllPrior = ConversationErasure.erase(ids: ["u1", "a1", "r1"], rev: 99, in: handWritten, dropToolCalls: ["a1"])
        let tree = ConversationTree(data: erasedAllPrior)
        let projection = tree.projection()
        #expect(projection.invalidCompactionIds == ["cBadAtZero"])
        #expect(projection.entries.first?.entry.id == "cBadAtZero")
        #expect(projection.entries.first?.messages.isEmpty == true, "invalid compaction at index 0 must never be projected")
        #expect(projection.messages.map { $0["role"]?.stringValue } == ["user"])
        #expect(projection.entryIdsAfterErasure.contains("u2"))
    }

    // MARK: 3. Display Rows, rowRole Parity, supplementRows & versionRest

    @Test
    func `display rows and rowRole emit compaction role with custom message and exclude compaction from supplementRows`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-storage-compact-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FDConvStore.open(conversationId: Self.sessionId, creation: Date(timeIntervalSince1970: Double(Self.baseMs) / 1000), root: root)
        defer { store.close() }

        let sys = PISystemMessage(content: .text("sys"), timestamp: Self.baseMs)
        let fcData = try ConversationJSONCoding.encode(ConversationCompaction(summary: "s1", firstKeptEntryId: "u1", tokensBefore: 500, tokensAfter: 200, systemMessage: sys))
        let nc = ConversationCompaction(summary: "s2", firstKeptEntryId: "u2", tokensBefore: 600, systemMessage: sys)

        try store.append([
            FDConvStore.Record(id: "u1", parentId: nil, body: Self.user("u1", parent: nil, ms: 1, text: "first").body),
            FDConvStore.Record(id: "h1", parentId: "u1", body: Self.hint("h1", parent: "u1", ms: 2, text: "hint before").body),
            FDConvStore.Record(id: "c1", parentId: "h1", body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: fcData)),
            FDConvStore.Record(id: "h2", parentId: "c1", body: Self.hint("h2", parent: "c1", ms: 4, text: "hint after").body),
            FDConvStore.Record(id: "u2", parentId: "h2", body: Self.user("u2", parent: "h2", ms: 5, text: "second").body),
            FDConvStore.Record(id: "c2", parentId: "u2", body: .compaction(nc)),
            FDConvStore.Record(id: "u3", parentId: "c2", body: Self.user("u3", parent: "c2", ms: 7, text: "third").body),
            FDConvStore.Record(id: "cBad", parentId: "u3", body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: .object(["broken": .bool(true)]))),
        ])

        let defaultRows = FDConvDisplayRows.rows(of: store.tree, conversationId: Self.sessionId, attachmentData: { _ in nil }).messages
        #expect(defaultRows.map(\.objectId) == ["u1", "h1", "c1", "h2", "u2", "c2", "u3"])
        #expect(defaultRows.map(\.role) == [.user, .hint, .compaction, .hint, .user, .compaction, .user])
        #expect(defaultRows[2].document == "Context automatically compacted.")
        #expect(defaultRows[5].document == "Context automatically compacted.")

        let customRows = FDConvDisplayRows.rows(
            of: store.tree,
            conversationId: Self.sessionId,
            compactionMessage: "Custom compacted notice.",
            attachmentData: { _ in nil },
        ).messages
        #expect(customRows[2].document == "Custom compacted notice.")
        #expect(customRows[5].document == "Custom compacted notice.")

        // rowRole(of:) matches rows(of:) for every item including malformed compaction returning nil.
        let items = store.tree.displayItems()
        let roles = items.map(FDConvDisplayRows.rowRole(of:))
        #expect(roles == [.user, .hint, .compaction, .hint, .user, .compaction, .user, nil])

        // beginsTurn returns false for both flowdown.compaction and native compaction.
        #expect(FDConvDisplayRows.beginsTurn(try #require(store.tree.entry(id: "c1"))) == false)
        #expect(FDConvDisplayRows.beginsTurn(try #require(store.tree.entry(id: "c2"))) == false)

        // supplementRows(before:) stops at .compaction and never sweeps compaction markers.
        #expect(store.supplementRows(before: "u2") == Set(["h2"]))
        #expect(store.supplementRows(before: "c1") == Set(["h1"]))
        #expect(store.supplementRows(before: "u3").isEmpty)
    }

    @Test
    func `versionRest cleans orphaned flowdown compaction and turnSystem on retry branch, preserves single-version marker, and never touches native compaction`() throws {
        let sys = PISystemMessage(content: .text("sys"), timestamp: Self.baseMs)
        let fcData = try ConversationJSONCoding.encode(ConversationCompaction(summary: "s", firstKeptEntryId: "u2", tokensBefore: 500, systemMessage: sys))
        let turnSysBody: ConversationEntryBody = .message(.system(PISystemMessage(content: .text(""), sections: ["env": .string("v2")], timestamp: Self.baseMs)))

        // Case A: Retry branch under u2 has turnSystem -> flowdown.compaction -> a2 beside sibling a1.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-storage-compact-retry-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try FDConvStore.open(conversationId: Self.sessionId, creation: Date(timeIntervalSince1970: Double(Self.baseMs) / 1000), root: root)
            defer { store.close() }
            try store.append([
                FDConvStore.Record(id: "u1", parentId: nil, body: Self.user("u1", parent: nil, ms: 1, text: "q1").body),
                FDConvStore.Record(id: "a1Old", parentId: "u1", body: Self.assistant("a1Old", parent: "u1", ms: 2, text: "r1").body),
                FDConvStore.Record(id: "u2", parentId: "a1Old", body: Self.user("u2", parent: "a1Old", ms: 3, text: "q2").body),
                FDConvStore.Record(id: "a1", parentId: "u2", body: Self.assistant("a1", parent: "u2", ms: 4, text: "first reply").body),
                FDConvStore.Record(id: "ts2", parentId: "u2", body: turnSysBody),
                FDConvStore.Record(id: "c2", parentId: "ts2", body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: fcData)),
                FDConvStore.Record(id: "a2", parentId: "c2", body: Self.assistant("a2", parent: "c2", ms: 7, text: "retry reply").body),
            ])
            let extra = try store.erase(deleting: ["a2"])
            #expect(extra.contains("c2"))
            #expect(extra.contains("ts2"))
            #expect(store.tree.entry(id: "a2")?.isErased == true)
            #expect(store.tree.entry(id: "c2")?.isErased == true)
            #expect(store.tree.entry(id: "ts2")?.isErased == true)
            #expect(store.tree.entry(id: "a1")?.isErased == false)
            #expect(store.activeLeafId == "a1" || store.tree.activePath.contains { $0.id == "a1" })
        }

        // Case B: Single-version conversation with flowdown.compaction -> a2 (no sibling reply) keeps c2 alive.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-storage-compact-single-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try FDConvStore.open(conversationId: Self.sessionId, creation: Date(timeIntervalSince1970: Double(Self.baseMs) / 1000), root: root)
            defer { store.close() }
            try store.append([
                FDConvStore.Record(id: "u1", parentId: nil, body: Self.user("u1", parent: nil, ms: 1, text: "q1").body),
                FDConvStore.Record(id: "a1", parentId: "u1", body: Self.assistant("a1", parent: "u1", ms: 2, text: "r1").body),
                FDConvStore.Record(id: "u2", parentId: "a1", body: Self.user("u2", parent: "a1", ms: 3, text: "q2").body),
                FDConvStore.Record(id: "c2", parentId: "u2", body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: fcData)),
                FDConvStore.Record(id: "a2", parentId: "c2", body: Self.assistant("a2", parent: "c2", ms: 5, text: "only reply").body),
            ])
            let extra = try store.erase(deleting: ["a2"])
            #expect(!extra.contains("c2"))
            #expect(store.tree.entry(id: "a2")?.isErased == true)
            #expect(store.tree.entry(id: "c2")?.isErased == false)
            #expect(FDConvStore.shows(try #require(store.tree.entry(id: "c2"))) == true)
            let rows = FDConvDisplayRows.rows(of: store.tree, conversationId: Self.sessionId, attachmentData: { _ in nil }).messages
            #expect(rows.map(\.objectId) == ["u1", "a1", "u2", "c2"])
        }

        // Case C: Retry branch with native pi .compaction does NOT include native compaction in versionRest.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-storage-compact-native-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try FDConvStore.open(conversationId: Self.sessionId, creation: Date(timeIntervalSince1970: Double(Self.baseMs) / 1000), root: root)
            defer { store.close() }
            let nc = ConversationCompaction(summary: "native", firstKeptEntryId: "u2", tokensBefore: 500, systemMessage: sys)
            try store.append([
                FDConvStore.Record(id: "u2", parentId: nil, body: Self.user("u2", parent: nil, ms: 1, text: "q2").body),
                FDConvStore.Record(id: "a1", parentId: "u2", body: Self.assistant("a1", parent: "u2", ms: 2, text: "first").body),
                FDConvStore.Record(id: "cNative", parentId: "u2", body: .compaction(nc)),
                FDConvStore.Record(id: "a2", parentId: "cNative", body: Self.assistant("a2", parent: "cNative", ms: 4, text: "second").body),
            ])
            #expect(store.versionRest(from: "cNative", erasing: ["a2"]) == nil)
            let extra = try store.erase(deleting: ["a2"])
            #expect(!extra.contains("cNative"))
            #expect(store.tree.entry(id: "cNative")?.isErased == false)
        }
    }

    // MARK: 4. Erasure, Dual-Device iCloud Merge & 6.0.4 Compatibility

    @Test
    func `erasing flowdown compaction strips data while keeping customType, dual-device merge is deterministic, and 6 dot 0 dot 4 wire compatibility holds`() throws {
        let sys = PISystemMessage(content: .text("sys"), timestamp: Self.baseMs + 10)
        let compaction = ConversationCompaction(summary: "secret summary", firstKeptEntryId: "u2", tokensBefore: 1000, tokensAfter: 250, systemMessage: sys)
        let entries = [
            Self.user("u1", parent: nil, ms: 1, text: "q1"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "r1"),
            Self.user("u2", parent: "a1", ms: 3, text: "q2"),
            try Self.flowDownCompaction("c1", parent: "u2", ms: 4, compaction: compaction),
            Self.assistant("a2", parent: "c1", ms: 5, text: "r2"),
        ]
        let deviceA = try Self.file(entries)

        // Erasing strips `data` while keeping `type: "custom"`, `customType: "flowdown.compaction"`, and `fd.erased: true`.
        let erasedA = ConversationErasure.erase(ids: ["c1"], rev: 99, in: deviceA)
        let erasedLine = try #require(ConversationFileContents.parse(erasedA).lines.first { $0.id == "c1" })
        #expect(erasedLine.type == ConversationFileFormat.EntryType.custom)
        #expect(erasedLine.json["customType"] == .string("flowdown.compaction"))
        #expect(erasedLine.json["data"] == nil)
        #expect(erasedLine.isErased == true)
        #expect(erasedLine.rev == 99)
        let erasedEntry = try erasedLine.entry()
        #expect(erasedEntry.isErased == true && erasedEntry.isFlowDownCompaction == true && erasedEntry.decodedCompaction == nil)

        // Dual-device merge: Device B continues with u3 on its branch while Device A has c1 + a2.
        let deviceB = try Self.file([
            Self.user("u1", parent: nil, ms: 1, text: "q1"),
            Self.assistant("a1", parent: "u1", ms: 2, text: "r1"),
            Self.user("u2", parent: "a1", ms: 3, text: "q2"),
            Self.assistant("a2b", parent: "u2", ms: 6, text: "r2 from B"),
        ])
        let mergedAB = try ConversationMerge.merge([deviceA, deviceB]).data
        let mergedBA = try ConversationMerge.merge([deviceB, deviceA]).data
        #expect(mergedAB == mergedBA)
        #expect(try ConversationMerge.merge([mergedAB, mergedAB]).data == mergedAB)
        let originalC1Raw = ConversationFileContents.parse(deviceA).lines.first { $0.id == "c1" }?.raw
        let mergedC1Raw = ConversationFileContents.parse(mergedAB).lines.first { $0.id == "c1" }?.raw
        #expect(mergedC1Raw == originalC1Raw)

        // Dual-device merge when Device A erases c1 and Device B still has live c1.
        let erasedMerge1 = try ConversationMerge.merge([erasedA, deviceA]).data
        let erasedMerge2 = try ConversationMerge.merge([deviceA, erasedA]).data
        #expect(erasedMerge1 == erasedMerge2)
        #expect(ConversationFileContents.parse(erasedMerge1).lines.first { $0.id == "c1" }?.isErased == true)

        // 6.0.4 compatibility: wire record uses type="custom", customType="flowdown.compaction", keeps parent chain and raw JSON bytes.
        let parsed = ConversationFileContents.parse(deviceA)
        let c1Line = try #require(parsed.lines.first { $0.id == "c1" })
        #expect(c1Line.type == "custom")
        #expect(c1Line.parentId == "u2")
        #expect(parsed.lines.first { $0.id == "a2" }?.parentId == "c1")
        let decoded = try c1Line.entry()
        guard case let .custom(customType, rawData) = decoded.body else {
            Issue.record("flowdown.compaction must decode as .custom for 6.0.4 compatibility")
            return
        }
        #expect(customType == "flowdown.compaction")
        #expect(rawData?["summary"] == .string("secret summary"))
        #expect(try ConversationMerge.normalize(deviceA) == deviceA)
        let tree = ConversationTree(data: deviceA)
        #expect(tree.path(to: "a2").map(\.id) == ["u1", "a1", "u2", "c1", "a2"])
    }

    // MARK: 5. AttachmentCleanup Preserves Pre-Compaction Attachments

    @Test
    func `pre-compaction attachments remain used and are never deleted by local or iCloud cleanup`() throws {
        let img1 = Data([0x89, 0x50, 0x4E, 0x47]) + Data("pre-compaction-image".utf8)
        let doc1 = Data("pre-compaction-document".utf8)
        let img2 = Data([0x89, 0x50, 0x4E, 0x47]) + Data("post-compaction-image".utf8)
        let img3 = Data([0x89, 0x50, 0x4E, 0x47]) + Data("deleted-image".utf8)

        let nameImg1 = ConversationAttachmentFile.fileName(for: img1, type: ConversationAttachmentFile.detectType(img1))
        let nameDoc1 = ConversationAttachmentFile.fileName(for: doc1, type: ConversationAttachmentFile.text)
        let nameImg2 = ConversationAttachmentFile.fileName(for: img2, type: ConversationAttachmentFile.detectType(img2))
        let nameImg3 = ConversationAttachmentFile.fileName(for: img3, type: ConversationAttachmentFile.detectType(img3))

        let imgBlock: (String) -> PIContentBlock = { file in
            .image(PIImageContent(data: "", mimeType: "image/png", fd: BlockFD(kind: "image", file: file)))
        }
        let docBlock: (String) -> PIContentBlock = { file in
            .text(PITextContent(text: "doc", fd: BlockFD(kind: "document", file: file)))
        }

        let sys = PISystemMessage(content: .text("sys"), timestamp: Self.baseMs + 10)
        let compaction = ConversationCompaction(summary: "summarized early turns", firstKeptEntryId: "u2", tokensBefore: 5000, tokensAfter: 800, systemMessage: sys)
        let entries = [
            Self.user("u1", parent: nil, ms: 1, text: "early turn", extraBlocks: [imgBlock(nameImg1), docBlock(nameDoc1)]),
            Self.assistant("a1", parent: "u1", ms: 2, text: "early reply"),
            Self.user("u2", parent: "a1", ms: 3, text: "kept turn", extraBlocks: [imgBlock(nameImg2)]),
            Self.assistant("a2", parent: "u2", ms: 4, text: "kept reply"),
            try Self.flowDownCompaction("c1", parent: "a2", ms: 5, compaction: compaction),
            Self.user("u3", parent: "c1", ms: 6, text: "to delete", extraBlocks: [imgBlock(nameImg3)]),
        ]
        let jsonl = try Self.file(entries)
        let contents = ConversationFileContents.parse(jsonl)
        let allNames = Set([nameImg1, nameDoc1, nameImg2, nameImg3])
        #expect(AttachmentCleanup.used(allNames, in: contents) == allNames)
        #expect(AttachmentCleanup.unused(allNames, in: contents).isEmpty)

        // Local cleanup after deleting u3 removes ONLY img3; pre-compaction img1 & doc1 stay on disk.
        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-storage-compact-local-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: localDir) }
        let localArea = LocalDataArea(rootURL: localDir.appendingPathComponent("FlowDown", isDirectory: true))
        DataAreaRegistry.register(localArea)
        DataAreaRegistry.registerLocalState(localDir.appendingPathComponent("Local", isDirectory: true), forConversationsRoot: localArea.conversationsURL)
        defer { DataAreaRegistry.unregister(localArea) }

        let convId = Self.sessionId
        let localPkg = ConversationPackage.packageURL(root: localArea.conversationsURL, conversationId: convId, creationMilliseconds: Self.baseMs)
        let attachments = [nameImg1: img1, nameDoc1: doc1, nameImg2: img2, nameImg3: img3]
        try ConversationPackage.write(jsonl: jsonl, attachments: attachments, to: localPkg)
        let localJsonlURL = ConversationPackage.jsonlURL(package: localPkg)
        let nowMs = ConversationTimestamp.milliseconds(of: Date())
        try ConversationErasure.erase(ids: ["u3"], rev: nowMs, in: Data(contentsOf: localJsonlURL)).write(to: localJsonlURL)
        let relPath = try #require(FDConvStore.relativePath(ofPackage: localPkg, root: localArea.conversationsURL))
        let localSnap = DataAreaPackageSnapshot(relativePath: relPath, packageURL: localPkg, isDownloaded: true, jsonlSize: 0, jsonlMtimeMs: 0)
        AttachmentCleanup.note(ConversationFileContents.parse(try Data(contentsOf: localJsonlURL)), of: localSnap, in: localArea, now: Date())
        try DataAreaQueue.conversation(convId).run("drain local cleanup") {}
        let localRemaining = Set(try FileManager.default.contentsOfDirectory(atPath: localPkg.appendingPathComponent("attachments").path))
        #expect(localRemaining == Set([nameImg1, nameDoc1, nameImg2]))

        // iCloud cleanup after 8 days + confirmation removes ONLY img3; pre-compaction img1 & doc1 stay on disk.
        let prevUpToDate = AttachmentCleanup.isUpToDate
        let prevNetwork = AttachmentCleanup.network
        let onlineNetwork = DownloadNetworkMonitor(isStarted: true)
        onlineNetwork.take(DownloadNetworkMonitor.PathSnapshot(isSatisfied: true, isExpensiveOrConstrained: false, hasUnmeteredInterface: true))
        AttachmentCleanup.isUpToDate = { _ in true }
        AttachmentCleanup.network = onlineNetwork
        defer {
            AttachmentCleanup.isUpToDate = prevUpToDate
            AttachmentCleanup.network = prevNetwork
        }

        let cloudDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-storage-compact-icloud-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cloudDir) }
        let cloudArea = ICloudDataArea(rootURL: cloudDir.appendingPathComponent("FlowDown", isDirectory: true), identity: "icloud-compact-test", download: { _ in })
        DataAreaRegistry.register(cloudArea)
        DataAreaRegistry.registerLocalState(cloudDir.appendingPathComponent("Local", isDirectory: true), forConversationsRoot: cloudArea.conversationsURL)
        defer { DataAreaRegistry.unregister(cloudArea) }

        let cloudConvId = "compaction-icloud-session"
        let cloudHeader = #"{"cwd":"","id":"compaction-icloud-session","timestamp":"2025-12-15T00:00:00.000Z","type":"session","version":3}"#
        var cloudJsonl = Data((cloudHeader + "\n").utf8)
        for entry in entries { cloudJsonl = try ConversationFileWriter.appending(entry, to: cloudJsonl) }
        let cloudPkg = ConversationPackage.packageURL(root: cloudArea.conversationsURL, conversationId: cloudConvId, creationMilliseconds: Self.baseMs)
        try ConversationPackage.write(jsonl: cloudJsonl, attachments: attachments, to: cloudPkg)
        let cloudJsonlURL = ConversationPackage.jsonlURL(package: cloudPkg)
        let eightDays: TimeInterval = 8 * 24 * 60 * 60
        let deletedAt = Date().addingTimeInterval(-eightDays)
        try ConversationErasure.erase(ids: ["u3"], rev: ConversationTimestamp.milliseconds(of: deletedAt), in: Data(contentsOf: cloudJsonlURL)).write(to: cloudJsonlURL)
        let cloudRelPath = try #require(FDConvStore.relativePath(ofPackage: cloudPkg, root: cloudArea.conversationsURL))
        let cloudSnap = DataAreaPackageSnapshot(relativePath: cloudRelPath, packageURL: cloudPkg, isDownloaded: true, jsonlSize: 0, jsonlMtimeMs: 0)
        let firstLookTime = Date()
        AttachmentCleanup.note(ConversationFileContents.parse(try Data(contentsOf: cloudJsonlURL)), of: cloudSnap, in: cloudArea, now: firstLookTime)
        try DataAreaQueue.conversation(cloudConvId).run("drain icloud first look") {}
        AttachmentCleanup.lookAtDue(in: cloudArea, now: firstLookTime.addingTimeInterval(20 * 60))
        try DataAreaQueue.conversation(cloudConvId).run("drain icloud confirm look") {}
        let cloudRemaining = Set(try FileManager.default.contentsOfDirectory(atPath: cloudPkg.appendingPathComponent("attachments").path))
        #expect(cloudRemaining == Set([nameImg1, nameDoc1, nameImg2]))
    }
}
