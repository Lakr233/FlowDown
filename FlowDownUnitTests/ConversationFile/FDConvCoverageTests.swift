@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// The items of the commit 8 test list (review of commit 6, section 4) that no earlier test covered, on the 6.0 path with
/// the development switch on: an error after part of a reply, a stop with only thinking, a stop between two requests of a
/// turn, the composer's notice for a model that makes images, switching away mid-reply, a torn last line, a kill after a
/// background write, the system record when the tools change, actions that only read, and the 6.0 path's texts in
/// Traditional Chinese.
@Suite(.serialized, .globalAppState)
struct FDConvCoverageTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias P = FDConvPromptCacheTests
    typealias R = FDConvReviewTests
    typealias Script = FDConvSessionTests.Script
    typealias Call = KWWKToolBridgeTests.Call

    static var cancelled: String { InferenceUserCancellationError().localizedDescription }

    /// The text of each assistant message of a request body.
    static func assistantTexts(_ body: Data) -> [String] {
        KWWKBridgeTests.messages(body).filter { $0["role"] as? String == "assistant" }.map(FDSeedScriptedServer.messageText)
    }

    // MARK: Interrupted Replies

    /// The model sends part of a reply, then an error in the stream (one kwwk does not ask again for): what arrived is
    /// written first, then today's error reply under it, as for a run that throws mid-reply. A reopen shows the same.
    @Test @MainActor
    func `an error in the stream after part of the reply: the half first, then the error`() async throws {
        let error = #"data: {"error":{"message":"Stream interrupted.","type":"invalid_request_error","code":"invalid_argument"}}"# + "\n\n"
        let script = Script([.stream([Script.chunk(["role": "assistant", "content": "Hello"]), error])])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Say hello.")
            try await A.waitIdle(h)
            #expect(h.script.bodies.count == 1, "an invalid request is not asked again")
            let records = h.records
            #expect(records.count == 3 && records.prefix(2) == ["user Say hello.", "assistant aborted Hello"], "\(records)")
            #expect(records.last?.hasPrefix("assistant error ") == true, "\(records)")
            #expect(S.replies(h.store.tree).last?.errorMessage?.contains("Stream interrupted.") == true, "\(String(describing: S.replies(h.store.tree).last?.errorMessage))")
            let rows = h.rows
            #expect(rows.count == 3 && rows.prefix(2) == ["user Say hello.", "assistant Hello"], "\(rows)")
            #expect(h.session.messages.last.map { ReplyErrorDocument.description(in: $0.document) != nil } == true, "\(rows)")
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")
        }
    }

    /// Stop while only thinking has arrived: one aborted record holding the thinking as received; the row shows today's
    /// text for a reply that only thought, then today's stop hint. A reopen shows the same.
    @Test @MainActor
    func `stop with only thinking: the thinking is kept and the row shows today's text`() async throws {
        let first = [Script.chunk(["role": "assistant", "reasoning_content": "Let me think."])]
        let script = Script([.held(first, then: [Script.chunk(["content": "Hi"]), Script.chunk([:], finish: "stop"), Script.done])])
        try await S.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.reasoningContent == "Let me think." } }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await A.waitIdle(h)
            let records = h.records
            #expect(records.count == 3 && records.first == "user Say hello." && records.last == "hint \(Self.cancelled)", "\(records)")
            #expect(records.count == 3 && records[1].hasPrefix("assistant aborted thinking[Let me think.]") && !records[1].contains("Hi"), "\(records)")
            let placeholder = String(localized: "Thinking finished without output any content.")
            let expected = ["user Say hello.", "assistant \(placeholder)", "hint \(Self.cancelled)"]
            #expect(h.rows == expected, "\(h.rows)")
            #expect(h.session.messages.first { $0.role == .assistant }?.reasoningContent == "Let me think.")
            await h.reopen()
            #expect(h.rows == expected, "\(h.rows)")
            #expect(h.session.messages.first { $0.role == .assistant }?.reasoningContent == "Let me think.")
        }
    }

    /// Stop between two requests of a turn: the user stops while the tool runs, after the call went out. No request
    /// follows the stop; the call keeps a result, so the next turn's request starts with the first one, the call and
    /// its result paired, as today sends the stored call.
    @Test @MainActor
    func `a stop between two requests of a turn: no request after it, and the call goes out with its result`() async throws {
        final class Box: @unchecked Sendable { var session: ConversationSession? }
        let box = Box()
        let stopper = PromptCacheTools.StubTool("stopper") { _ in
            await MainActor.run { box.session?.cancelCurrentTask {} }
            try? await Task.sleep(for: .milliseconds(200))
            return .init(text: "Ran before the stop.")
        }
        let script = Script([.stream(Script.calls([Call("call_stop", "stopper")]))])
        try await S.run(tools: [stopper], script: script) { h in
            box.session = h.session
            let finished = h.send("Use the tool.", tools: true)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await A.waitIdle(h)
            try await Task.sleep(for: .milliseconds(300))
            #expect(h.script.bodies.count == 1, "no request after the stop: \(h.script.bodies.count)")
            let records = h.records
            #expect(records.first == "user Use the tool." && records.last == "hint \(Self.cancelled)", "\(records)")
            #expect(records.contains { $0.hasPrefix("assistant toolUse") }, "\(records)")
            let rows = h.rows
            await h.reopen()
            #expect(h.rows == rows, "\(h.rows)")

            try await h.sendAndWait("Go on.", tools: true)
            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            #expect(R.wireProblems(bodies[1]).isEmpty, "\(R.wireProblems(bodies[1]))")
            #expect(try WireJSON.continues(bodies[0], into: bodies[1]), "the next turn starts with the request before")
            let calls = KWWKBridgeTests.messages(bodies[1]).flatMap { ($0["tool_calls"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
            #expect(calls == ["call_stop"], "\(calls)")
            #expect(h.records.last == "assistant stop Done.", "\(h.records)")
        }
    }

    // MARK: Image Models

    /// The composer (ChatView) sends to a model set to answer with images on the 6.0 path as today does: no notice, the
    /// submit says yes, the request goes out, and the image the model makes is kept in a holder row after the reply.
    @Test @MainActor
    func `the composer sends to a model that makes images, and its image is kept`() async throws {
        let png = FDSeedScriptedServer.makePNG(width: 24, height: 16, seed: 1)
        let image: [String: Any] = ["type": "image_url", "image_url": ["url": "data:image/png;base64," + png.base64EncodedString()]]
        let painted = [Script.chunk(["role": "assistant", "content": "A cat.", "images": [image]]), Script.chunk([:], finish: "stop"), Script.done]
        try await S.run(bodyFields: #"{"modalities":["image","text"]}"#, script: Script([.stream(painted)])) { h in
            let original = ModelManager.ModelIdentifier.defaultModelForConversation
            ModelManager.ModelIdentifier.defaultModelForConversation = h.modelID
            defer { ModelManager.ModelIdentifier.defaultModelForConversation = original }
            final class Answer { var value: Bool? }
            let answer = Answer()
            let presented = try await withAsyncWindow { _, controller -> String? in
                let chatView = ChatView()
                chatView.frame = controller.view.bounds
                controller.view.addSubview(chatView)
                chatView.use(conversation: h.conversation.id)
                chatView.onRichEditorSubmit(object: .init(text: "Draw a cat.")) { answer.value = $0 }
                let alert = controller.presentedViewController.map { String(describing: type(of: $0)) }
                controller.dismiss(animated: false)
                return alert
            }
            #expect(answer.value == true)
            #expect(presented == nil, "\(String(describing: presented))")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.records.count == 2 && h.session.currentTask == nil }
            #expect(h.script.bodies.count == 1)
            #expect(h.records == ["user Draw a cat.", "assistant stop A cat. +1 image"], "\(h.records)")
            #expect(h.rows == ["user Draw a cat.", "assistant A cat."], "\(h.rows)")
            let reply = try #require(h.session.messages.last)
            #expect(reply.role == .assistant && h.session.attachments(for: reply.objectId).map(\.name) == ["Generated Image"])
        }
    }

    // MARK: Switching Away

    /// The chat view switches to another conversation mid-reply and back: the session keeps running, the reply is
    /// written whole, and the view shows it when it comes back.
    @Test @MainActor
    func `switching to another conversation mid-reply: the reply goes on and is written whole`() async throws {
        let script = Script([.held([Script.chunk(["role": "assistant", "content": "Hello"])], then: [Script.chunk(["content": " world"]), Script.chunk([:], finish: "stop"), Script.done])])
        try await S.run(script: script) { h in
            let other = sdb.conversationMake { $0.update(\.title, to: "Other \(UUID().uuidString.prefix(6))") }
            defer { ConversationManager.shared.deleteConversation(identifier: other.id) }
            let controller = UIViewController()
            let chatView = ChatView()
            chatView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            controller.view.addSubview(chatView)
            chatView.use(conversation: h.conversation.id)
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            chatView.prepareForReuse()
            chatView.use(conversation: other.id)
            #expect(ConversationSessionManager.shared.session(for: h.conversation.id) === h.session, "the running session is kept")
            #expect(h.session.currentTask != nil, "still running")
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await A.waitIdle(h)
            #expect(h.records == ["user Say hello.", "assistant stop Hello world"], "\(h.records)")
            chatView.prepareForReuse()
            chatView.use(conversation: h.conversation.id)
            #expect(h.rows == ["user Say hello.", "assistant Hello world"], "\(h.rows)")
            #expect(chatView.currentMessageListView != nil)
            #expect(h.databaseRows.messages == 0)
        }
    }

    // MARK: Damaged Files

    /// The app was killed while it wrote a line: the file ends in part of one. It opens without that line, the next
    /// turn is written after it on a line of its own, and its request starts with the one before, byte for byte.
    @Test @MainActor
    func `a file whose last line is torn opens without it, and the next turn writes after it`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second."))])
        try await S.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            try await A.waitIdle(h)
            let rows = h.rows
            let url = h.store.jsonlURL
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(#"{"type":"message","id":"torn0001","parentId":"#.utf8))
            try handle.close()
            await h.reopen()
            #expect(h.engine.openError == nil, "\(String(describing: h.engine.openError))")
            #expect(h.rows == rows, "\(h.rows)")
            try await h.sendAndWait("Again.")
            try await A.waitIdle(h)
            #expect(h.records == ["user Hello.", "assistant stop First.", "user Again.", "assistant stop Second."], "\(h.records)")
            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            #expect(try WireJSON.continues(bodies[0], into: bodies[1]))
            let written = try Data(contentsOf: url)
            let contents = ConversationFileContents.parse(written)
            #expect(contents.skippedLineNumbers.count <= 1, "only the torn line is skipped: \(contents.skippedLineNumbers)")
            #expect(!ConversationTree(data: written).entries.contains { $0.id == "torn0001" })
            await h.reopen()
            #expect(h.rows == ["user Hello.", "assistant First.", "user Again.", "assistant Second."], "\(h.rows)")
        }
    }

    /// The app went to the background mid-reply (what arrived is written) and was then killed: the next launch finds
    /// the file as it was then. It shows the half, and the next turn sends it as today sends a reply cut short.
    @Test @MainActor
    func `a kill after a background write: the next launch shows the half and the next turn sends it`() async throws {
        let script = Script([
            .held([Script.chunk(["role": "assistant", "content": "Hello"])], then: [Script.chunk([:], finish: "stop"), Script.done]),
            .stream(Script.text("Next.")),
        ])
        try await S.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            S.goToBackgroundAndBack()
            try await ConvTest.waitUntil { h.records == ["user Say hello.", "assistant aborted Hello"] }
            // Killed here: what is on disk now is what the next launch reads (once what the main thread handed to the
            // conversation's queue is there, step 3, commit 3.5).
            try await h.settle()
            let package = h.store.packageURL
            let killed = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-killed-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: killed) }
            try FileManager.default.copyItem(at: package, to: killed)
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await A.waitIdle(h)
            ConversationSessionManager.shared.invalidateSession(for: h.conversation.id)
            try FileManager.default.removeItem(at: package)
            try FileManager.default.copyItem(at: killed, to: package)

            await h.reopen()
            #expect(h.rows == ["user Say hello.", "assistant Hello"], "\(h.rows)")
            try await h.sendAndWait("Go on.")
            try await A.waitIdle(h)
            #expect(h.records == ["user Say hello.", "assistant aborted Hello", "user Go on.", "assistant stop Next."], "\(h.records)")
            let body = try #require(h.script.bodies.last)
            #expect(A.userTexts(body) == ["Say hello.", "Go on."], "\(A.userTexts(body))")
            #expect(Self.assistantTexts(body) == ["Hello"], "\(Self.assistantTexts(body))")
            #expect(h.databaseRows.messages == 0)
        }
    }

    // MARK: Tools

    /// The tools change between turns: a system record of its own declares what was added or removed, before the turn
    /// that first has them; the request after a reopen has the same tools and starts with the one before.
    @Test @MainActor
    func `a tools change writes a system record of its own, and a reopen keeps the tools`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third.")), .stream(Script.text("Fourth."))])
        try await S.run(tools: [PromptCacheTools.lookup], script: script) { h in
            @MainActor func systems() -> [(added: Int, removed: Int)] {
                h.store.tree.activePath.compactMap { entry -> (added: Int, removed: Int)? in
                    guard !entry.isErased, case let .message(.system(system)) = entry.body else { return nil }
                    return (system.toolsAdded?.count ?? 0, system.toolsRemoved?.count ?? 0)
                }
            }
            try await h.sendAndWait("Hello.", tools: true)
            try await A.waitIdle(h)
            #expect(systems().map { $0.added } == [1], "\(h.records)")

            ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: [PromptCacheTools.lookup, PromptCacheTools.ping]) }
            try await h.sendAndWait("Again.", tools: true)
            try await A.waitIdle(h)
            #expect(systems().map { $0.added } == [1, 1] && systems().map { $0.removed } == [0, 0], "\(h.records)")
            let records = h.records
            let second = records.lastIndex(of: "system")
            let firstReply = records.firstIndex(of: "assistant stop First.")
            let secondReply = records.firstIndex(of: "assistant stop Second.")
            #expect(second != nil && firstReply != nil && secondReply != nil && firstReply! < second! && second! < secondReply!, "\(records)")
            #expect(P.hints(h) == [P.toolsChanged], "\(h.rows)")

            await h.reopen()
            try await h.sendAndWait("Once more.", tools: true)
            try await A.waitIdle(h)
            var bodies = h.script.bodies
            try #require(bodies.count == 3)
            #expect(R.toolNames(bodies[1]) == ["lookup", "ping"] && R.toolNames(bodies[2]) == ["lookup", "ping"], "\(R.toolNames(bodies[2]))")
            #expect(try WireJSON.continues(bodies[1], into: bodies[2]), "a reopen changes nothing")
            #expect(systems().count == 2, "no system record when nothing changed")

            ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: [PromptCacheTools.ping]) }
            try await h.sendAndWait("Last.", tools: true)
            try await A.waitIdle(h)
            bodies = h.script.bodies
            try #require(bodies.count == 4)
            #expect(R.toolNames(bodies[3]) == ["ping"], "\(R.toolNames(bodies[3]))")
            #expect(systems().count == 3 && systems().last?.removed == 1 && systems().last?.added == 0, "\(systems())")
            #expect(P.hints(h) == [P.toolsChanged, P.toolsChanged], "\(h.rows)")
        }
    }

    // MARK: Actions That Only Read

    /// What only reads the conversation (export as text and Markdown, a rebuild of the rows as the app does at launch, a
    /// save with nothing new) changes neither the file nor the database.
    @Test @MainActor
    func `actions that only read change neither the file nor the database`() async throws {
        try await S.run(script: Script([.stream(Script.text("Hi there."))])) { h in
            try await h.sendAndWait("Hello.")
            try await A.waitIdle(h)
            let bytes = try Data(contentsOf: h.store.jsonlURL)
            let rows = h.rows
            for format in [ConversationManager.ExportFormat.plainText, .markdown] {
                final class Output { var value: String? }
                let text = Output()
                ConversationManager.shared.exportConversation(identifier: h.conversation.id, exportFormat: format) { text.value = try? $0.get() }
                #expect(text.value?.contains("Hello.") == true && text.value?.contains("Hi there.") == true, "\(String(describing: text.value))")
            }
            h.session.refreshContentsFromDatabase(sanitizeInterrupted: true)
            h.session.save()
            h.session.notifyMessagesDidChange()
            try await Task.sleep(for: .milliseconds(200))
            #expect(try Data(contentsOf: h.store.jsonlURL) == bytes, "the file is unchanged")
            #expect(h.rows == rows, "\(h.rows)")
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)
        }
    }

    // MARK: Traditional Chinese

    /// The texts the 6.0 path added show in Traditional Chinese (the app's zh-Hant table, as after a relaunch in it).
    @Test @MainActor
    func `the 6.0 path's texts are in Traditional Chinese`() async throws {
        defer { AppLanguage.use(nil) }
        AppLanguage.use("zh-Hant")
        struct Failure: Error, CustomStringConvertible { var description: String { "x" } }
        #expect(FDConvSession.unavailableText(Failure()) == "無法開啟此對話的檔案：x", "\(FDConvSession.unavailableText(Failure()))")
        #expect(String(localized: "Unable to Send") == "無法傳送")
        #expect(String(localized: "Not Supported") == "不支援")
    }
}
