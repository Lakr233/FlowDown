@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import os
@testable import Storage
import Testing
import UIKit

/// Text files the model writes for the user (`Chat.addFile`): stored on the call's result, shown below the answer, never
/// sent back to the model, and deleted with the answer.
@Suite(.serialized, .globalAppState)
struct FDConvWrittenFileTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias C = AttachmentCleanupTests
    typealias F = DataAreaFixtures

    // MARK: Helpers

    static let page = "<!doctype html>\r\n<title>Fireworks \u{1F386}</title>\n<script>\n  let label = \"it's \\n `alive`\"; // caf\u{E9}\n</script>\n"
    /// A piece of the page nothing escapes, to look for it in a request.
    static let marker = "<title>Fireworks"
    static let note = "Now in this chat, shown to the user below your answer: "

    /// The tool as the app has it on a Mac: no shared folder.
    static var tool: MTFlowDownScriptTool { MTFlowDownScriptTool(sharedFolder: { nil }) }

    static func adding(_ name: String, _ text: String) throws -> String {
        let literal = try String(decoding: JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed), as: UTF8.self)
        return "Chat.addFile('\(name)', \(literal));"
    }

    /// A reply that runs `script`, with `text` or thinking before the call, and the scripts of `others` after it.
    static func running(
        _ script: String, id: String = "call_1", saying text: String = "", thinking: String? = nil, others: [(id: String, script: String)] = [],
    ) throws -> [String] {
        let calls = try ([(id: id, script: script)] + others).enumerated().map { index, call -> [String: Any] in
            let arguments = try String(decoding: JSONSerialization.data(withJSONObject: ["script": call.script], options: .sortedKeys), as: UTF8.self)
            return ["index": index, "id": call.id, "type": "function", "function": ["name": "flowdown_script", "arguments": arguments]]
        }
        var first: [String: Any] = ["role": "assistant", "content": text]
        if let thinking { first["reasoning_content"] = thinking }
        return [Script.chunk(first), Script.chunk(["tool_calls": calls]), Script.chunk([:], finish: "tool_calls"), Script.done]
    }

    /// The files shown on tool rows, as "name: text".
    @MainActor
    static func shown(_ h: S.Harness) -> [String] {
        h.session.messages.filter { $0.role == .toolHint }.flatMap { row in
            h.session.attachments(for: row.objectId).filter { $0.type == "text" }.map { "\($0.name): \($0.representedDocument)" }
        }
    }

    /// The rows of the list, each as its kind.
    @MainActor
    static func list(_ h: S.Harness) -> [String] {
        h.session.nonHintEntries().map { entry in
            switch entry {
            case let .userContent(_, message, _): "user \(message.content)"
            case let .aiContent(_, message, _): "reply \(message.content)"
            case let .toolAttachments(_, attachments): "files \(attachments.items.map(\.name).joined(separator: ","))"
            case .activity: "activity"
            case .error: "error"
            default: "other"
            }
        }
    }

    static func documents(_ tree: ConversationTree) -> [BlockFD] {
        S.entries(tree) { _ in true }.flatMap { entry -> [BlockFD] in
            guard case let .message(.toolResult(result)) = entry.body else { return [] }
            return result.content.compactMap { if case let .text(text) = $0, text.fd?.kind == "document" { text.fd } else { nil } }
        }
    }

    static func fileName(_ text: String) -> String { ConversationAttachmentFile.fileName(for: Data(text.utf8), type: ConversationAttachmentFile.text) }

    @MainActor
    static func files(_ h: S.Harness) -> Set<String> { Set(ConversationConflictTests.attachments(h.store.packageURL)) }

    static func occurrences(of text: String, in body: Data) -> Int { String(decoding: body, as: UTF8.self).components(separatedBy: text).count - 1 }

    /// What the index does with the package after a write: the files no message has any more go.
    @MainActor
    static func cleanUp(_ h: S.Harness) async throws {
        try await h.settle()
        let area = try #require(DataAreaRegistry.area(containing: h.store.packageURL))
        let path = DataAreaScan.relativePath(of: h.store.packageURL, in: area.conversationsURL)
        let snapshot = DataAreaPackageSnapshot(relativePath: path, packageURL: h.store.packageURL, isDownloaded: true, jsonlSize: 0, jsonlMtimeMs: 0)
        try AttachmentCleanup.note(ConvArea.contents(h.store.packageURL), of: snapshot, in: area, now: Date())
        try await h.settle()
    }

    // MARK: Writing

    @Test @MainActor
    func `a file the model writes is kept in the conversation, shows below the answer, and is not sent again`() async throws {
        let script = try Script([
            .stream(Self.running(Self.adding("fireworks.html", Self.page))), .stream(Script.text("Tap to set one off.")), .stream(Script.text("Any time.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("Make fireworks.", tools: true)
            let result = "Notes:\n\(Self.note)fireworks.html.\n\nResult: " + #"{"name":"fireworks.html","size":\#(Self.page.utf8.count)}"#
            #expect(h.records.suffix(2) == ["toolResult call_1 \(result)", "assistant stop Tap to set one off."], "\(h.records)")
            let block = try #require(Self.documents(h.store.tree).first)
            #expect(block.name == "fireworks.html" && block.file == Self.fileName(Self.page) && Self.documents(h.store.tree).count == 1)
            #expect(h.store.attachmentData(Self.fileName(Self.page)) == Data(Self.page.utf8), "byte for byte")
            #expect(Self.shown(h) == ["fireworks.html: \(Self.page)"])
            #expect(Self.list(h) == ["user Make fireworks.", "activity", "reply Tap to set one off.", "files fireworks.html"], "\(Self.list(h))")

            // Quit and opened again, the same; the next request goes on from the live one, byte for byte, and the page is only
            // in the call the model made.
            await h.reopen()
            #expect(Self.shown(h) == ["fireworks.html: \(Self.page)"])
            #expect(Self.list(h) == ["user Make fireworks.", "activity", "reply Tap to set one off.", "files fireworks.html"])
            try await h.sendAndWait("Thanks.", tools: true)
            let bodies = h.script.bodies
            try #require(bodies.count == 3)
            #expect(try WireJSON.continues(bodies[1], into: bodies[2]))
            #expect(bodies.map { Self.occurrences(of: Self.marker, in: $0) } == [0, 1, 1])
            #expect(Self.list(h) == [
                "user Make fireworks.", "activity", "reply Tap to set one off.", "files fireworks.html", "user Thanks.", "reply Any time.",
            ], "\(Self.list(h))")
        }
    }

    @Test @MainActor
    func `a file written before the run fails stays, and the model is told so`() async throws {
        let failing = try Self.adding("notes.md", "# Notes") + "\nthrow new Error('later');"
        let script = try Script([.stream(Self.running(failing)), .stream(Script.text("The notes are there.")), .stream(Script.text("Yes."))])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("Write notes.", tools: true)
            let row = try #require(h.session.messages.first { $0.role == .toolHint })
            #expect(row.toolStatus.state == ToolCallState.failed && row.toolStatus.message.contains("later"))
            #expect(Self.shown(h) == ["notes.md: # Notes"])
            #expect(h.records.contains { $0.hasPrefix("toolResult call_1 Tool execution failed. Reason: ") && $0.hasSuffix("\n\n\(Self.note)notes.md.") }, "\(h.records)")
            await h.reopen()
            #expect(Self.shown(h) == ["notes.md: # Notes"])
            try await h.sendAndWait("Sure?", tools: true)
            let bodies = h.script.bodies
            #expect(try bodies.count == 3 && WireJSON.continues(bodies[1], into: bodies[2]))
        }
    }

    @Test @MainActor
    func `a call stopped after a file was written keeps it, and the model is told so`() async throws {
        let stopped = PromptCacheTools.StubTool("stopped") { _ in
            throw ModelToolFilesKept(reason: CancellationError(), files: [.init(name: "a.md", text: "A")], note: "\(Self.note)a.md.")
        }
        let bridge = KWWKToolBridgeTests.bridge([stopped])
        let result = try await #require(bridge.tools.first).execute("call_1", .object([:]), nil, nil)
        let outcome = try #require(bridge.outcome(for: "call_1"))
        #expect(outcome.kind == .cancelled && outcome.message == ConversationSession.cancelledToolCallMessage)
        #expect(outcome.attachments.map(\.name) == ["a.md"] && outcome.attachments.map(\.textRepresentation) == ["A"])
        #expect(result.content == [.text(KWWKAI.TextContent(text: "Cancelled by user.\n\(Self.note)a.md."))])
    }

    /// Stop while the script still runs, its file written: `FlowDown.sharedFolder()` tells the test that it is.
    @Test @MainActor
    func `after Stop during the script the file it wrote is in the conversation, live, opened again and in the next requests`() async throws {
        let wrote = OSAllocatedUnfairLock(initialState: false)
        let tool = MTFlowDownScriptTool(sharedFolder: {
            wrote.withLock { $0 = true }
            return nil
        })
        let endless = try Self.adding("fireworks.html", Self.page) + "\nFlowDown.sharedFolder();\nwhile (true) {}"
        let script = try Script([.stream(Self.running(endless)), .stream(Script.text("It is there.")), .stream(Script.text("Still."))])
        try await S.run(tools: [tool], script: script) { h in
            let finished = h.send("Make fireworks.", tools: true)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { wrote.withLock { $0 } }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await FDConvActionsTests.waitIdle(h)

            #expect(h.script.bodies.count == 1, "no request after Stop")
            #expect(h.records.contains("toolResult call_1 Cancelled by user.\n\(Self.note)fireworks.html."), "\(h.records)")
            let block = try #require(Self.documents(h.store.tree).first)
            #expect(block.name == "fireworks.html" && Self.files(h) == [Self.fileName(Self.page)])
            let list = Self.list(h)
            #expect(Self.shown(h) == ["fireworks.html: \(Self.page)"] && list.contains("files fireworks.html"), "\(list)")

            await h.reopen()
            #expect(Self.shown(h) == ["fireworks.html: \(Self.page)"] && Self.list(h) == list, "\(Self.list(h))")
            #expect(h.store.attachmentData(Self.fileName(Self.page)) == Data(Self.page.utf8), "byte for byte")

            // The next request is the first one and what became of the call; read from the file again, the same.
            try await h.sendAndWait("Is it there?", tools: true)
            await h.reopen()
            try await h.sendAndWait("Sure?", tools: true)
            let bodies = h.script.bodies
            try #require(bodies.count == 3)
            #expect(try WireJSON.continues(bodies[0], into: bodies[1]) && WireJSON.continues(bodies[1], into: bodies[2]))
            #expect(bodies.map { Self.occurrences(of: Self.marker, in: $0) } == [0, 1, 1], "only in the call the model made")
            #expect(bodies.map { Self.occurrences(of: "\(Self.note)fireworks.html.", in: $0) } == [0, 1, 1])
        }
    }

    /// Nothing can be stored: a file stands where the folder of the attachments goes.
    @Test @MainActor
    func `a file that cannot be stored shows no card, and the model is told that it is not in the chat`() async throws {
        let script = try Script([
            .stream(Script.text("Hi.")), .stream(Self.running(Self.adding("a.md", "A") + Self.adding("b.md", "B"))), .stream(Script.text("It did not work.")),
            .stream(Script.text("No.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("Hello.", tools: true)
            let folder = h.store.packageURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName)
            try Data("x".utf8).write(to: folder)
            try await h.sendAndWait("Write.", tools: true)
            let result = try #require(h.records.first { $0.hasPrefix("toolResult call_1 ") })
            #expect(result.contains("Not in this chat, because the device could not store it: a.md, b.md.") && !result.contains("Now in this chat"), "\(result)")
            #expect(Self.shown(h).isEmpty && Self.documents(h.store.tree).isEmpty && !Self.list(h).contains { $0.hasPrefix("files") }, "\(Self.list(h))")
            let rows = h.rows
            await h.reopen()
            #expect(h.rows == rows && Self.shown(h).isEmpty)
            try await h.sendAndWait("Sure?", tools: true)
            let bodies = h.script.bodies
            try #require(bodies.count == 4)
            #expect(try WireJSON.continues(bodies[2], into: bodies[3]))
        }
    }

    @Test @MainActor
    func `a request does not read the files the model wrote`() async throws {
        let png = FDSeedScriptedServer.makePNG(width: 4, height: 4, seed: 1)
        let result = PIToolResultMessage(
            toolCallId: "call_1", toolName: "flowdown_script",
            content: [
                .text(PITextContent(text: "Result: 1")),
                .image(PIImageContent(data: "", mimeType: "image/png", fd: BlockFD(file: "photo.png", name: "photo", id: UUID().uuidString))),
                .text(PITextContent(text: "", fd: BlockFD(kind: "document", file: "page.txt", name: "page.html", id: UUID().uuidString))),
            ],
            isError: false, timestamp: F.creationMs,
        )
        let entry = ConversationEntry(id: "result", parentId: nil, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs), body: .message(.toolResult(result)))
        let message = try #require(ConversationLine(encoding: entry).json["message"])
        var read: [String] = []
        func data(_ name: String) -> Data? {
            read.append(name)
            return png
        }
        let sent = KWWKProjectionBridge.editorAttachments(of: message, data: data, withTextFiles: false)
        #expect(sent.map(\.name) == ["photo"] && read == ["photo.png"])
        read = []
        let shown = KWWKProjectionBridge.editorAttachments(of: message, data: data)
        #expect(shown.map(\.name) == ["photo", "page.html"] && read == ["photo.png", "page.txt"])
    }

    // MARK: Files Still in iCloud

    @Test @MainActor
    func `a file still in iCloud is asked for by a tap, which opens nothing, and opens once it is here`() async throws {
        let script = try Script([.stream(Self.running(Self.adding("notes.md", "# Notes"))), .stream(Script.text("Here."))])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("Write notes.", tools: true)
            try await h.settle()
            let file = ConversationPackage.attachmentURL(package: h.store.packageURL, fileName: Self.fileName("# Notes"))
            let placeholder = file.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: file.lastPathComponent))
            try FileManager.default.moveItem(at: file, to: placeholder)
            let local = try #require(DataAreaRegistry.area(containing: file))
            let asked = DataAreaNotes<String>()
            let iCloud = ICloudDataArea(rootURL: local.rootURL, identity: "icloud-test", versions: FakeVersionProvider(), download: { asked.add($0.lastPathComponent) })
            DataAreaRegistry.register(iCloud)
            defer { DataAreaRegistry.register(local) }
            await h.reopen()

            let row = try #require(h.session.messages.first { $0.role == .toolHint })
            @MainActor func card() throws -> AttachmentsBar.Item { try #require(h.session.attachments(for: row.objectId).first?.editorAttachment) }
            let empty = try card()
            #expect(empty.name == "notes.md" && empty.textRepresentation.isEmpty)
            @MainActor func tap(in controller: UIViewController) async throws -> [String] {
                let context = MessageAttachmentMenuContext(
                    messageID: row.objectId, conversationID: h.conversation.id, isFailedMigrationReadOnly: false,
                    findFile: { [engine = h.engine] in await engine.lookAgain(for: $0, of: row.objectId) },
                    viewControllerProvider: { controller },
                )
                var opened: [String] = []
                let item = try card()
                context.withFile(of: item) { opened.append($0.textRepresentation) }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { !opened.isEmpty || controller.presentedViewController != nil }
                return opened
            }
            try await withAsyncWindow { window, controller in
                // In a window that is not drawn, an alert is taken down again as soon as it is presented.
                window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                let opened = try await tap(in: controller)
                #expect(opened.isEmpty && asked.all.contains(file.lastPathComponent), "\(asked.all)")
                controller.dismiss(animated: false)
            }
            // Here now: the card has it, and the tap opens it.
            try FileManager.default.moveItem(at: placeholder, to: file)
            try await withAsyncWindow { _, controller in
                let opened = try await tap(in: controller)
                #expect(opened == ["# Notes"] && controller.presentedViewController == nil)
            }
            let filled = try card()
            #expect(filled.textRepresentation == "# Notes")
        }
    }

    // MARK: Deleting

    @Test @MainActor
    func `deleting the answer takes its card and file, not one another message still has`() async throws {
        let script = try Script([
            .stream(Self.running(Self.adding("one.md", "same") + Self.adding("page.html", Self.page))), .stream(Script.text("First.")),
            .stream(Self.running(Self.adding("two.md", "same"), id: "call_2", thinking: "Again.")), .stream(Script.text("Second.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("One.", tools: true)
            try await h.sendAndWait("Two.", tools: true)
            #expect(Self.files(h) == [Self.fileName("same"), Self.fileName(Self.page)])
            let first = try #require(h.session.messages.first { $0.document == "First." })
            h.session.delete(messageIdentifier: first.objectId)
            try await Self.cleanUp(h)
            #expect(Self.list(h) == ["user One.", "user Two.", "activity", "reply Second.", "files two.md"], "\(Self.list(h))")
            #expect(Self.files(h) == [Self.fileName("same")], "the page is gone, the text another card has stays")
            let kept = try Data(contentsOf: h.store.jsonlURL)
            #expect(Self.occurrences(of: Self.marker, in: kept) == 0, "nor is it left in the call that made it")

            // The thinking before the call goes with it; the file has no message left.
            let second = try #require(h.session.messages.first { $0.document == "Second." })
            h.session.delete(messageIdentifier: second.objectId)
            try await Self.cleanUp(h)
            #expect(Self.list(h) == ["user One.", "user Two."] && Self.files(h).isEmpty, "\(Self.list(h))")
            await h.reopen()
            #expect(Self.list(h) == ["user One.", "user Two."])
            #expect(FDConv.orphanToolResults(h.store.tree).isEmpty)
        }
    }

    @Test @MainActor
    func `only the turn's last reply takes the files, and Delete This And After does too`() async throws {
        let script = try Script([
            .stream(Self.running(Self.adding("a.md", "A"), saying: "Writing.")), .stream(Self.running("1 + 1", id: "call_2")), .stream(Script.text("Written.")),
            .stream(Self.running(Self.adding("b.md", "B"), id: "call_3")), .stream(Script.text("Done.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("Write.", tools: true)
            try await h.sendAndWait("Another.", tools: true)
            let whole = ["user Write.", "reply Writing.", "activity", "reply Written.", "files a.md"]
            #expect(Self.list(h) == whole + ["user Another.", "activity", "reply Done.", "files b.md"], "\(Self.list(h))")
            let last = try #require(h.session.messages.last)
            h.session.deleteCurrentAndAfter(messageIdentifier: last.objectId)
            try await Self.cleanUp(h)
            #expect(Self.list(h) == whole + ["user Another."] && Self.files(h) == [Self.fileName("A")], "\(Self.list(h))")

            let writing = try #require(h.session.messages.first { $0.document == "Writing." })
            h.session.delete(messageIdentifier: writing.objectId)
            try await Self.cleanUp(h)
            #expect(Self.shown(h) == ["a.md: A"], "the answer below which the card shows is still there")

            // The other call of the turn is no file's: its row stays, as today.
            let written = try #require(h.session.messages.first { $0.document == "Written." })
            h.session.delete(messageIdentifier: written.objectId)
            try await Self.cleanUp(h)
            #expect(Self.list(h) == ["user Write.", "activity", "user Another."] && Self.files(h).isEmpty, "\(Self.list(h))")
            #expect(h.records.contains("toolResult call_2 Result: 2"), "\(h.records)")
        }
    }

    /// The text of a file is in the arguments of the call that made it too, and in every edit of a reply that called it. They
    /// leave the conversation with the file; what the reply said and what else it ran stay.
    @Test @MainActor
    func `the text of a deleted file is not left in a reply that says something or runs something else`() async throws {
        let notes = "Second file, second text."
        let script = try Script([
            .stream(Self.running(Self.adding("page.html", Self.page), saying: "First the page.", thinking: "Two files.", others: [("call_2", "1 + 1")])),
            .stream(Self.running(Self.adding("notes.md", notes), id: "call_3", saying: "Now the notes.")),
            .stream(Self.running(Self.adding("copy.html", Self.page), id: "call_4", others: [("call_5", "2 + 2")])),
            .stream(Script.text("Both are there.")), .stream(Script.text("You are welcome.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("Two files.", tools: true)
            let first = try #require(h.session.messages.first { $0.document == "First the page." })
            h.engine.edit(first.objectId, text: "The page first.")
            try await h.settle()
            let before = try Data(contentsOf: h.store.jsonlURL)
            #expect(Self.occurrences(of: Self.marker, in: before) > 2 && Self.occurrences(of: notes, in: before) > 0)

            let answer = try #require(h.session.messages.last { $0.document == "Both are there." })
            h.session.delete(messageIdentifier: answer.objectId)
            try await Self.cleanUp(h)
            let list = Self.list(h)
            #expect(list == ["user Two files.", "activity", "reply The page first.", "activity", "reply Now the notes.", "activity"], "\(list)")
            #expect(Self.files(h).isEmpty)
            let after = try Data(contentsOf: h.store.jsonlURL)
            // Another device still has the file as it was.
            for (name, data) in try [("here", after), ("merged", ConversationMerge.merge([before, after]).data), ("the other way", ConversationMerge.merge([after, before]).data)] {
                #expect(Self.occurrences(of: Self.marker, in: data) == 0 && Self.occurrences(of: notes, in: data) == 0, "\(name)")
                let tree = try ConversationTree(data: data)
                #expect(FDConv.orphanToolResults(tree).isEmpty, "\(name)")
                #expect(tree.projection().droppedToolCallIds.isEmpty && tree.projection().droppedToolResultIds.isEmpty, "\(name)")
            }
            #expect(h.records.filter { $0.hasPrefix("toolResult") } == ["toolResult call_2 Result: 2", "toolResult call_5 Result: 4"], "\(h.records)")
            let replies = h.store.tree.entries.compactMap { entry in
                if case let .message(.assistant(reply)) = entry.body { reply } else { nil }
            }
            let said = try #require(replies.first { $0.content.contains(.text(PITextContent(text: "Now the notes."))) })
            #expect(said.content.count == 1 && said.stopReason == "stop" && said.fd?.toolCallGroup == nil, "nothing says it called a tool: \(said)")

            // Opened again and sent on: each call with its result right after it.
            await h.reopen()
            #expect(Self.list(h) == list, "\(Self.list(h))")
            try await h.sendAndWait("Thanks.", tools: true)
            let body = try #require(h.script.bodies.last)
            #expect(Self.occurrences(of: Self.marker, in: body) == 0 && Self.occurrences(of: notes, in: body) == 0)
            let sent = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let messages = try #require(sent["messages"] as? [[String: Any]]).filter { $0["role"] as? String != "system" }
            let shape = messages.map { message in
                let calls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                return ([message["role"] as? String ?? "?"] + calls + [message["tool_call_id"] as? String].compactMap(\.self)).joined(separator: " ")
            }
            #expect(shape == ["user", "assistant call_2", "tool call_2", "assistant call_5", "tool call_5", "user"], "\(shape)")
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `nor in a reply deleted before the answer, which keeps its other calls`(_ andAfter: Bool) async throws {
        let script = try Script([
            .stream(Self.running(Self.adding("page.html", Self.page), saying: "The page.", others: [("call_2", "1 + 1")])), .stream(Script.text("Done.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("A page.", tools: true)
            try h.session.delete(messageIdentifier: #require(h.session.messages.first { $0.document == "The page." }).objectId)
            try await h.settle()
            #expect(Self.shown(h) == ["page.html: \(Self.page)"], "the answer it shows below is still there")
            let answer = try #require(h.session.messages.last { $0.document == "Done." }).objectId
            if andAfter { h.session.deleteCurrentAndAfter(messageIdentifier: answer) } else { h.session.delete(messageIdentifier: answer) }
            try await Self.cleanUp(h)
            #expect(Self.list(h) == ["user A page.", "activity"] && Self.files(h).isEmpty, "\(Self.list(h))")
            let tree = try ConversationTree(data: Data(contentsOf: h.store.jsonlURL))
            #expect(tree.lines.allSatisfy { Self.occurrences(of: Self.marker, in: $0.raw) == 0 })
            #expect(tree.projection().droppedToolCallIds.isEmpty && FDConv.orphanToolResults(tree).isEmpty)
            #expect(h.records.contains("toolResult call_2 Result: 2"), "\(h.records)")
        }
    }

    enum End: CaseIterable { case stopped, stoppedThinking, failed }

    /// A card has no Delete of its own, and here no answer it would go with.
    @Test(arguments: End.allCases) @MainActor
    func `stopped or failed before an answer, the message takes the files of its turn, and only those`(_ end: End) async throws {
        let last: Script.Reply = switch end {
        case .stopped: .held([], then: [])
        case .stoppedThinking: .held([Script.chunk(["role": "assistant", "reasoning_content": "Now the answer."])], then: [])
        case .failed: .status(400, #"{"error":{"message":"Bad request from the scripted model."}}"#)
        }
        let script = try Script([
            .stream(Self.running(Self.adding("one.md", "same") + Self.adding("a.md", "A"))), .stream(Script.text("First.")),
            .stream(Self.running(Self.adding("two.md", "same") + Self.adding("page.html", Self.page), id: "call_2", thinking: "Two files.")), last,
            .stream(Script.text("Third.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("One.", tools: true)
            let finished = h.send("Two.", tools: true)
            if end == .stopped || end == .stoppedThinking {
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.script.bodies.count == 4 }
                if end == .stoppedThinking {
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.reasoningContent == "Now the answer." } }
                }
                h.session.cancelCurrentTask {}
            }
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await FDConvActionsTests.waitIdle(h)
            await h.reopen()
            #expect(Self.shown(h) == ["one.md: same", "a.md: A", "two.md: same", "page.html: \(Self.page)"], "\(Self.list(h))")
            #expect(Self.files(h) == [Self.fileName("same"), Self.fileName("A"), Self.fileName(Self.page)])

            if end == .failed {
                let error = try #require(h.session.messages.last { ReplyErrorDocument.description(in: $0.document) != nil })
                h.session.delete(messageIdentifier: error.objectId)
                try await Self.cleanUp(h)
                #expect(Self.shown(h).count == 4 && Self.files(h).count == 3, "an error takes no file with it")
            }
            try h.session.delete(messageIdentifier: #require(h.session.messages.last { $0.role == .user }).objectId)
            try await Self.cleanUp(h)
            #expect(Self.shown(h) == ["one.md: same", "a.md: A"] && Self.files(h) == [Self.fileName("same"), Self.fileName("A")], "\(Self.files(h))")
            let list = Self.list(h)
            #expect(list.starts(with: ["user One.", "activity", "reply First."]) && list.filter { $0.hasPrefix("files") } == ["files one.md,a.md"], "\(list)")
            #expect(try Self.occurrences(of: Self.marker, in: Data(contentsOf: h.store.jsonlURL)) == 0, "nor is it left in the call that made it")

            await h.reopen()
            #expect(Self.list(h) == list && FDConv.orphanToolResults(h.store.tree).isEmpty)
            try await h.sendAndWait("Three.", tools: true)
            #expect(Self.list(h).suffix(2) == ["user Three.", "reply Third."], "\(Self.list(h))")
        }
    }

    // MARK: Versions

    @Test @MainActor
    func `after a retry the old file is in the old version, the new one in the new`() async throws {
        let script = try Script([
            .stream(Self.running(Self.adding("page.html", "<p>old</p>"))), .stream(Script.text("Old.")),
            .stream(Self.running(Self.adding("page.html", "<p>new</p>"), id: "call_2")), .stream(Script.text("New.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("A page.", tools: true)
            try await FDConvPromptCacheTests.retry(h, #require(h.session.messages.last { $0.role == .assistant }))
            try await h.settle()
            #expect(Self.shown(h) == ["page.html: <p>new</p>"])
            let current = try #require(h.session.messages.last { $0.document == "New." })
            let old = try #require(h.session.previousVersions(of: current).first)
            h.session.restorePreviousVersion(id: old.id, for: current.objectId)
            try await h.settle()
            #expect(Self.shown(h) == ["page.html: <p>old</p>"])

            // The version deleted takes its own file only.
            let shown = try #require(h.session.messages.last { $0.document == "Old." })
            h.session.delete(messageIdentifier: shown.objectId)
            try await Self.cleanUp(h)
            #expect(Self.shown(h) == ["page.html: <p>new</p>"] && Self.files(h) == [Self.fileName("<p>new</p>")])
        }
    }

    // MARK: Copies

    @Test
    func `the file is in a copy, in the exported file and in another place it is opened in`() async throws {
        let bytes = Data(Self.page.utf8)
        let fd = BlockFD(kind: "document", file: Self.fileName(Self.page), name: "fireworks.html", id: UUID().uuidString)
        func entry(_ id: String, parent: String?, _ message: PIAgentMessage) -> ConversationEntry {
            ConversationEntry(id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 1), body: .message(message))
        }
        func holdsFile(_ package: URL) throws -> Bool {
            let rows = try FDConvDisplayRows.rows(
                of: ConversationTree(data: Data(contentsOf: ConversationPackage.jsonlURL(package: package))), conversationId: "c",
                attachmentData: { try? Data(contentsOf: ConversationPackage.attachmentURL(package: package, fileName: $0)) },
            )
            let shown = rows.attachments["result"] ?? []
            return shown.map(\.name) == ["fireworks.html"] && shown.map { Data($0.representedDocument.utf8) } == [bytes]
        }
        try C.withICloud("written-file") { sandbox, place in
            try place.write([
                entry("user", parent: nil, .user(PIUserMessage(content: .text("Fireworks."), timestamp: F.creationMs))),
                entry("call", parent: "user", .assistant(PIAssistantMessage(
                    content: [.toolCall(PIToolCallContent(id: "call_1", name: "flowdown_script", arguments: .object([:])))],
                    api: "openai-completions", provider: "host", model: "m", stopReason: "toolUse", timestamp: F.creationMs,
                ))),
                entry("result", parent: "call", .toolResult(PIToolResultMessage(
                    toolCallId: "call_1", toolName: "Advanced Features", content: [.text(PITextContent(text: "Result: 1")), .text(PITextContent(text: "", fd: fd))],
                    isError: false, timestamp: F.creationMs,
                ))),
            ])
            try ConversationPackage.write(jsonl: Data(contentsOf: place.jsonl), attachments: [Self.fileName(Self.page): bytes], to: place.package)
            #expect(try holdsFile(place.package))

            let copy = sandbox.folder.appendingPathComponent("exported.fdconv", isDirectory: true)
            try ConversationPackageExport.export(conversationId: place.id, creation: ConvArea.creation(), packagePath: place.path, from: place.area, to: copy)
            #expect(try holdsFile(copy))
            try DataAreaSandbox.with("written-file-other") { other in
                guard case let .imported(imported) = try FilesConversationChange.importPackage(copy, into: ConvArea.area(other)) else { throw CocoaError(.fileReadUnknown) }
                #expect(try holdsFile(imported.package))
            }
        }
    }

    @Test @MainActor
    func `a file another device removed with a deleted message is stored again while the chat is open and still has it`() async throws {
        let script = try Script([
            .stream(Self.running(Self.adding("one.md", "same"))), .stream(Script.text("First.")),
            .stream(Self.running(Self.adding("two.md", "same"), id: "call_2")), .stream(Script.text("Second.")),
        ])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("One.", tools: true)
            try await h.sendAndWait("Two.", tools: true)
            let name = Self.fileName("same"), file = ConversationPackage.attachmentURL(package: h.store.packageURL, fileName: name)
            @MainActor func delete(_ answer: String) async throws {
                try h.session.delete(messageIdentifier: #require(h.session.messages.first { $0.document == answer }).objectId)
                try await h.settle()
            }
            @MainActor func removeElsewhere() async throws {
                try FileManager.default.removeItem(at: file)
                h.engine.watcher?.check()
                try await h.settle()
                // What the look found goes over the main thread.
                try await Task.sleep(for: .milliseconds(100))
                try await h.settle()
            }
            try await delete("First.")
            try #require(Self.files(h) == [name])
            try await removeElsewhere()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { Self.files(h) == [name] }
            #expect(FileManager.default.contents(atPath: file.path) == Data("same".utf8))

            try await delete("Second.")
            try await removeElsewhere()
            #expect(Self.files(h).isEmpty, "nothing has it any more")
        }
    }

    @Test @MainActor
    func `a duplicated conversation has the file`() async throws {
        let script = try Script([.stream(Self.running(Self.adding("fireworks.html", Self.page))), .stream(Script.text("Here."))])
        try await S.run(tools: [Self.tool], script: script) { h in
            try await h.sendAndWait("Make fireworks.", tools: true)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("written-file-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = h.store
            let package = try await Task.detached { try store.duplicate(as: "copy-of-it", creation: Date(), root: root) }.value
            #expect(ConversationConflictTests.attachments(package) == [Self.fileName(Self.page)])
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: package, fileName: Self.fileName(Self.page))) == Data(Self.page.utf8))
        }
    }
}
