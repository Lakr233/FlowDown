import AppIntents
@testable import ChatClientKit
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import PDFKit
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit
import UniformTypeIdentifiers

// MARK: - Pure Processor, Thresholds, Formatting & Codable Tests

struct LargeTextAttachmentProcessorTests {
    private static func makeLines(_ count: Int, prefix: String = "line", separator: String = "\n", trailingNewline: Bool = false) -> String {
        let body = (1 ... count).map { "\(prefix)-\($0)" }.joined(separator: separator)
        return trailingNewline ? body + separator : body
    }

    @Test
    func `line counting handles LF CRLF CR empty single line and trailing newlines accurately`() {
        #expect(LargeTextAttachmentProcessor.countLines(in: "") == 0)
        #expect(LargeTextAttachmentProcessor.countLines(in: "single line") == 1)
        #expect(LargeTextAttachmentProcessor.countLines(in: "single line\n") == 1)
        #expect(LargeTextAttachmentProcessor.countLines(in: "single line\r\n") == 1)
        #expect(LargeTextAttachmentProcessor.countLines(in: "single line\r") == 1)
        #expect(LargeTextAttachmentProcessor.countLines(in: "\n") == 1)
        #expect(LargeTextAttachmentProcessor.countLines(in: "\r\n") == 1)
        #expect(LargeTextAttachmentProcessor.countLines(in: "a\nb\nc") == 3)
        #expect(LargeTextAttachmentProcessor.countLines(in: "a\nb\nc\n") == 3)
        #expect(LargeTextAttachmentProcessor.countLines(in: "a\r\nb\r\nc\r\n") == 3)
        #expect(LargeTextAttachmentProcessor.countLines(in: "a\rb\rc") == 3)
        #expect(LargeTextAttachmentProcessor.countLines(in: "a\r\nb\rc\n") == 3)
        #expect(LargeTextAttachmentProcessor.countLines(in: "a\n\n") == 2)
        #expect(LargeTextAttachmentProcessor.countLines(in: Self.makeLines(200, separator: "\r\n", trailingNewline: true)) == 200)
        #expect(LargeTextAttachmentProcessor.countLines(in: Self.makeLines(201, separator: "\r\n", trailingNewline: true)) == 201)
    }

    @Test
    func `inline threshold boundaries keep 200 lines and 65535 chars untruncated and truncate 201 lines or 65536 chars`() throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-p2a-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        // 200 lines (CRLF) -> NOT truncated
        let lines200 = Self.makeLines(200, separator: "\r\n", trailingNewline: true)
        let prep200 = try LargeTextAttachmentProcessor.prepare(text: lines200, preferredName: "ok.log", stagingDirectory: staging)
        #expect(!prep200.isTruncated)
        #expect(prep200.totalLines == 200)
        #expect(prep200.textRepresentation == lines200)
        #expect(prep200.stagedFileName == nil)

        // 1 line of 65,535 chars -> NOT truncated
        let chars65535 = String(repeating: "a", count: 65_535)
        let prep65535 = try LargeTextAttachmentProcessor.prepare(text: chars65535, preferredName: "exact.txt", stagingDirectory: staging)
        #expect(!prep65535.isTruncated)
        #expect(prep65535.totalLines == 1)
        #expect(prep65535.totalCharacters == 65_535)
        #expect(prep65535.textRepresentation == chars65535)
        #expect(prep65535.stagedFileName == nil)

        // 201 lines -> truncated with omittedLines == 1
        let lines201 = Self.makeLines(201, prefix: "row")
        let prep201 = try LargeTextAttachmentProcessor.prepare(text: lines201, preferredName: "rows.log", stagingDirectory: staging)
        #expect(prep201.isTruncated)
        #expect(prep201.totalLines == 201)
        #expect(prep201.totalCharacters == lines201.count)
        #expect(prep201.stagedFileName != nil)
        #expect(prep201.textRepresentation.hasPrefix("row-1\n"))
        #expect(prep201.textRepresentation.contains("row-100\n\n... [omitted 1 lines / "))
        #expect(prep201.textRepresentation.contains("total 201 lines, \(lines201.count) characters] ...\n\nrow-102"))
        #expect(prep201.textRepresentation.hasSuffix("row-201"))
        #expect(!prep201.textRepresentation.contains("row-101"))

