import Foundation
@testable import Storage
import Testing

@Suite
struct ConversationFileCodecTests {
    @Test
    func `canonical lines sort keys, keep slashes, escape like JSON.stringify, and write integral numbers as integers`() throws {
        let value: ConversationJSON = .object([
            "b": .string("a/b \"q\" \\ \n\t\u{01} é 😀"),
            "a": .int(3),
            "B": .double(2.0),
            "c": .double(1.5),
            "z": .array([.null, .bool(true), .bool(false)]),
            "é": .object([:]),
        ])
        let text = value.canonicalString()
        #expect(text == #"{"B":2,"a":3,"b":"a/b \"q\" \\ \n\t\u0001 é 😀","c":1.5,"z":[null,true,false],"é":{}}"#)
        #expect(try ConversationJSON.parse(text) == .object([
            "b": .string("a/b \"q\" \\ \n\t\u{01} é 😀"), "a": .int(3), "B": .int(2), "c": .double(1.5),
            "z": .array([.null, .bool(true), .bool(false)]), "é": .object([:]),
        ]))
        // Escaped slashes and escaped non-ASCII from other writers parse.
        #expect(try ConversationJSON.parse(#"{"u":"\u00e9\/x","n":-1.25e2}"#) == .object(["u": .string("é/x"), "n": .double(-125)]))
        // U+2028 and U+2029 are written raw, as JSON.stringify writes them (escaped or raw on input).
        let separators = "a\u{2028}b\u{2029}c"
        #expect(try ConversationJSON.parse(#""a\u2028b\u2029c""#) == .string(separators))
        #expect(try ConversationJSON.parse("\"" + separators + "\"") == .string(separators))
        #expect(ConversationJSON.string(separators).canonicalData() == Data([0x22, 0x61, 0xE2, 0x80, 0xA8, 0x62, 0xE2, 0x80, 0xA9, 0x63, 0x22]))
        // Lone surrogates (pi can write them: JSON.stringify escapes an unpaired one). A Swift string cannot hold one,
        // so each becomes U+FFFD: the value JS gets from `JSON.parse(text).toWellFormed()`, and the canonical bytes are
        // `JSON.stringify` of that (checked with bun: "\ud800x" -> 22 ef bf bd 78 22). A line already in a file keeps
        // its own bytes, unpaired escape included.
        let lone: [(text: String, value: String, bytes: [UInt8])] = [
            (#""\ud800x""#, "\u{FFFD}x", [0x22, 0xEF, 0xBF, 0xBD, 0x78, 0x22]),
            (#""\udc00""#, "\u{FFFD}", [0x22, 0xEF, 0xBF, 0xBD, 0x22]),
            (#""\ud83d\u0041""#, "\u{FFFD}A", [0x22, 0xEF, 0xBF, 0xBD, 0x41, 0x22]),
            (#""\ud83d\ude00""#, "\u{1F600}", [0x22, 0xF0, 0x9F, 0x98, 0x80, 0x22]),
        ]
        for (text, value, bytes) in lone {
            let parsed = try ConversationJSON.parse(text)
            #expect(parsed == .string(value), "\(text)")
            #expect(parsed.canonicalData() == Data(bytes), "\(text)")
        }
        let piLine = #"{"id":"a","parentId":null,"timestamp":"2025-12-15T08:04:28.000Z","type":"message","message":{"role":"user","content":"\ud800x","timestamp":1}}"#
        let piFile = #"{"cwd":"","id":"s","timestamp":"2025-12-15T08:04:27.123Z","type":"session","version":3}"# + "\n" + piLine + "\n"
        let piContents = ConversationFileContents.parse(Data(piFile.utf8))
        #expect(piContents.lines.first?.raw == Data(piLine.utf8) && piContents.serialized() == Data(piFile.utf8))
        #expect(throws: ConversationJSONParseError.self) { try ConversationJSON.parse("{\"a\":1,}") }
        #expect(throws: ConversationJSONParseError.self) { try ConversationJSON.parse("{\"a\":1} x") }
    }

    @Test
    func `timestamps are ISO 8601 UTC with milliseconds and new entries are never earlier than their parent`() {
        #expect(ConversationTimestamp.string(milliseconds: 0) == "1970-01-01T00:00:00.000Z")
        #expect(ConversationTimestamp.string(milliseconds: 1_765_785_867_123) == "2025-12-15T08:04:27.123Z")
        #expect(ConversationTimestamp.string(milliseconds: 951_782_400_000) == "2000-02-29T00:00:00.000Z")
        #expect(ConversationTimestamp.string(milliseconds: -1) == "1969-12-31T23:59:59.999Z")
        for ms: Int64 in [0, 1, 999, 1_765_785_867_123, 4_102_444_800_000, -86_400_001] {
            #expect(ConversationTimestamp.milliseconds(of: ConversationTimestamp.string(milliseconds: ms)) == ms)
        }
        #expect(ConversationTimestamp.milliseconds(of: "2025-12-15T08:04:27Z") == 1_765_785_867_000)
        #expect(ConversationTimestamp.milliseconds(of: "2025-12-15T08:04:27.1234Z") == 1_765_785_867_123)
        #expect(ConversationTimestamp.milliseconds(of: "2025-12-15 08:04:27") == nil)
        let parent = ConversationTimestamp.string(milliseconds: 2_000_000_000_000)
        #expect(ConversationTimestamp.nextMilliseconds(now: Date(timeIntervalSince1970: 1_000_000), parentTimestamp: parent) == 2_000_000_000_001)
        #expect(ConversationTimestamp.nextMilliseconds(now: Date(timeIntervalSince1970: 3_000_000_000), parentTimestamp: parent) == 3_000_000_000_000)
    }

    @Test
    func `parsing skips blank and malformed lines, keeps every line's bytes, and preserves unknown entries and blocks`() throws {
        let header = #"{"cwd":"","id":"s1","timestamp":"2025-12-15T08:04:27.123Z","type":"session","version":3}"#
        let odd = #"{ "type" : "message", "id":"a", "parentId":null, "timestamp":"2025-12-15T08:04:28.000Z", "message":{"role":"user","content":[{"type":"text","text":"hi"},{"type":"video","url":"x"}],"timestamp":1} }"#
        let unknown = #"{"id":"b","parentId":"a","timestamp":"2025-12-15T08:04:29.000Z","type":"future_kind","payload":{"x":[1,2]}}"#
        let text = [header, "", odd, "not json", "{\"type\":\"message\"}", unknown + "\r", "  ", "{\"id\":\"c\",\"type\":\"session\"}"].joined(separator: "\n")
        let contents = ConversationFileContents.parse(Data(text.utf8))
        #expect(contents.header?.id == "s1")
        #expect(contents.lines.map(\.id) == ["a", "b"])
        #expect(contents.skippedLineNumbers == [4, 5, 8])
        #expect(contents.lines[0].raw == Data(odd.utf8))
        #expect(contents.serialized() == Data((header + "\n" + odd + "\n" + unknown + "\n").utf8))

        let entries = contents.entries()
        guard case let .message(.user(user)) = entries[0].body, case let .blocks(blocks) = user.content else {
            Issue.record("first entry should decode as a user message")
            return
        }
        guard case let .unknown(raw) = blocks[1] else {
            Issue.record("the video block should stay raw")
            return
        }
        #expect(raw["url"] == .string("x"))
        guard case let .unknown(type, fields) = entries[1].body else {
            Issue.record("the future entry should stay raw")
            return
        }
        #expect(type == "future_kind" && fields["payload"] == .object(["x": .array([.int(1), .int(2)])]))
        // Re-encoding keeps unknown fields and blocks.
        let reencoded = try ConversationLine(encoding: entries[1]).json
        #expect(reencoded == contents.lines[1].json)
        let reencodedUser = try ConversationLine(encoding: entries[0]).json
        #expect(reencodedUser["message"]?["content"] == contents.lines[0].json["message"]?["content"])
    }

    @Test
    func `every entry type encodes canonically and decodes to the same value`() throws {
        let ts = ConversationTimestamp.string(milliseconds: 1_765_785_867_123)
        let bodies: [ConversationEntryBody] = [
            .message(.system(PISystemMessage(content: .text("sys"), timestamp: 1))),
            .message(.user(PIUserMessage(content: .blocks([.text(PITextContent(text: "q", fd: BlockFD(kind: "context")))]), timestamp: 2, fd: MessageFD(promptTimestamp: "now")))),
            .message(.assistant(PIAssistantMessage(
                content: [.thinking(PIThinkingContent(thinking: "t")), .text(PITextContent(text: "a")),
                          .toolCall(PIToolCallContent(id: "c1", name: "f", arguments: .object(["k": .string("v")]), fd: BlockFD(argumentsText: "{\"k\":\"v\"}")))],
                api: "openai-completions", provider: "api.example.com", model: "m", stopReason: "toolUse", timestamp: 3,
                fd: MessageFD(modelId: "id", thinkingMs: 1500),
            ))),
            .message(.toolResult(PIToolResultMessage(toolCallId: "c1", toolName: "f", content: [.text(PITextContent(text: "r"))], details: .object(["fd": .object(["state": .int(1)])]), isError: false, timestamp: 4))),
            .thinkingLevelChange(thinkingLevel: "high"),
            .modelChange(provider: "p", modelId: "m"),
            .compaction(ConversationCompaction(summary: "s", firstKeptEntryId: "x", tokensBefore: 10, systemMessage: PISystemMessage(content: .text("sys"), timestamp: 5))),
            .custom(customType: ConversationFileFormat.CustomType.hint, data: .object(["text": .string("hint")])),
            .contextEdit(targetId: "x", replacement: ConversationContextReplacement(content: .text("edited"))),
            .contextEdit(targetId: "y", replacement: nil),
            .label(targetId: "x", label: "L"),
            .sessionInfo(name: "Title"),
        ]
        for (index, body) in bodies.enumerated() {
            let entry = ConversationEntry(id: "e\(index)", parentId: index == 0 ? nil : "e\(index - 1)", timestamp: ts, fd: EntryFD(rev: 7, pts: 6), body: body)
            let line = try ConversationLine(encoding: entry)
            let text = String(decoding: line.raw, as: UTF8.self)
            #expect(!text.contains("\n") && !text.contains("\\/"))
            #expect(try ConversationJSON.parse(line.raw).canonicalData() == line.raw)
            let decoded = try line.entry()
            #expect(decoded == entry, "entry \(index) \(entry.type)")
            #expect(try ConversationLine(encoding: decoded).raw == line.raw)
        }
        let compaction = try ConversationLine(encoding: ConversationEntry(id: "k", parentId: nil, timestamp: ts, body: bodies[6]))
        #expect(compaction.json["systemMessage"]?["role"] == .string("system"))
        #expect(compaction.json["parentId"] == .null)
        #expect(compaction.json["tokensAfter"] == nil)

        var usage = PIUsage()
        usage.input = 3200
        usage.output = 300
        usage.totalTokens = 3500
        let fdSystem = PISystemMessage(
            content: .text("sys snapshot"),
            sections: ["time": .string("2026-12-28")],
            toolsAdded: [.object(["name": .string("web_search")])],
            timestamp: 6,
        )
        let fdCompaction = ConversationCompaction(
            summary: "compacted summary",
            firstKeptEntryId: "x",
            tokensBefore: 120_000,
            tokensAfter: 15_000,
            systemMessage: fdSystem,
            usage: usage,
        )
        let fdEntry = ConversationEntry(
            id: "fc",
            parentId: "e0",
            timestamp: ts,
            body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: try ConversationJSONCoding.encode(fdCompaction)),
        )
        let fdLine = try ConversationLine(encoding: fdEntry)
        #expect(fdLine.type == ConversationFileFormat.EntryType.custom)
        #expect(fdLine.json["customType"] == .string("flowdown.compaction"))
        #expect(fdLine.json["data"]?["tokensAfter"] == .int(15_000))
        #expect(fdLine.json["data"]?["systemMessage"]?["role"] == .string("system"))
        #expect(fdLine.json["data"]?["usage"]?["totalTokens"] == .int(3500))
        let decodedFD = try fdLine.entry()
        #expect(decodedFD.isFlowDownCompaction == true)
        #expect(decodedFD.decodedCompaction == fdCompaction)
    }

    @Test
    func `appending repairs a missing final newline and a new file holds only the header`() throws {
        let header = PISessionHeader(id: "s", timestamp: ConversationTimestamp.string(milliseconds: 0))
        let file = try ConversationFileWriter.newFile(header: header)
        #expect(String(decoding: file, as: UTF8.self) == #"{"cwd":"","id":"s","timestamp":"1970-01-01T00:00:00.000Z","type":"session","version":3}"# + "\n")
        let entry = ConversationEntry(id: "a", parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: 1), body: .sessionInfo(name: "T"))
        let truncated = file.dropLast()
        let appended = try ConversationFileWriter.appending(entry, to: Data(truncated))
        #expect(ConversationFileContents.parse(appended).lines.map(\.id) == ["a"])
        #expect(appended.last == 0x0A)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-append-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(truncated).write(to: url)
        try ConversationFileWriter.append(entry, toFileAt: url)
        #expect(try Data(contentsOf: url) == appended)
    }

    @Test
    func `a write that breaks off half-way leaves the file as it was, and the next one works`() throws {
        struct Full: Error {}
        let header = PISessionHeader(id: "s", timestamp: ConversationTimestamp.string(milliseconds: 0))
        let file = try ConversationFileWriter.newFile(header: header)
        let entry = ConversationEntry(id: "a", parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: 1), body: .sessionInfo(name: "T"))
        let line = try ConversationLine(encoding: entry)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-half-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        // With its last newline, and without it.
        for before in [file, Data(file.dropLast())] {
            try before.write(to: url)
            #expect(throws: Full.self) {
                try ConversationFileWriter.append(line, toFileAt: url) { handle, bytes in
                    try handle.write(contentsOf: bytes.prefix(bytes.count / 2))
                    throw Full()
                }
            }
            #expect(try Data(contentsOf: url) == before)
            try ConversationFileWriter.append(entry, toFileAt: url)
            #expect(try Data(contentsOf: url) == ConversationFileWriter.appending(entry, to: before))
        }
        // A file that cannot be cut back either: the first error is the one told.
        #expect(throws: Full.self) {
            try ConversationFileWriter.append(line, toFileAt: url) { handle, _ in
                try handle.close()
                throw Full()
            }
        }
    }

    @Test
    func `package layout uses UTC date folders, the short id, content hashes and magic-byte types`() throws {
        let path = ConversationPackage.relativePath(conversationId: "A1B2C3D4-E5F6-4711-8899-AABBCCDDEEFF", creationMilliseconds: 1_765_785_867_123)
        #expect(path == "2025-12/2025-12-15/08-04-27-a1b2c3d4.fdconv")
        let root = URL(fileURLWithPath: "/tmp/x/Conversations", isDirectory: true)
        #expect(ConversationPackage.deletedMarkerURL(root: root, conversationId: "ABC").path == "/tmp/x/Deleted/abc")
        #expect(ConversationAttachmentFile.sha256Hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(ConversationAttachmentFile.detectType(LegacyFactory.png).fileExtension == "png")
        #expect(ConversationAttachmentFile.detectType(LegacyFactory.jpeg).mimeType == "image/jpeg")
        #expect(ConversationAttachmentFile.detectType(LegacyFactory.m4a, preferAudio: true).fileExtension == "m4a")
        #expect(ConversationAttachmentFile.detectType(Data("GIF89a....".utf8)).fileExtension == "gif")
        #expect(ConversationAttachmentFile.detectType(Data([0, 0, 0, 0x18] + Array("ftypheic".utf8))).fileExtension == "heic")
        #expect(ConversationAttachmentFile.detectType(Data("RIFF\0\0\0\0WEBPVP8 ".utf8)).fileExtension == "webp")
        #expect(ConversationAttachmentFile.detectType(Data("hello".utf8)) == ConversationAttachmentFile.unknown)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-pkg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = folder.appendingPathComponent(path, isDirectory: true)
        let name = ConversationAttachmentFile.fileName(for: LegacyFactory.png, type: ConversationAttachmentFile.detectType(LegacyFactory.png))
        try ConversationPackage.write(jsonl: Data("x\n".utf8), attachments: [name: LegacyFactory.png], to: package)
        let read = try ConversationPackage.read(package: package)
        #expect(read.jsonl == Data("x\n".utf8) && read.attachments == [name: LegacyFactory.png])
    }

    @Test
    func `writing a package merges into the jsonl already there and refuses another conversation's package`() throws {
        typealias M = ConversationMergeTests
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-pkg-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = folder.appendingPathComponent("2025-12/2025-12-15/00-00-00-mergeses.fdconv", isDirectory: true)
        let first = try M.file([M.message("m1", parent: nil, ms: 1, text: "one"), M.message("m2", parent: "m1", ms: 2, text: "two")])
        let other = try M.file([M.message("m1", parent: nil, ms: 1, text: "one"), M.message("m3", parent: "m1", ms: 3, text: "three")])
        try ConversationPackage.write(jsonl: first, attachments: [:], to: package)
        #expect(try ConversationPackage.read(package: package).jsonl == first, "a new package is written as given")
        // The second write (another device's copy, or a migration rerun) merges instead of overwriting.
        try ConversationPackage.write(jsonl: other, attachments: [:], to: package)
        let merged = try ConversationMerge.merge([first, other]).data
        #expect(try ConversationPackage.read(package: package).jsonl == merged)
        #expect(M.ids(merged) == ["m1", "m2", "m3"])
        try ConversationPackage.write(jsonl: first, attachments: [:], to: package)
        #expect(try ConversationPackage.read(package: package).jsonl == merged, "writing an older copy loses nothing")

        // Another conversation in the same package (same second, same id prefix): refused, nothing written.
        let foreignHeader = #"{"cwd":"","id":"other-session","timestamp":"2025-12-15T00:00:00.000Z","type":"session","version":3}"#
        let foreign = try M.file([M.message("x1", parent: nil, ms: 1, text: "x")], header: foreignHeader)
        let name = ConversationAttachmentFile.fileName(for: LegacyFactory.png, type: ConversationAttachmentFile.detectType(LegacyFactory.png))
        #expect(throws: ConversationPackage.WriteError.sessionMismatch(existing: "merge-session", writing: "other-session")) {
            try ConversationPackage.write(jsonl: foreign, attachments: [name: LegacyFactory.png], to: package)
        }
        let after = try ConversationPackage.read(package: package)
        #expect(after.jsonl == merged && after.attachments.isEmpty)

        // Review item 2: a jsonl on disk whose first line is broken does not block later writes. The bad line is dropped,
        // the file takes the new header, and its entries stay.
        let damagedPackage = folder.appendingPathComponent("2025-12/2025-12-15/00-00-01-mergeses.fdconv", isDirectory: true)
        try FileManager.default.createDirectory(at: damagedPackage, withIntermediateDirectories: true)
        var damaged = Data(#"{"cwd":"","id":"merge-sess"#.utf8)
        damaged.append(0x0A)
        damaged.append(try ConversationLine(encoding: M.message("m0", parent: nil, ms: 0, text: "zero")).raw)
        damaged.append(0x0A)
        try damaged.write(to: ConversationPackage.jsonlURL(package: damagedPackage))
        try ConversationPackage.write(jsonl: first, attachments: [:], to: damagedPackage)
        let repaired = try ConversationPackage.read(package: damagedPackage).jsonl
        #expect(ConversationFileContents.parse(repaired).header?.id == M.sessionId)
        #expect(ConversationFileContents.parse(repaired).skippedLineNumbers.isEmpty)
        #expect(Set(M.ids(repaired)) == ["m0", "m1", "m2"])
        // Writing again changes nothing.
        try ConversationPackage.write(jsonl: first, attachments: [:], to: damagedPackage)
        #expect(try ConversationPackage.read(package: damagedPackage).jsonl == repaired)
    }

    /// The Files extension reads this way.
    @Test
    func `a file read in parts says what it says when it is read at once`() throws {
        let long = String(repeating: "很長 long ", count: 40)
        let entries = [("a", 1), ("b", 9_000_000), ("c", 3)].map { ConversationMergeTests.message($0.0, parent: nil, ms: Int64($0.1), text: long) }
        let whole = try ConversationMergeTests.file(entries)
        let header = Data((ConversationMergeTests.header + "\n").utf8)
        let files: [Data] = [
            whole, whole.dropLast(), whole + Data("{\"broken".utf8), Data("\n\n".utf8) + whole, whole + header + Data("no json\n".utf8) + whole.dropFirst(header.count),
            Data(whole.dropFirst(header.count)), Data("no json\n".utf8) + whole, header, Data(),
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("parts-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        for (index, file) in files.enumerated() {
            try Data(file).write(to: url)
            let expected = ConversationFileContents.parse(Data(file))
            for size in [1, 7, 64, 1000, 1 << 18] {
                var header: ConversationLine?, lines: [ConversationLine] = []
                try ConversationFileContents.readParts(ofFileAt: url, size: size) { part in
                    header = header ?? part.header
                    lines += part.lines
                }
                #expect(header?.raw == expected.header?.raw && lines.map(\.raw) == expected.lines.map(\.raw), "file \(index), \(size) at once")
            }
            let outline = try FilesConversationChange.Outline(ofFileAt: url)
            let times = expected.lines.compactMap(\.timestampMilliseconds) + [expected.header?.timestampMilliseconds].compactMap(\.self)
            #expect(outline.latestMs == times.max() && outline.header?.id == expected.header?.id)
        }
        // The latest line is not the last one.
        try whole.write(to: url)
        let latest = 1_765_756_800_000 + 9_000_000 as Int64
        #expect(try FilesConversationChange.time(ofChangeTo: .init(ofFileAt: url), nowMs: 5) == latest + 1)
    }
}
