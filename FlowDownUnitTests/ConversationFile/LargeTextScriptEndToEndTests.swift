@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Closed-loop end-to-end tests spanning Phase 2A (large text truncation + staging), Phase 1
/// (`<conv>.fdconv/files/` persistence), and Phase 2B (`flowdown_script` `Chat.listFiles` / `Chat.readFile`),
/// plus regression coverage for non-tool models with stale `options[.tools] = .bool(true)`.
@Suite(.serialized, .globalAppState)
struct LargeTextScriptEndToEndTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Call = FDConvSessionTests.Call

    @Test @MainActor
    func `end-to-end closed loop: 30000-line attachment saved to files, scanned via flowdown_script Chat APIs, and cited in final reply`() async throws {
        let needle = "NEEDLE_LINE_17421_FLOWDOWN_605"
        var lines: [String] = []
        lines.reserveCapacity(30_000)
        for index in 1 ... 30_000 {
            if index == 17_421 {
                lines.append("2026-12-27 INFO entry-\(index) \(needle) payload-padding-padding")
            } else {
                lines.append("2026-12-27 INFO entry-\(index) routine-service-event-padding-padding")
            }
        }
        let fullLog = lines.joined(separator: "\n")
        #expect(fullLog.utf8.count > 1_000_000)

        let js = """
        var listed = Chat.listFiles();
        var names = listed.map(function (item) { return item.name; });
        var target = names.indexOf('production.log') >= 0 ? 'production.log' : names[0];
        var start = 1, pages = 0, foundLine = -1, foundText = '', totalLines = 0;
        while (start) {
          var part = Chat.readFile(target, {startLine: start});
          pages++;
          totalLines = part.totalLines;
          var rows = part.text.split('\\n');
          for (var i = 0; i < rows.length; i++) {
            if (rows[i].indexOf('\(needle)') >= 0) {
              foundLine = part.startLine + i;
              foundText = rows[i];
            }
          }
          start = part.nextStartLine;
        }
        JSON.stringify({files: names, pages: pages, totalLines: totalLines, foundLine: foundLine, foundText: foundText})
        """
        let argsData = try JSONSerialization.data(withJSONObject: ["script": js, "timeout": 30])
        let argsJSON = String(decoding: argsData, as: UTF8.self)

        let script = Script([
            .stream(Script.calls([Call("call_scan_1", MTFlowDownScriptTool.name, argsJSON)])),
            .stream(Script.text("Located \(needle) at line 17421 of production.log.")),
        ])

        try await S.run(tools: [MTFlowDownScriptTool()], capabilities: [.tool], script: script) { h in
            let tempStorage = TemporaryStorage(id: h.conversation.id)
            defer { try? FileManager.default.removeItem(at: tempStorage.storageDir) }

            let attachment = try RichEditorView.Object.Attachment.makeTextAttachment(
                text: fullLog,
                name: "production.log",
                storage: tempStorage,
            )
            #expect(attachment.isTruncated)
            #expect(attachment.totalLines == 30_000)
            let stagedName = try #require(attachment.stagedFileName)

            try await h.sendAndWait("Find the needle in production.log", attachments: [attachment], tools: true)
            try await h.settle()

            // Staged original cleaned up after saving into `<conv>.fdconv/files/production.log`.
            #expect(LargeTextAttachmentStaging.existingFileURL(for: stagedName) == nil)
            let storedURL = ConversationPackage.filesURL(package: h.store.packageURL).appendingPathComponent("production.log")
            #expect(FileManager.default.fileExists(atPath: storedURL.path))
            #expect(try String(contentsOf: storedURL, encoding: .utf8) == fullLog)

            // Two model requests: initial turn (excerpt only) + post-tool turn (tool result with middle needle).
            let bodies = h.script.bodies
            #expect(bodies.count == 2)
            let body1 = String(decoding: bodies[0], as: UTF8.self)
            let body2 = String(decoding: bodies[1], as: UTF8.self)

            // Request #1 MUST exclude the middle needle, include head/tail excerpt + Chat.readFile hint + tool definition.
            #expect(!body1.contains(needle))
            #expect(body1.contains("entry-1 "))
            #expect(body1.contains("entry-30000 "))
            #expect(body1.contains(#"Chat.readFile(\"production.log\", {startLine, lineCount})"#) || body1.contains(#"Chat.readFile("production.log", {startLine, lineCount})"#))
            #expect(body1.contains(MTFlowDownScriptTool.name))

            // Request #2 MUST carry the executed flowdown_script tool result containing line 17,421 and the needle.
            let secondMessages = KWWKBridgeTests.messages(bodies[1])
            let toolResultMessage = try #require(secondMessages.first { $0["role"] as? String == "tool" })
            let toolContent = "\(toolResultMessage["content"] ?? "")"
            #expect(toolContent.contains("production.log"))
            #expect(toolContent.contains("17421"))
            #expect(toolContent.contains(needle))
            #expect(toolContent.contains("30000"))
            #expect(body2.contains(needle))

            // Final assistant reply cites the middle needle.
            let finalAssistant = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(finalAssistant.document.contains(needle))
            #expect(finalAssistant.document.contains("17421"))
        }
    }

    @Test @MainActor
    func `non-tool model with stale tools option never sends flowdown_script definitions or script prompt instructions`() async throws {
        let largeLog = (1 ... 300).map { "log-line-\($0): payload" }.joined(separator: "\n")
        let scriptTool = MTFlowDownScriptTool()
        let script = Script([.stream(Script.text("Read excerpt only."))])

        try await S.run(tools: [scriptTool], capabilities: [.visual], script: script) { h in
            let tempStorage = TemporaryStorage(id: h.conversation.id)
            defer { try? FileManager.default.removeItem(at: tempStorage.storageDir) }

            let attachment = try RichEditorView.Object.Attachment.makeTextAttachment(
                text: largeLog,
                name: "non-tool.log",
                storage: tempStorage,
            )
            // Simulate a retry or stale draft carrying options[.tools] = .bool(true) on a non-tool model.
            try await h.sendAndWait("Summarize this log", attachments: [attachment], tools: true)
            try await h.settle()

            #expect(h.script.bodies.count == 1)
            let body1 = h.script.bodies[0]
            let bodyText = String(decoding: body1, as: UTF8.self)
            let json = try #require(JSONSerialization.jsonObject(with: body1) as? [String: Any])

            #expect(json["tools"] == nil, "non-tool model must never receive tool definitions")
            #expect(!bodyText.contains(MTFlowDownScriptTool.name))
            #expect(!bodyText.contains("Chat.readFile"))
            #expect(bodyText.contains("Advanced Features is not enabled for this request, so the rest of the file cannot be read."))

            // Direct KWWKProjectionBridge.hasScriptTool capability gate check.
            let config = KWWKModelFactory.Configuration(
                identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
                capabilities: [.visual], responseFormat: .chatCompletions,
            )
            let nonToolBridge = KWWKProjectionBridge(
                target: KWWKModelFactory.model(config),
                capabilities: [.visual],
                tools: [scriptTool.definition],
                attachmentData: { h.store.attachmentData($0) },
            )
            #expect(!nonToolBridge.hasScriptTool)

            let toolBridge = KWWKProjectionBridge(
                target: KWWKModelFactory.model(config),
                capabilities: [.tool, .visual],
                tools: [scriptTool.definition],
                attachmentData: { h.store.attachmentData($0) },
            )
            #expect(toolBridge.hasScriptTool)
        }
    }
}
