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
        // Lone surrogates and escaped slashes from other writers still parse.
        #expect(try ConversationJSON.parse(#"{"u":"\u00e9\/x","n":-1.25e2}"#) == .object(["u": .string("é/x"), "n": .double(-125)]))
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
}