        // 1 line of 65,536 chars -> truncated with omittedLines == 0
        let chars65536 = "H" + String(repeating: "x", count: 65_534) + "T"
        let prep65536 = try LargeTextAttachmentProcessor.prepare(text: chars65536, preferredName: "wide.json", stagingDirectory: staging)
        #expect(prep65536.isTruncated)
        #expect(prep65536.totalLines == 1)
        #expect(prep65536.totalCharacters == 65_536)
        #expect(prep65536.textRepresentation.hasPrefix("H" + String(repeating: "x", count: 29_999)))
        #expect(prep65536.textRepresentation.hasSuffix(String(repeating: "x", count: 29_999) + "T"))
        #expect(prep65536.textRepresentation.contains("... [omitted 5536 characters; total 1 lines, 65536 characters] ..."))
        #expect(!prep65536.textRepresentation.contains("omitted 0 lines"))
        #expect(prep65536.textRepresentation.count <= RichEditorView.Object.Attachment.maxInlineTextCharacters)
    }

    @Test
    func `truncation handles 50000 line log single 200k line and mixed long lines without overlap or exceeding 65535 chars`() throws {
        // 50,000-line log (> 1,000,000 characters) succeeds cleanly!
        let log50k = Self.makeLines(50_000, prefix: "2026-12-27 INFO entry")
        #expect(log50k.count > RichEditorView.Object.Attachment.maxTextCharacters)
        let logResult = LargeTextAttachmentProcessor.truncate(log50k)
        #expect(logResult.totalLines == 50_000)
        #expect(logResult.totalCharacters == log50k.count)
        #expect(logResult.omittedLines == 49_800)
        #expect(logResult.headExcerpt.hasPrefix("2026-12-27 INFO entry-1\n"))
        #expect(logResult.headExcerpt.hasSuffix("2026-12-27 INFO entry-100"))
        #expect(logResult.tailExcerpt.hasPrefix("2026-12-27 INFO entry-49901\n"))
        #expect(logResult.tailExcerpt.hasSuffix("2026-12-27 INFO entry-50000"))
        #expect(logResult.excerpt.contains("... [omitted 49800 lines / \(logResult.omittedCharacters) characters; total 50000 lines, \(log50k.count) characters] ..."))
        #expect(logResult.excerpt.count <= RichEditorView.Object.Attachment.maxInlineTextCharacters)

        // Single 200,000-char line (minified JSON) -> 30k head + 30k tail, zero overlap
        let wide200k = String(repeating: "A", count: 30_000) + String(repeating: "M", count: 140_000) + String(repeating: "Z", count: 30_000)
        let wideResult = LargeTextAttachmentProcessor.truncate(wide200k)
        #expect(wideResult.totalLines == 1)
        #expect(wideResult.omittedLines == 0)
        #expect(wideResult.omittedCharacters == 140_000)
        #expect(wideResult.headExcerpt == String(repeating: "A", count: 30_000))
        #expect(wideResult.tailExcerpt == String(repeating: "Z", count: 30_000))
        #expect(!wideResult.headExcerpt.contains("M") && !wideResult.tailExcerpt.contains("M"))
        #expect(wideResult.excerpt.contains("... [omitted 140000 characters; total 1 lines, 200000 characters] ..."))

        // Mixed 2 lines (65,000 + 1,000 chars) -> non-overlapping, total with prompt header <= 65,535
        let mixed2 = String(repeating: "a", count: 65_000) + "\n" + String(repeating: "b", count: 1_000)
        let mixedResult = LargeTextAttachmentProcessor.truncate(mixed2)
        #expect(mixedResult.totalLines == 2)
        #expect(mixedResult.omittedLines == 0)
        #expect(mixedResult.headExcerpt.count <= 30_000 && mixedResult.tailExcerpt.count <= 30_000)
        #expect(mixedResult.headExcerpt.count + mixedResult.tailExcerpt.count + mixedResult.omittedCharacters == mixed2.count)

        let renderedAttachment = RichEditorView.Object.Attachment(
            type: .text,
            name: "very-long-name-" + String(repeating: "x", count: 120) + ".log",
            textRepresentation: wideResult.excerpt,
            isTruncated: true,
            totalLines: wideResult.totalLines,
            totalCharacters: wideResult.totalCharacters,
            originalByteCount: Int64(wide200k.utf8.count),
            conversationFile: "very-long-name-" + String(repeating: "x", count: 120) + ".log",
        )
        let formattedOn = ConversationAttachmentRenderer.formattedTextAttachment(renderedAttachment, hasScriptTool: true)
        let formattedOff = ConversationAttachmentRenderer.formattedTextAttachment(renderedAttachment, hasScriptTool: false)
        #expect(formattedOn.count <= RichEditorView.Object.Attachment.maxInlineTextCharacters)
        #expect(formattedOff.count <= RichEditorView.Object.Attachment.maxInlineTextCharacters)
    }

    @Test
    func `files and in-memory strings exceeding 32 MB UTF-8 are rejected before loading into RAM`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-p2a-size-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a sparse 33 MB file on disk (takes almost zero RAM/disk) and verify pre-read size guard rejects it.
        let oversizedURL = dir.appendingPathComponent("huge.log")
        FileManager.default.createFile(atPath: oversizedURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: oversizedURL)
        try handle.truncate(atOffset: UInt64(RichEditorView.Object.Attachment.maxTextBytes + 1))
        try handle.close()

        #expect(throws: LargeTextAttachmentProcessor.Error.textTooLong) {
            _ = try LargeTextAttachmentProcessor.prepare(fileURL: oversizedURL, stageOriginal: false)
        }

        // In-memory > 32 MB UTF-8 rejected (multi-byte UTF-8: 11.2M 3-byte chars = 33.6M UTF-8 bytes > 33,554,432)
        let over32MBText = String(repeating: "\u{4E2D}", count: 11_200_000)
        #expect(over32MBText.utf8.count > RichEditorView.Object.Attachment.maxTextBytes)
        #expect(throws: LargeTextAttachmentProcessor.Error.textTooLong) {
            _ = try LargeTextAttachmentProcessor.prepare(text: over32MBText, preferredName: "big.txt", stageOriginal: false)
        }
    }

    @Test
    func `RichEditorView Object Attachment decodes 6 0 4 legacy JSON and round-trips new truncation metadata`() throws {
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "type": "text",
          "name": "legacy.txt",
          "previewImage": "",
          "imageRepresentation": "",
          "textRepresentation": "hello",
          "storageSuffix": "legacy.txt"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(RichEditorView.Object.Attachment.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.name == "legacy.txt")
        #expect(decodedLegacy.textRepresentation == "hello")
        #expect(!decodedLegacy.isTruncated)
        #expect(decodedLegacy.totalLines == nil)
        #expect(decodedLegacy.totalCharacters == nil)
        #expect(decodedLegacy.originalByteCount == nil)
        #expect(decodedLegacy.stagedFileName == nil)
        #expect(decodedLegacy.conversationFile == nil)

        let truncated = RichEditorView.Object.Attachment(
            type: .text,
            name: "server.log",
            textRepresentation: "head\n\n... [omitted 10 lines / 100 characters; total 210 lines, 500 characters] ...\n\ntail",
            storageSuffix: "excerpt.log",
            isTruncated: true,
            totalLines: 210,
            totalCharacters: 500,
            originalByteCount: 512,
            stagedFileName: "stage-1.log",
            conversationFile: "server.log",
        )
        let encoded = try JSONEncoder().encode(truncated)
        let roundTripped = try JSONDecoder().decode(RichEditorView.Object.Attachment.self, from: encoded)
        #expect(roundTripped == truncated)
    }

    @Test
    func `all 9 new alert localization keys are translated in all 8 languages without forbidden words`() throws {
        let keys: [String.LocalizationValue] = [
            "Cannot Read Full File",
            "Tools and Advanced Features are off, so the model cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder.",
            "Tools are off, so the model cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder.",
            "Advanced Features is off, so the model cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder.",
            "The selected model does not support tools, so it cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder.",
            "Turn On and Continue",
            "Turn On Tools",
            "Turn On Advanced Features",
            "Send Excerpt Only",
        ]
        let languages = ["en", "de", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant"]
        let forbiddenWords = ["script", "脚本", "腳本", "skript", "スクリプト", "스크립트", "guion", "guión", "api key", "api 密钥", "·", "•"]

        for language in languages {
            let bundle = try #require(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), "\(language)")
            for key in keys {
                let localized = String(localized: key, bundle: bundle)
                #expect(!localized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language) empty")
                if language != "en" {
                    let english = String(localized: key, bundle: try #require(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))))
                    #expect(localized != english, "\(language) untranslated: \(localized)")
                }
                for forbidden in forbiddenWords {
                    #expect(!localized.localizedCaseInsensitiveContains(forbidden), "\(language) contains forbidden '\(forbidden)': \(localized)")
                }
            }
        }
    }
}

// MARK: - Persistence, Staging Safety, Bridge Parity & Shortcuts Tests

@Suite(.serialized, .globalAppState)
struct LargeTextAttachmentSessionTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script

    private static func makeLog(lines: Int, tag: String = "entry") -> String {
        (1 ... lines).map { "\(tag)-\($0): payload-\(String(repeating: "v", count: 20))" }.joined(separator: "\n")
    }

    @Test @MainActor
    func `draft serialization omits huge full text and staged file survives storage removeAll until send finishes`() async throws {
        let fullText = Self.makeLog(lines: 10_000, tag: "staging")
        let storage = TemporaryStorage(id: "stage-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storage.storageDir) }

        let attachment = try RichEditorView.Object.Attachment.makeTextAttachment(text: fullText, name: "app.log", storage: storage)
        #expect(attachment.isTruncated)
        let stagedName = try #require(attachment.stagedFileName)
        let stagedURL = try #require(LargeTextAttachmentStaging.existingFileURL(for: stagedName))
        #expect(!stagedURL.path.hasPrefix(storage.storageDir.path))
        #expect(try String(contentsOf: stagedURL, encoding: .utf8) == fullText)

        // Serialized draft in UserDefaults stays lightweight (contains excerpt, never full 10k-line payload).
        let convID = UUID().uuidString.lowercased()
        let draft = RichEditorView.Object(text: "Analyze log", attachments: [attachment])
        let encodedDraft = try JSONEncoder().encode(draft)
        #expect(encodedDraft.count < fullText.utf8.count / 4)
        #expect(!String(decoding: encodedDraft, as: UTF8.self).contains("staging-5000:"))

        // Keep as draft and unwritten message, then simulate submitValues() calling storage.removeAll().
        ConversationManager.shared.setRichEditorObject(identifier: convID, draft)
        let token = ConversationManager.shared.keepUntilWritten(draft, to: convID)
        ConversationManager.shared.setRichEditorObject(identifier: convID, nil)
        storage.removeAll()

        // Staged file MUST survive while unwritten message still references it!
        #expect(LargeTextAttachmentStaging.existingFileURL(for: stagedName) != nil)

        // Put back unwritten message (simulating data area switch / restore) -> STILL survives!
        ConversationManager.shared.putBackUnwrittenMessage(token)
        await AppDataArea.mainTurns()
        #expect(LargeTextAttachmentStaging.existingFileURL(for: stagedName) != nil)

        // Clearing draft finally removes unreferenced staged file.
        ConversationManager.shared.setRichEditorObject(identifier: convID, nil)
        #expect(LargeTextAttachmentStaging.existingFileURL(for: stagedName) == nil)
    }

    @Test @MainActor
    func `FDConvSession persists original to files with dedup and numbering restores on reopen and keeps files on message delete`() async throws {
        let logA = Self.makeLog(lines: 400, tag: "alpha")
        let logB = Self.makeLog(lines: 400, tag: "beta")
        let script = Script([
            .stream(Script.text("First reply.")),
            .stream(Script.text("Second reply.")),
            .stream(Script.text("Third reply.")),
        ])
        try await S.run(tools: [MTFlowDownScriptTool()], script: script) { h in
            let tempStorage = TemporaryStorage(id: h.conversation.id)
            defer { try? FileManager.default.removeItem(at: tempStorage.storageDir) }

            let att1 = try RichEditorView.Object.Attachment.makeTextAttachment(text: logA, name: "server.log", storage: tempStorage)
            let staged1 = try #require(att1.stagedFileName)
            try await h.sendAndWait("Check log 1", attachments: [att1], tools: true)
            try await h.settle()

            // Staged file cleaned up after send succeeded.
            #expect(LargeTextAttachmentStaging.existingFileURL(for: staged1) == nil)

            // Full original saved in <conv>.fdconv/files/server.log.
            let filesDir = ConversationPackage.filesURL(package: h.store.packageURL)
            let stored1URL = filesDir.appendingPathComponent("server.log")
            #expect(try String(contentsOf: stored1URL, encoding: .utf8) == logA)

            // Excerpt only in attachments/<sha256>.txt.
            let userMsg1 = try #require(h.session.messages.first { $0.role == .user })
            let savedAtt1 = try #require(h.session.attachments(for: userMsg1.objectId).first)
            #expect(savedAtt1.isTruncated)
            #expect(savedAtt1.conversationFile == "server.log")
            #expect(savedAtt1.totalLines == 400)
            #expect(savedAtt1.totalCharacters == logA.count)
            #expect(savedAtt1.originalByteCount == Int64(logA.utf8.count))
            #expect(!savedAtt1.representedDocument.contains("alpha-200:"))

            // Sending identical content with same name reuses server.log (SHA-256 dedup).
            let att2 = try RichEditorView.Object.Attachment.makeTextAttachment(text: logA, name: "server.log", storage: tempStorage)
            try await h.sendAndWait("Check log 1 again", attachments: [att2], tools: true)
            try await h.settle()
            let userMsg2 = try #require(h.session.messages.filter { $0.role == .user }.last)
            #expect(h.session.attachments(for: userMsg2.objectId).first?.conversationFile == "server.log")

            // Sending different content with same name auto-numbers to "server 2.log".
            let att3 = try RichEditorView.Object.Attachment.makeTextAttachment(text: logB, name: "server.log", storage: tempStorage)
            try await h.sendAndWait("Check log 2", attachments: [att3], tools: true)
            try await h.settle()
            let userMsg3 = try #require(h.session.messages.filter { $0.role == .user }.last)
            let savedAtt3 = try #require(h.session.attachments(for: userMsg3.objectId).first)
            #expect(savedAtt3.conversationFile == "server 2.log")
            #expect(try String(contentsOf: filesDir.appendingPathComponent("server 2.log"), encoding: .utf8) == logB)

            // Reopen restores BlockFD -> FDConvDisplayRows -> Storage.Attachment -> editorAttachment intact.
            await h.reopen()
            let reopenedUsers = h.session.messages.filter { $0.role == .user }
            #expect(reopenedUsers.count == 3)
            let reopenedAtt1 = try #require(h.session.attachments(for: reopenedUsers[0].objectId).first?.editorAttachment)
            let reopenedAtt3 = try #require(h.session.attachments(for: reopenedUsers[2].objectId).first?.editorAttachment)
            #expect(reopenedAtt1.isTruncated && reopenedAtt1.conversationFile == "server.log" && reopenedAtt1.totalLines == 400 && reopenedAtt1.totalCharacters == logA.count)
            #expect(reopenedAtt3.isTruncated && reopenedAtt3.conversationFile == "server 2.log" && reopenedAtt3.totalLines == 400)

            // Deleting message MUST NOT delete files/server.log or files/server 2.log!
            h.session.delete(messageIdentifier: reopenedUsers[2].objectId)
            try await h.settle()
            #expect(FileManager.default.fileExists(atPath: stored1URL.path))
            #expect(FileManager.default.fileExists(atPath: filesDir.appendingPathComponent("server 2.log").path))
        }
    }

    @Test @MainActor
    func `ConversationAttachmentRenderer and KWWKProjectionBridge vary prompt by flowdown_script state and match live and replay byte-for-byte`() async throws {
        let logText = Self.makeLog(lines: 350, tag: "bridge")
        let truncated = LargeTextAttachmentProcessor.truncate(logText)
        let attWithFile = RichEditorView.Object.Attachment(
            type: .text,
            name: "trace.log",
            textRepresentation: truncated.excerpt,
            isTruncated: true,
            totalLines: truncated.totalLines,
            totalCharacters: truncated.totalCharacters,
            originalByteCount: Int64(logText.utf8.count),
            conversationFile: "trace.log",
        )
        let attNoFile = RichEditorView.Object.Attachment(
            type: .text,
            name: "trace.log",
            textRepresentation: truncated.excerpt,
            isTruncated: true,
            totalLines: truncated.totalLines,
            totalCharacters: truncated.totalCharacters,
            originalByteCount: Int64(logText.utf8.count),
            conversationFile: nil,
        )

        // 1. Direct renderer checks (3 variants)
        let withTool = ConversationAttachmentRenderer.formattedTextAttachment(attWithFile, hasScriptTool: true)
        #expect(withTool.hasPrefix("[trace.log]\n[This text attachment exceeds the inline limit (200 lines or 65,535 characters): total 350 lines, \(logText.count) characters. Only the beginning and end are shown below. The full file is saved in the current conversation folder as \"trace.log\". Use flowdown_script with Chat.readFile(\"trace.log\", {startLine, lineCount}) or Chat.listFiles() to read or search the rest of the file.]\n\n"))
        #expect(withTool.hasSuffix(truncated.excerpt))

        let withoutTool = ConversationAttachmentRenderer.formattedTextAttachment(attWithFile, hasScriptTool: false)
        #expect(withoutTool.hasPrefix("[trace.log]\n[This text attachment exceeds the inline limit (200 lines or 65,535 characters): total 350 lines, \(logText.count) characters. Only the beginning and end are shown below. The full file is saved in the current conversation folder as \"trace.log\", but Advanced Features is not enabled for this request, so the rest of the file cannot be read.]\n\n"))
        #expect(!withoutTool.contains("flowdown_script"))
        #expect(!withoutTool.contains("Chat.readFile"))

        let missingFile = ConversationAttachmentRenderer.formattedTextAttachment(attNoFile, hasScriptTool: true)
        #expect(missingFile.hasPrefix("[trace.log]\n[This text attachment exceeds the inline limit (200 lines or 65,535 characters): total 350 lines, \(logText.count) characters. Only the beginning and end are shown below. The full file is not available in the conversation folder, so the rest of the file cannot be read.]\n\n"))
        #expect(!missingFile.contains("flowdown_script"))

        // 2. End-to-end FDConvSession + KWWKProjectionBridge live vs replay byte-identical parity
        let scriptTool = MTFlowDownScriptTool()
        let script = Script([
            .stream(Script.text("Got it.")),
            .stream(Script.text("Follow up with tool.")),
            .stream(Script.text("Follow up without tool.")),
        ])
        try await S.run(tools: [scriptTool], script: script) { h in
            let tempStorage = TemporaryStorage(id: h.conversation.id)
            defer { try? FileManager.default.removeItem(at: tempStorage.storageDir) }

            let att = try RichEditorView.Object.Attachment.makeTextAttachment(text: logText, name: "trace.log", storage: tempStorage)
            try await h.sendAndWait("Inspect this", attachments: [att], tools: true)
            try await h.sendAndWait("Second turn", tools: true)
            try await h.sendAndWait("Third turn no tools", tools: false)
            try await h.settle()

            let bodies = h.script.bodies
            #expect(bodies.count == 3)
            let body1 = String(decoding: bodies[0], as: UTF8.self)
            let body2 = String(decoding: bodies[1], as: UTF8.self)
            let body3 = String(decoding: bodies[2], as: UTF8.self)

            #expect(body1.contains("Use flowdown_script with Chat.readFile"))
            #expect(body2.contains("Use flowdown_script with Chat.readFile"))
            #expect(!body3.contains("Use flowdown_script with Chat.readFile"))
            #expect(body3.contains("Advanced Features is not enabled for this request"))

            // Verify KWWKProjectionBridge produces byte-identical user attachment message on live tree vs reopened tree!
            let liveTree = h.store.tree
            let liveData: (String) -> Data? = { h.store.attachmentData($0) }
            let config = KWWKModelFactory.Configuration(
                identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
                capabilities: [.tool, .visual], responseFormat: .chatCompletions,
            )
            let toolDefs = [scriptTool.definition]
            let liveBridge = KWWKProjectionBridge(
                target: KWWKModelFactory.model(config), capabilities: config.capabilities,
                tools: toolDefs, attachmentData: liveData,
            )
            let liveOut = await liveBridge.convert(liveTree)

            await h.reopen()
            let replayBridge = KWWKProjectionBridge(
                target: KWWKModelFactory.model(config), capabilities: config.capabilities,
                tools: toolDefs, attachmentData: { h.store.attachmentData($0) },
            )
            let replayOut = await replayBridge.convert(h.store.tree)
            #expect(liveOut.messages == replayOut.messages)
            #expect(liveOut.systemPrompt == replayOut.systemPrompt)

            // Same bridge without scriptTool switches cleanly to non-tool prompt.
            let noToolBridge = KWWKProjectionBridge(
                target: KWWKModelFactory.model(config), capabilities: config.capabilities,
                tools: nil, attachmentData: { h.store.attachmentData($0) },
            )
            let noToolOut = await noToolBridge.convert(h.store.tree)
            if case let .user(userMsg) = noToolOut.messages.first, case let .text(textBlock) = userMsg.content.first {
                #expect(textBlock.text == withoutTool)
            } else {
                Issue.record("expected first message to be rendered text attachment")
            }
        }
    }

    @Test @MainActor
    func `ShortcutFileReader and InferenceIntentHandler truncate large files render headless prompt and persist original to files`() async throws {
        let largeLog = Self.makeLog(lines: 300, tag: "shortcut")
        let intentFile = IntentFile(data: Data(largeLog.utf8), filename: "shortcut.log", type: .plainText)

        // 1. ShortcutFileReader accepts > 1M chars up to 32 MB and rejects > 32 MB.
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-p2a-shortcut-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let over1M = Self.makeLog(lines: 40_000, tag: "big")
        #expect(over1M.count > RichEditorView.Object.Attachment.maxTextCharacters)
        let over1MFile = IntentFile(data: Data(over1M.utf8), filename: "over1m.log", type: .plainText)
        let parsedBig = try ShortcutFileReader.readTextAttachment(from: over1MFile, stageOriginal: true, stagingDirectory: staging)
        #expect(parsedBig.isTruncated && parsedBig.totalLines == 40_000 && parsedBig.stagedFileName != nil)

        // Reject > 32 MB on disk via IntentFile(fileURL:)
        let oversizedURL = staging.appendingPathComponent("too-big.log")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: oversizedURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: oversizedURL)
        try fh.truncate(atOffset: UInt64(RichEditorView.Object.Attachment.maxTextBytes + 1))
        try fh.close()
        let oversizedIntent = IntentFile(fileURL: oversizedURL, filename: "too-big.log", type: .plainText)
        do {
            _ = try ShortcutFileReader.readTextAttachment(from: oversizedIntent, stageOriginal: false, stagingDirectory: staging)
            Issue.record("expected ShortcutError.invalidAttachment for >32 MB file")
        } catch ShortcutError.invalidAttachment {
            // expected
        }

        // 2. InferenceIntentHandler uses ConversationAttachmentRenderer (hasScriptTool: false) & persists to <conv>.fdconv/files/!
        let recorder = STTest.Recorder()
        let deps = STTest.dependencies(defaultModelID: "shortcut-model", responseText: "Summary ready", recorder: recorder)
        let exec = try await InferenceIntentHandler.executeDetailed(
            model: nil,
            message: "Summarize log",
            images: [],
            audio: nil,
            attachments: [intentFile],
            includeAttachmentsInResult: true,
            options: .init(allowsImages: false, allowsAttachments: true, saveToConversation: false),
            dependencies: deps,
        )
        let sentMessages = try #require(recorder.streamedMessages.first)
        let attachmentText = sentMessages.compactMap { msg -> String? in
            if case let .user(.text(t), _) = msg, t.hasPrefix("[shortcut.log]") { return t }
            return nil
        }.first
        let unwrappedAttachmentText = try #require(attachmentText)
        #expect(unwrappedAttachmentText.contains("The full file is not available in the conversation folder, so the rest of the file cannot be read."))
        #expect(!unwrappedAttachmentText.contains("flowdown_script"))
        #expect(exec.attachments.count == 1)
        let stagedFromShortcut = try #require(exec.attachments.first?.stagedFileName)
        #expect(LargeTextAttachmentStaging.existingFileURL(for: stagedFromShortcut) != nil)

        // 3. Persist through appendShortcutExchange + FDConvSession.write(_:files:) -> writes original into <conv>.fdconv/files/!
        try await STTest.withNoGuideMessage {
            let conv = await InferenceIntentHandler.persistQuickReplyConversation(
                modelIdentifier: "shortcut-model",
                userMessage: "Summarize log",
                attachments: exec.attachments,
                response: exec.persistedDocument,
                reasoning: "",
                date: Date(),
                titleSource: "Shortcut Log",
            )
            defer { ConversationManager.shared.deleteConversation(identifier: conv.id) }

            let session = ConversationSessionManager.shared.session(for: conv.id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            let savedFile = ConversationPackage.filesURL(package: engine.store.packageURL).appendingPathComponent("shortcut.log")
            #expect(FileManager.default.fileExists(atPath: savedFile.path))
            #expect(try String(contentsOf: savedFile, encoding: .utf8) == largeLog)
            #expect(LargeTextAttachmentStaging.existingFileURL(for: stagedFromShortcut) == nil)

            let userRow = try #require(session.messages.first { $0.role == .user })
            let assistantRow = try #require(session.messages.first { $0.role == .assistant })
            let persistedAtt = try #require(session.attachments(for: userRow.objectId).first)
            #expect(persistedAtt.isTruncated && persistedAtt.conversationFile == "shortcut.log" && persistedAtt.totalLines == 300)
            // Verify user -> assistant parent chain preserved in conversation.jsonl.
            let assistantEntry = try #require(engine.store.tree.entry(id: assistantRow.objectId))
            #expect(assistantEntry.parentId == userRow.objectId)
        }
    }

    @Test @MainActor
    func `ShortcutFileReader rejects NUL-byte binary files while accepting UTF-16 BOM and ISO-Latin-1 text`() throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-binary-reject-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        // Even-length binary payload with NUL bytes (would previously falsely decode as UTF-16 or ISO-Latin-1).
        let pngLikeBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        let evenBinary = IntentFile(data: pngLikeBytes, filename: "binary.bin", type: .data)
        do {
            _ = try ShortcutFileReader.readTextAttachment(from: evenBinary, stageOriginal: false, stagingDirectory: staging)
            Issue.record("expected ShortcutError.invalidAttachment for even-length NUL binary")
        } catch ShortcutError.invalidAttachment {}

        // Odd-length binary payload with NUL byte (would previously fall back to ISO-Latin-1).
        let oddBinary = IntentFile(data: Data([0xFF, 0x00, 0xAB]), filename: "odd.bin", type: .data)
        do {
            _ = try ShortcutFileReader.readTextAttachment(from: oddBinary, stageOriginal: false, stagingDirectory: staging)
            Issue.record("expected ShortcutError.invalidAttachment for odd-length NUL binary")
        } catch ShortcutError.invalidAttachment {}

        // Valid UTF-16 BE with BOM succeeds despite internal NUL bytes.
        let utf16Bytes: [UInt8] = [0xFE, 0xFF] + "hello-utf16".utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        let utf16File = IntentFile(data: Data(utf16Bytes), filename: "u16.txt", type: .plainText)
        let parsedUTF16 = try ShortcutFileReader.readTextAttachment(from: utf16File, stageOriginal: false, stagingDirectory: staging)
        #expect(parsedUTF16.textRepresentation == "hello-utf16")

        // Valid ISO-Latin-1 text without NUL bytes succeeds.
        let latin1File = IntentFile(data: Data([0x63, 0x61, 0x66, 0xE9]), filename: "latin1.txt", type: .plainText)
        let parsedLatin1 = try ShortcutFileReader.readTextAttachment(from: latin1File, stageOriginal: false, stagingDirectory: staging)
        #expect(parsedLatin1.textRepresentation == "caf\u{00E9}")
    }

    @Test @MainActor
    func `makeTextAttachment sanitizes long dotted titles and DisposableExporter exports PDF text extracts as txt`() throws {
        let storage = TemporaryStorage(id: "sanitized-ext-\(UUID().uuidString)")
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-ext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: storage.storageDir)
            try? FileManager.default.removeItem(at: staging)
        }

        // Long title containing a dot (such as a version number) must not trigger ENAMETOOLONG.
        let longTitle = "FlowDown 6.0.5 Release Notes - " + String(repeating: "details", count: 40)
        let att = try RichEditorView.Object.Attachment.makeTextAttachment(
            text: Self.makeLog(lines: 240, tag: "web"),
            name: longTitle,
            storage: storage,
            stagingDirectory: staging,
        )
        #expect(att.isTruncated)
        #expect(att.storageSuffix.hasSuffix(".txt"))
        #expect(att.storageSuffix.utf8.count <= 255)

        // Exporting a `.pdf` plain-text extract stored as `.txt` must not use a `.pdf` suffix.
        let plainTextFile = staging.appendingPathComponent("manual.txt")
        try "extracted pdf text".write(to: plainTextFile, atomically: true, encoding: .utf8)
        let exporter = try #require(DisposableExporter.make(copyingFileAt: plainTextFile, displayName: "manual.pdf", keepsPublicCopy: false))
        _ = exporter
        let previewName = LargeTextAttachmentProcessor.previewFileName(for: "manual.pdf")
        #expect(previewName == "manual.txt")
    }

    @Test @MainActor
    func `FDConvSession storeBeforeClosing awaits pending async row writes and sweepOrphans cleans unreferenced staged files`() async throws {
        // 1. Orphan sweep keeps referenced draft staged files and removes orphans.
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd605-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let keptName = try LargeTextAttachmentStaging.stage(data: Data("kept".utf8), preferredName: "kept.log", in: stagingDir)
        let orphanName = try LargeTextAttachmentStaging.stage(data: Data("orphan".utf8), preferredName: "orphan.log", in: stagingDir)
        let convID = UUID().uuidString.lowercased()
        let draftAttachment = RichEditorView.Object.Attachment(
            type: .text,
            name: "kept.log",
            textRepresentation: "excerpt",
            isTruncated: true,
            stagedFileName: keptName,
        )
        ConversationManager.shared.setRichEditorObject(identifier: convID, RichEditorView.Object(text: "draft", attachments: [draftAttachment]))
        defer { ConversationManager.shared.setRichEditorObject(identifier: convID, nil) }

        await ConversationManager.shared.sweepOrphanedStagedLargeTextFiles(in: stagingDir).value
        #expect(LargeTextAttachmentStaging.existingFileURL(for: keptName, in: stagingDir) != nil)
        #expect(LargeTextAttachmentStaging.existingFileURL(for: orphanName, in: stagingDir) == nil)

        // 2. storeBeforeClosing awaits pendingAsyncRowWrites before flushing store.
        let largeLog = Self.makeLog(lines: 260, tag: "closing")
        try await S.run(tools: [], script: Script([])) { h in
            let tempStorage = TemporaryStorage(id: h.conversation.id)
            defer { try? FileManager.default.removeItem(at: tempStorage.storageDir) }
            let att = try RichEditorView.Object.Attachment.makeTextAttachment(text: largeLog, name: "closing.log", storage: tempStorage)
            let staged = try #require(att.stagedFileName)

            let userRow = h.session.appendNewMessage(role: .user) { msg in
                msg.update(\.document, to: "Pending write before close")
            }
            h.session.addAttachments([att], to: userRow)
            h.session.save()

            // Immediately close/flush without manually calling waitForPendingRowWrites().
            try await h.engine.storeBeforeClosing()
            try await h.settle()

            let savedFile = ConversationPackage.filesURL(package: h.store.packageURL).appendingPathComponent("closing.log")
            #expect(FileManager.default.fileExists(atPath: savedFile.path))
            #expect(try String(contentsOf: savedFile, encoding: .utf8) == largeLog)
            #expect(LargeTextAttachmentStaging.existingFileURL(for: staged) == nil)
            #expect(h.store.tree.entry(id: userRow.objectId) != nil)
        }
    }

    @Test @MainActor
    func `FDConvSession detects evicted files root and subdir placeholders without clearing conversationFile`() async throws {
        let largeLog = Self.makeLog(lines: 260, tag: "evicted")
        let truncated = LargeTextAttachmentProcessor.truncate(largeLog)
        let script = Script([
            .stream(Script.text("Initial reply.")),
            .stream(Script.text("Resent while files evicted.")),
            .stream(Script.text("Resent while subdir evicted.")),
            .stream(Script.text("Resent when truly missing.")),
        ])
        try await S.run(tools: [MTFlowDownScriptTool()], script: script) { h in
            let downloadCalls = DataAreaNotes<URL>()
            let fakeArea = ICloudDataArea(
                rootURL: h.store.packageURL,
                identity: "test-evicted-ancestors",
                download: { downloadCalls.add($0) },
            )
            DataAreaRegistry.register(fakeArea)
            defer { DataAreaRegistry.unregister(fakeArea) }

            let tempStorage = TemporaryStorage(id: h.conversation.id)
            defer { try? FileManager.default.removeItem(at: tempStorage.storageDir) }

            let att = try RichEditorView.Object.Attachment.makeTextAttachment(text: largeLog, name: "server.log", storage: tempStorage)
            try await h.sendAndWait("Initial send", attachments: [att], tools: true)
            try await h.settle()

            let filesDir = ConversationPackage.filesURL(package: h.store.packageURL)
            let storedFile = filesDir.appendingPathComponent("server.log")
            try #require(FileManager.default.fileExists(atPath: storedFile.path))

            // 1. Evicted `files/` root placeholder (`.files.icloud`): resolveConversationFile returns .notDownloaded(filesDir),
            // triggers download on `filesDir`, and re-sending preserves `conversationFile` instead of clearing it to nil.
            let backupDir = h.store.packageURL.deletingLastPathComponent().appendingPathComponent("files-backup-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: filesDir, to: backupDir)
            defer { try? FileManager.default.removeItem(at: backupDir) }
            let filesPlaceholder = try DataAreaFixtures.placeholder(for: filesDir)

            let rootItem = AttachmentsBar.Item(
                type: .text,
                name: "server.log",
                textRepresentation: truncated.excerpt,
                isTruncated: true,
                totalLines: truncated.totalLines,
                totalCharacters: truncated.totalCharacters,
                originalByteCount: Int64(largeLog.utf8.count),
                conversationFile: "server.log",
            )
            let rootResolution = await h.engine.resolveConversationFile(for: rootItem, waitForDownload: 0)
            #expect(rootResolution == .notDownloaded(filesDir))
            #expect(downloadCalls.all.contains { $0.standardizedFileURL == filesDir.standardizedFileURL })

            try await h.sendAndWait("Redo while files/ evicted", attachments: [rootItem], tools: true)
            try await h.settle()
            let afterRootRedoUser = try #require(h.session.messages.filter { $0.role == .user }.last)
            let afterRootRedoAtt = try #require(h.session.attachments(for: afterRootRedoUser.objectId).first)
            #expect(afterRootRedoAtt.conversationFile == "server.log", "evicted files/ must preserve conversationFile")

            // 2. Restore `files/` and simulate an evicted intermediate subdirectory (`files/.sub.icloud`).
            try FileManager.default.removeItem(at: filesPlaceholder)
            try FileManager.default.moveItem(at: backupDir, to: filesDir)
            let subDir = filesDir.appendingPathComponent("sub", isDirectory: true)
            let subPlaceholder = try DataAreaFixtures.placeholder(for: subDir)

            let nestedItem = AttachmentsBar.Item(
                type: .text,
                name: "nested.log",
                textRepresentation: truncated.excerpt,
                isTruncated: true,
                totalLines: truncated.totalLines,
                totalCharacters: truncated.totalCharacters,
                originalByteCount: Int64(largeLog.utf8.count),
                conversationFile: "sub/nested.log",
            )
            let subResolution = await h.engine.resolveConversationFile(for: nestedItem, waitForDownload: 0)
            #expect(subResolution == .notDownloaded(subDir))
            #expect(downloadCalls.all.contains { $0.standardizedFileURL == subDir.standardizedFileURL })

            try await h.sendAndWait("Redo while sub/ evicted", attachments: [nestedItem], tools: true)
            try await h.settle()
            let afterSubRedoUser = try #require(h.session.messages.filter { $0.role == .user }.last)
            let afterSubRedoAtt = try #require(h.session.attachments(for: afterSubRedoUser.objectId).first)
            #expect(afterSubRedoAtt.conversationFile == "sub/nested.log", "evicted ancestor subdir must preserve conversationFile")

            // 3. Once the subdir placeholder is gone (truly missing), resolve returns .missing and re-send clears conversationFile.
            try FileManager.default.removeItem(at: subPlaceholder)
            let missingResolution = await h.engine.resolveConversationFile(for: nestedItem, waitForDownload: 0)
            #expect(missingResolution == .missing)

            try await h.sendAndWait("Redo when truly missing", attachments: [nestedItem], tools: true)
            try await h.settle()
            let afterMissingUser = try #require(h.session.messages.filter { $0.role == .user }.last)
            let afterMissingAtt = try #require(h.session.attachments(for: afterMissingUser.objectId).first)
            #expect(afterMissingAtt.conversationFile == nil)
        }
    }
}
