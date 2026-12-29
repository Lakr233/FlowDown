@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

/// The 6.0 path's session (`FDConvSession`, commit 6): a conversation opened with the development switch on sends through
/// kwwk to a scripted model (`Script`, nothing leaves the process); what it writes is read back from its conversation
/// file, and no message or attachment row reaches the database.
@Suite(.serialized, .globalAppState)
struct FDConvSessionTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias Row = FDConvSession.Row
    typealias Call = KWWKToolBridgeTests.Call

    // MARK: Harness

    /// One conversation on the 6.0 path: its package in a folder of its own, a cloud model whose requests go to `script`.
    @MainActor
    final class Harness {
        let conversation: Conversation
        let modelID: ModelManager.ModelIdentifier
        let script: Script
        private(set) var session: ConversationSession

        init(conversation: Conversation, session: ConversationSession, modelID: ModelManager.ModelIdentifier, script: Script) {
            self.conversation = conversation
            self.session = session
            self.modelID = modelID
            self.script = script
        }

        var engine: FDConvSession { session.engine! }
        var store: FDConvStore { engine.store }
        /// The records of the active branch, as `describe` gives them.
        var records: [String] { FDConvSessionTests.records(store.tree) }
        var rows: [String] { session.messages.map(FDConvSessionTests.describe) }

        /// Sends as the composer does; the flag turns true when the send ends and the file work it handed to the
        /// conversation's queue is done (step 3, commit 3.5: the main thread does not wait for it).
        func send(_ text: String, attachments: [RichEditorView.Object.Attachment] = [], tools: Bool = false) -> ConvTest.Flag {
            let finished = ConvTest.Flag()
            let queue = DataAreaQueue.conversation(conversation.id)
            session.doInfere(modelID: modelID, inputObject: .init(text: text, attachments: attachments, options: [.tools: .bool(tools)])) {
                queue.enqueue { DispatchQueue.main.async { finished.value = true } }
            }
            return finished
        }

        /// Waits until the file work handed to the conversation's queue so far is done: the files then say what memory says.
        func settle() async throws {
            try await DataAreaQueue.conversation(conversation.id).perform {}
        }

        func sendAndWait(_ text: String, attachments: [RichEditorView.Object.Attachment] = [], tools: Bool = false) async throws {
            let finished = send(text, attachments: attachments, tools: tools)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
        }

        /// The app quit and opened again: a new session, its rows read from the file once it is open (off the main
        /// thread, step 3, commit 3.5).
        func reopen() async {
            ConversationSessionManager.shared.invalidateSession(for: conversation.id)
            session = ConversationSessionManager.shared.session(for: conversation.id)
            session.models.chat = modelID
            await session.waitUntilOpen()
            session.engine?.httpClient = script
        }

        /// What the legacy database holds for the conversation: its message rows and their attachment rows.
        var databaseRows: (messages: Int, attachments: Int) {
            let messages = legacyDB.listMessages(within: conversation.id)
            let ids = Set(messages.map(\.objectId) + session.messages.map(\.objectId))
            return (messages.count, ids.reduce(0) { $0 + legacyDB.attachment(for: $1).count })
        }
    }

    @MainActor
    static func run(
        tools: [any ModelTool] = [], requiresConfirmation: Bool = false, dynamicInfo: Bool = false, capabilities: Set<ModelCapabilities> = [.tool, .visual],
        bodyFields: String = "", context: ModelContextLength = .medium_64k, script: Script, _ body: @MainActor (Harness) async throws -> Void,
    ) async throws {
        let manager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, bodyFields: bodyFields,
            context: context, capabilities: capabilities, response_format: .chatCompletions,
        )
        manager.insertCloudModel(model)
        let areaRoot = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-session-\(UUID().uuidString)", isDirectory: true)
        let area = LocalDataArea(rootURL: areaRoot, versions: FakeVersionProvider())
        let root = area.conversationsURL
        let localDir = areaRoot.appendingPathComponent("Local", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        DataAreaRegistry.register(area)
        DataAreaRegistry.registerLocalState(localDir, forConversationsRoot: root)
        let originalRoot = FDConvSession.packageRoot
        let originalDynamicInfo = manager.includeDynamicSystemInfo
        let originalConfirmation = ModelToolAuthorization.requiresConfirmation
        let originalAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        FDConvSession.packageRoot = { root }
        manager.includeDynamicSystemInfo = dynamicInfo
        ModelToolAuthorization.requiresConfirmation = requiresConfirmation
        ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: tools) }
        func cleanUp() async {
            await DataAreaQueue.drainAllQueues()
            ModelToolsManager.shared.toolSetProvider = nil
            ModelToolAuthorization.requiresConfirmation = originalConfirmation
            manager.includeDynamicSystemInfo = originalDynamicInfo
            FDConvSession.packageRoot = originalRoot
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = originalAutoCreate
            DataAreaRegistry.unregisterLocalState(forConversationsRoot: root)
            DataAreaRegistry.unregister(area)
            manager.removeCloudModel(identifier: model.id)
            try? FileManager.default.removeItem(at: areaRoot)
        }
        do {
            try await ConvTest.withSession(modelID: model.id, shouldAutoRename: false, setChatModel: true) { conversation, session in
                let engine = try #require(session.engine, "sessions run on the 6.0 path")
                #expect(engine.store.packageURL.path.hasPrefix(root.path))
                engine.httpClient = script
                try await body(Harness(conversation: conversation, session: session, modelID: model.id, script: script))
            }
            await cleanUp()
        } catch {
            await cleanUp()
            throw error
        }
    }

    // MARK: Descriptions

    /// A record in a few words: its kind, then what it says.
    static func describe(_ entry: ConversationEntry) -> String {
        switch entry.body {
        case let .message(.user(user)):
            let files = user.content.blocks.filter { if case .image = $0 { true } else { false } }.count
            return "user \(FDConvDisplayRows.texts(user.content.blocks))" + (files > 0 ? " +\(files) image" : "")
        case let .message(.assistant(reply)):
            let calls = reply.content.compactMap { block -> String? in
                guard case let .toolCall(call) = block else { return nil }
                return call.id
            }
            let files = reply.content.filter { if case .image = $0 { true } else { false } }.count
            let thinking = FDConvDisplayRows.thinkingText(reply.content)
            return "assistant \(reply.stopReason)" + (thinking.isEmpty ? "" : " thinking[\(thinking)]") + " \(FDConvDisplayRows.texts(reply.content))"
                + (files > 0 ? " +\(files) image" : "")
                + (calls.isEmpty ? "" : " calls \(calls.joined(separator: ","))")
        case let .message(.toolResult(result)):
            let files = result.content.filter { if case .image = $0 { true } else { false } }.count
            return "toolResult \(result.toolCallId) \(FDConvDisplayRows.texts(result.content))" + (files > 0 ? " +\(files) image" : "")
        case .message(.system):
            return "system"
        case let .custom(customType, data) where customType == ConversationFileFormat.CustomType.hint:
            return "hint \(data?["text"]?.stringValue ?? "")"
        case let .custom(customType, _) where customType == ConversationFileFormat.CustomType.compaction:
            return "compaction"
        default:
            return "other"
        }
    }

    /// The records of the active branch, side entries left out.
    static func records(_ tree: ConversationTree) -> [String] {
        tree.activePath.filter { !$0.isErased && !ConversationTree.isSideEntry($0) && !FDConvStore.isSelect($0) }.map(describe)
    }

    static func describe(_ row: Row) -> String { "\(row.role.rawValue) \(row.document)" }

    static func entries(_ tree: ConversationTree, where matches: (ConversationEntry) -> Bool) -> [ConversationEntry] {
        tree.activePath.filter { !$0.isErased && matches($0) }
    }

    /// The replies of the active branch.
    static func replies(_ tree: ConversationTree) -> [PIAssistantMessage] {
        tree.activePath.filter { !$0.isErased }.compactMap(reply)
    }

    static func reply(_ entry: ConversationEntry) -> PIAssistantMessage? {
        if case let .message(.assistant(reply)) = entry.body { return reply }
        return nil
    }

    // MARK: Scripted Model

    /// kwwk's HTTP seam with a scripted chat completions model: request `n` gets reply `n`, then "Done.". A held reply
    /// sends its first chunks and waits for `release()` before the rest. A lost reply sends its chunks and then the
    /// connection drops (a transport error, which kwwk asks again for when a run allows it, `allowingOneRetry`:
    /// `streamRewind`, then the next reply).
    final class Script: HTTPClient, @unchecked Sendable {
        enum Reply {
            case stream([String])
            case held([String], then: [String])
            case status(Int, String)
            case lost([String])
            case heldThenLost([String])
        }

        private let lock = NSLock()
        private var replies: [Reply]
        private var compactionReplies: [Reply]
        private let defaultCompactionReply: Reply?
        private let compactionHandler: (@Sendable (String) -> Reply?)?
        private var log: [Data] = []
        private var released = false
        private var waiter: CheckedContinuation<Void, Never>?

        init(
            _ replies: [Reply],
            compactionReplies: [Reply] = [],
            defaultCompactionReply: Reply? = nil,
            compactionHandler: (@Sendable (String) -> Reply?)? = nil,
        ) {
            self.replies = replies
            self.compactionReplies = compactionReplies
            self.defaultCompactionReply = defaultCompactionReply
            self.compactionHandler = compactionHandler
        }

        var bodies: [Data] { lock.withLock { log } }

        func release() {
            let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
                released = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }

        private func waitForRelease() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if released { return true }
                    waiter = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        }

        func stream(url: URL, method _: String, headers _: [String: String], body: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Swift.Error>) {
            let bodyText = body.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let isCompaction = bodyText.contains("<conversation_records_jsonl>")
            let reply: Reply = lock.withLock {
                log.append(body ?? Data())
                if isCompaction {
                    if let handled = compactionHandler?(bodyText) { return handled }
                    if !compactionReplies.isEmpty { return compactionReplies.removeFirst() }
                    if let defaultCompactionReply { return defaultCompactionReply }
                }
                return replies.isEmpty ? .stream(Self.text("Done.")) : replies.removeFirst()
            }
            switch reply {
            case let .status(code, text):
                let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (response, AsyncThrowingStream { continuation in
                    continuation.yield(Data(text.utf8))
                    continuation.finish()
                })
            case let .stream(chunks):
                return (Self.ok(url), AsyncThrowingStream { continuation in
                    for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
                    continuation.finish()
                })
            case let .lost(chunks):
                return (Self.ok(url), AsyncThrowingStream { continuation in
                    for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                })
            case let .held(first, rest):
                return (Self.ok(url), held(first, then: rest, lost: false))
            case let .heldThenLost(first):
                return (Self.ok(url), held(first, then: [], lost: true))
            }
        }

        private func held(_ first: [String], then rest: [String], lost: Bool) -> AsyncThrowingStream<Data, Swift.Error> {
            lock.withLock { released = false }
            return AsyncThrowingStream<Data, Swift.Error> { continuation in
                let task = Task {
                    for chunk in first { continuation.yield(Data(chunk.utf8)) }
                    await self.waitForRelease()
                    if Task.isCancelled { return continuation.finish(throwing: CancellationError()) }
                    for chunk in rest { continuation.yield(Data(chunk.utf8)) }
                    if lost { return continuation.finish(throwing: URLError(.networkConnectionLost)) }
                    continuation.finish()
                }
                continuation.onTermination = { [weak self] _ in
                    task.cancel()
                    self?.release()
                }
            }
        }

        static func ok(_ url: URL) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        }

        static func chunk(_ delta: [String: Any], finish: String? = nil) -> String { KWWKScriptedHTTPClient.chunk(delta, finish: finish) }
        static let done = "data: [DONE]\n\n"
        static func text(_ reply: String) -> [String] { [chunk(["role": "assistant", "content": reply]), chunk([:], finish: "stop"), done] }
        static func calls(_ calls: [Call]) -> [String] { [String(decoding: KWWKScriptedHTTPClient.calls(calls), as: UTF8.self)] }
    }

    // MARK: A Turn

    /// A message with an image, then another: the user records hold the text, the image in the package and the context
    /// the message was sent with; one system record holds the sections sent; the replies are written as they end. The
    /// rows are the file's, a reopened session shows the same, and the database gets no message or attachment row.
    @Test @MainActor
    func `a turn: the user record, the system sections and the reply are written, and the rows read them back`() async throws {
        let script = Script([.stream(Script.text("Hi! How can I help?")), .stream(Script.text("Sure."))])
        try await Self.run(dynamicInfo: true, script: script) { h in
            let image = ConvTest.imageAttachment()
            try await h.sendAndWait("Hello there.", attachments: [image])
            #expect(h.records == ["user Hello there. +1 image", "system", "assistant stop Hi! How can I help?"], "\(h.records)")
            #expect(h.rows == ["user Hello there.", "assistant Hi! How can I help?"], "\(h.rows)")

            let users = Self.entries(h.store.tree) { if case .message(.user) = $0.body { true } else { false } }
            let user = try #require(users.first)
            guard case let .message(.user(message)) = user.body else { return }
            let blocks = message.content.blocks
            guard case let .image(stored)? = blocks.first else {
                Issue.record("no image block first: \(blocks)")
                return
            }
            #expect(stored.fd?.id == image.id.uuidString && stored.fd?.name == image.name)
            let file = try #require(stored.fd?.file)
            #expect(h.store.attachmentData(file) != nil, "the image is in the package")
            let context = blocks.compactMap { block -> String? in
                guard case let .text(text) = block, text.fd?.kind == KWWKProjectionBridge.contextBlockKind else { return nil }
                return text.text
            }
            #expect(context.count == 1 && context[0].hasPrefix(ConversationSystemPromptBuilder.contextSectionOpening), "\(context)")
            #expect(message.fd?.promptTimestamp?.isEmpty == false)

            let systems = Self.entries(h.store.tree) { if case .message(.system) = $0.body { true } else { false } }
            let system = try #require(systems.first)
            guard case let .message(.system(sections)) = system.body else { return }
            #expect(sections.sections?[KWWKProjectionBridge.SystemSection.runtimeInfo]?.stringValue?.isEmpty == false, "\(String(describing: sections.sections))")

            let reply = try #require(Self.replies(h.store.tree).last)
            #expect(reply.fd?.modelId == h.modelID && reply.api == KWWKModelFactory.completionsAPI)

            // The request: the context before the text, as today sends it.
            let body = try #require(h.script.bodies.first)
            let sentUser = try #require(KWWKBridgeTests.messages(body).last { $0["role"] as? String == "user" && "\($0["content"] ?? "")".contains("Hello there.") })
            #expect("\(sentUser["content"] ?? "")".contains(ConversationSystemPromptBuilder.contextSectionOpening))

            // The rows' attachment is the editor's, its image as it is sent (`withSendableImage`, as today's row keeps it).
            let rowAttachments = h.session.attachments(for: user.id)
            let sent = ConversationSession.withSendableImage(image)
            #expect(rowAttachments.map(\.objectId) == [image.id.uuidString] && rowAttachments.first?.imageRepresentation == sent.imageRepresentation)
            #expect(h.store.attachmentData(file) == sent.imageRepresentation)

            // A second turn: the sections are unchanged, so no new system record.
            try await h.sendAndWait("And again.")
            #expect(h.records == ["user Hello there. +1 image", "system", "assistant stop Hi! How can I help?", "user And again.", "assistant stop Sure."], "\(h.records)")

            let before = h.session.messages.map { "\($0.objectId) \($0.role.rawValue) \($0.document)" }
            await h.reopen()
            #expect(h.session.engine != nil)
            #expect(h.session.messages.map { "\($0.objectId) \($0.role.rawValue) \($0.document)" } == before)
            #expect(h.session.attachments(for: user.id).map(\.objectId) == [image.id.uuidString])

            let database = h.databaseRows
            #expect(database.messages == 0 && database.attachments == 0, "no message or attachment row in the database: \(database)")
        }
    }

    // MARK: Tools

    /// A call that asks first: approved, it runs; the reply with the call, its result (today's text and state in
    /// `details.fd`) and the next reply are written in order, and the rows show today's tool row.
    @Test @MainActor
    func `a tool turn: approval, the call, its result and the reply are written in order`() async throws {
        let script = Script([.stream(Script.calls([Call("call_notes", "private_notes", #"{"reason":"Read my notes"}"#)])), .stream(Script.text("Your notes say: secret."))])
        try await Self.run(tools: [PromptCacheTools.privateNotes], requiresConfirmation: true, script: script) { h in
            var cards = 0
            let gate = h.session.toolApprovalGate
            let approving = gate.pendingRequest.compactMap { $0 }.sink { request in
                cards += 1
                gate.resolve(request.id, with: .approve)
            }
            defer { approving.cancel() }
            try await h.sendAndWait("Read my notes.", tools: true)
            #expect(cards == 1)
            #expect(h.records == [
                "user Read my notes.", "system", "assistant toolUse  calls call_notes", "toolResult call_notes Secret notes.", "assistant stop Your notes say: secret.",
            ], "\(h.records)")
            let call = try #require(Self.replies(h.store.tree).first { $0.stopReason == "toolUse" })
            let group = try #require(call.fd?.toolCallGroup)
            let tool = try #require(h.session.messages.first { $0.role == .toolHint })
            #expect(tool.toolStatus.state == ToolCallState.succeeded && tool.toolStatus.name == "private_notes" && tool.toolStatus.message == "Secret notes.")
            #expect(h.session.decodeToolRequestFromToolMessage(tool)?.id == "call_notes" && h.session.toolCallGroup(of: tool) == group)
            #expect(h.rows == ["user Read my notes.", "toolHint ", "assistant Your notes say: secret."], "\(h.rows)")
            #expect(h.databaseRows.messages == 0)

            // The second request replays the call and its result.
            let second = try #require(h.script.bodies.count == 2 ? h.script.bodies[1] : nil)
            #expect(KWWKToolBridgeTests.toolTexts(second)["call_notes"] == "Secret notes.")
        }
    }

    // MARK: Interrupted Replies

    /// Stop mid-reply: what arrived is one record with stop reason "aborted", its thinking and text exactly as received,
    /// then today's hint. A reopened session shows it.
    @Test @MainActor
    func `stop mid-reply: one aborted record with exactly what arrived`() async throws {
        let first = [Script.chunk(["role": "assistant", "reasoning_content": "Let me think."]), Script.chunk(["content": "Hello"])]
        let script = Script([.held(first, then: [Script.chunk(["content": " world"]), Script.chunk([:], finish: "stop"), Script.done])])
        try await Self.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            let cancelled = InferenceUserCancellationError().localizedDescription
            #expect(h.records == ["user Say hello.", "assistant aborted thinking[Let me think.] Hello", "hint \(cancelled)"], "\(h.records)")
            let replies = Self.entries(h.store.tree) { Self.reply($0) != nil }
            #expect(replies.count == 1)
            #expect(h.rows == ["user Say hello.", "assistant Hello", "hint \(cancelled)"], "\(h.rows)")
            await h.reopen()
            #expect(h.rows == ["user Say hello.", "assistant Hello", "hint \(cancelled)"], "\(h.rows)")
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// The app going to the background mid-reply, then coming back: the session writes what arrived as the app goes. The
    /// app comes back at once, as the hosted app's other parts expect (DisplayLink, which animates the message list,
    /// stops at the background notification until the foreground one).
    @MainActor
    static func goToBackgroundAndBack() {
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    /// The app goes to the background mid-reply: what arrived is written at once as an aborted record. The reply then
    /// completes and replaces it in place: one reply, no extra branch.
    @Test @MainActor
    func `background mid-reply: written at once, then replaced by the reply that completes`() async throws {
        let first = [Script.chunk(["role": "assistant", "content": "Hello"])]
        let script = Script([.held(first, then: [Script.chunk(["content": " world"]), Script.chunk([:], finish: "stop"), Script.done])])
        try await Self.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            Self.goToBackgroundAndBack()
            try await ConvTest.waitUntil { h.records == ["user Say hello.", "assistant aborted Hello"] }
            let written = Set(h.store.tree.entries.filter { Self.reply($0) != nil }.map(\.id))
            // Again: the record is written again in its place.
            Self.goToBackgroundAndBack()
            try await ConvTest.waitUntil { Set(h.store.tree.entries.filter { Self.reply($0) != nil }.map(\.id)) != written }
            #expect(h.records == ["user Say hello.", "assistant aborted Hello"], "\(h.records)")
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(h.records == ["user Say hello.", "assistant stop Hello world"], "\(h.records)")
            let tree = h.store.tree
            let live = tree.entries.filter { !$0.isErased && Self.reply($0) != nil }
            #expect(live.count == 1, "one reply in the whole file: \(live.map(Self.describe))")
            let user = try #require(tree.activePath.first { if case .message(.user) = $0.body { true } else { false } })
            #expect(tree.children(of: user.id).filter { !$0.isErased }.count == 1, "no extra branch under the message")
            #expect(h.rows == ["user Say hello.", "assistant Hello world"], "\(h.rows)")
        }
    }

    /// The app goes to the background mid-reply and the user then stops it: still one aborted record.
    @Test @MainActor
    func `background then stop: one aborted record`() async throws {
        let script = Script([.held([Script.chunk(["role": "assistant", "content": "Hello"])], then: [Script.chunk([:], finish: "stop"), Script.done])])
        try await Self.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            Self.goToBackgroundAndBack()
            try await ConvTest.waitUntil { h.records == ["user Say hello.", "assistant aborted Hello"] }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            let cancelled = InferenceUserCancellationError().localizedDescription
            #expect(h.records == ["user Say hello.", "assistant aborted Hello", "hint \(cancelled)"], "\(h.records)")
            #expect(h.store.tree.entries.filter { !$0.isErased && Self.reply($0) != nil }.count == 1)
        }
    }

    /// FlowDown sends a request once (`KWWKModelFactory.providerAttempts`), so kwwk does not ask again; the session still
    /// handles kwwk asking again (`streamRewind`), and the runs of the tests below allow one more attempt to cover it.
    /// Returns what puts the run back.
    @MainActor
    static func allowingOneRetry() -> @MainActor () -> Void {
        let original = FDConvSession.runAgent
        FDConvSession.runAgent = { agent in
            agent.maxProviderAttempts = 2
            try await agent.continue()
        }
        return { FDConvSession.runAgent = original }
    }

    /// The connection drops before anything arrives: today's error at once, after one request (kwwk's default would ask
    /// again for over a minute before the error shows).
    @Test @MainActor
    func `a dropped connection is not asked again: one request, the error at once`() async throws {
        let script = Script([.lost([]), .stream(Script.text("Never sent."))])
        try await Self.run(script: script) { h in
            try await h.sendAndWait("Say hello.")
            #expect(h.script.bodies.count == 1, "not asked again")
            let records = h.records
            #expect(records.count == 2 && records.first == "user Say hello." && records.last?.hasPrefix("assistant error ") == true, "\(records)")
            let row = try #require(h.session.messages.last)
            #expect(row.role == .assistant && ReplyErrorDocument.description(in: row.document) != nil, "\(row.document)")
        }
    }

    /// kwwk asks again after the connection dropped mid-reply (`streamRewind`): the half that arrived is dropped and
    /// never written; the reply asked for again is the one reply.
    @Test @MainActor
    func `kwwk asks again mid-reply: the half that arrived is never written`() async throws {
        let restore = Self.allowingOneRetry()
        defer { restore() }
        let script = Script([.lost([Script.chunk(["role": "assistant", "content": "Hel"])]), .stream(Script.text("Hello world"))])
        try await Self.run(script: script) { h in
            try await h.sendAndWait("Say hello.")
            #expect(h.script.bodies.count == 2, "kwwk asked again")
            #expect(h.records == ["user Say hello.", "assistant stop Hello world"], "\(h.records)")
            #expect(h.store.tree.entries.filter { Self.reply($0) != nil }.count == 1, "nothing else was ever written for the reply")
            #expect(h.rows == ["user Say hello.", "assistant Hello world"], "\(h.rows)")
            #expect(h.databaseRows.messages == 0)
        }
    }

    /// The app went to the background mid-reply (what arrived is written), then the connection dropped and kwwk asked
    /// again: the reply asked for again replaces the record in place. One reply under the message, no reply under the
    /// half, and a reopened session shows the one.
    @Test @MainActor
    func `kwwk asks again after a background write: the reply replaces it in place`() async throws {
        let restore = Self.allowingOneRetry()
        defer { restore() }
        let script = Script([.heldThenLost([Script.chunk(["role": "assistant", "content": "Hello"])]), .stream(Script.text("Hello world"))])
        try await Self.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            Self.goToBackgroundAndBack()
            try await ConvTest.waitUntil { h.records == ["user Say hello.", "assistant aborted Hello"] }
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(h.script.bodies.count == 2, "kwwk asked again")
            #expect(h.records == ["user Say hello.", "assistant stop Hello world"], "\(h.records)")
            let tree = h.store.tree
            let live = tree.entries.filter { !$0.isErased && Self.reply($0) != nil }
            #expect(live.count == 1, "one reply in the whole file: \(live.map(Self.describe))")
            let user = try #require(tree.activePath.first { if case .message(.user) = $0.body { true } else { false } })
            #expect(tree.children(of: user.id).filter { !$0.isErased }.count == 1, "no extra branch under the message")
            #expect(h.rows == ["user Say hello.", "assistant Hello world"], "\(h.rows)")
            await h.reopen()
            #expect(h.rows == ["user Say hello.", "assistant Hello world"], "\(h.rows)")
        }
    }

    /// The same, but the request asked again fails before anything arrives: the half written as the app went to the
    /// background is erased (it was dropped), and the error follows the message.
    @Test @MainActor
    func `kwwk asks again after a background write and nothing arrives: the half is erased`() async throws {
        let restore = Self.allowingOneRetry()
        defer { restore() }
        let script = Script([
            .heldThenLost([Script.chunk(["role": "assistant", "content": "Hello"])]),
            .status(400, #"{"error":{"message":"Bad request from the scripted model."}}"#),
        ])
        try await Self.run(script: script) { h in
            let finished = h.send("Say hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            Self.goToBackgroundAndBack()
            try await ConvTest.waitUntil { h.records == ["user Say hello.", "assistant aborted Hello"] }
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(h.script.bodies.count == 2, "kwwk asked again")
            let records = h.records
            #expect(records.count == 2 && records.first == "user Say hello." && records.last?.hasPrefix("assistant error ") == true, "\(records)")
            let live = h.store.tree.entries.filter { !$0.isErased && Self.reply($0) != nil }
            #expect(live.count == 1 && live.first.flatMap(Self.reply)?.stopReason == "error", "\(live.map(Self.describe))")
        }
    }

    // MARK: Overlapping Sends

    /// A send while another is in progress (a link sending as the composer does, a double tap): the first stops, its
    /// half and the stop hint are written, then the second is sent and answered. Each run writes its own records.
    @Test @MainActor
    func `a send during a send: the first stops, then the second runs`() async throws {
        let script = Script([
            .held([Script.chunk(["role": "assistant", "content": "Hello"])], then: [Script.chunk([:], finish: "stop"), Script.done]),
            .stream(Script.text("Second reply.")),
        ])
        try await Self.run(script: script) { h in
            let first = h.send("First.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
            let second = h.send("Second.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { first.value && second.value }
            let cancelled = InferenceUserCancellationError().localizedDescription
            #expect(
                h.records == ["user First.", "assistant aborted Hello", "hint \(cancelled)", "user Second.", "assistant stop Second reply."],
                "\(h.records)",
            )
            #expect(h.rows == ["user First.", "assistant Hello", "hint \(cancelled)", "user Second.", "assistant Second reply."], "\(h.rows)")
            #expect(h.script.bodies.count == 2)
            #expect(h.session.currentTask == nil)
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)
        }
    }

    /// Two sends at once: the first is stopped before it starts, so nothing of it is written or sent; its message goes
    /// back to the composer. The second is sent.
    @Test @MainActor
    func `two sends at once: the first is not sent and goes back to the composer`() async throws {
        try await Self.run(script: Script([.stream(Script.text("Second reply."))])) { h in
            let id = h.conversation.id
            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            let first = h.send("First.")
            let second = h.send("Second.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { first.value && second.value }
            #expect(h.records == ["user Second.", "assistant stop Second reply."], "\(h.records)")
            #expect(h.script.bodies.count == 1)
            #expect(h.session.currentTask == nil)
            try await ConvTest.waitUntil { ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "First." }
        }
    }

    // MARK: Errors

    /// The model answers with an error: today's error reply is written (stop reason "error", the description in
    /// `errorMessage`), and the row shows today's error document.
    @Test @MainActor
    func `an error: today's error record`() async throws {
        let script = Script([.status(400, #"{"error":{"message":"Bad request from the scripted model."}}"#)])
        try await Self.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let records = h.records
            #expect(records.count == 2 && records.first == "user Hello." && records.last?.hasPrefix("assistant error ") == true, "\(records)")
            let reply = try #require(Self.replies(h.store.tree).last)
            #expect(reply.stopReason == "error" && reply.errorMessage?.isEmpty == false)
            let row = try #require(h.session.messages.last)
            #expect(row.role == .assistant && ReplyErrorDocument.description(in: row.document) != nil, "\(row.document)")
            #expect(h.script.bodies.count == 1, "no retry for a 400")
        }
    }

    /// The run throws after part of the reply arrived: what arrived is written first, then the error under it, in the
    /// order an error the model sends gets.
    @Test @MainActor
    func `a run that throws mid-reply: the half first, then the error`() async throws {
        struct Broken: LocalizedError { var errorDescription: String? { "The run broke." } }
        final class Running: @unchecked Sendable {
            var agent: Agent?
            var task: Task<Void, Error>?
        }
        let script = Script([.held([Script.chunk(["role": "assistant", "content": "Hello"])], then: [Script.chunk([:], finish: "stop"), Script.done])])
        try await Self.run(script: script) { h in
            let running = Running()
            let original = FDConvSession.runAgent
            FDConvSession.runAgent = { agent in
                running.agent = agent
                running.task = Task { try await agent.continue() }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.messages.contains { $0.role == .assistant && $0.document == "Hello" } }
                throw Broken()
            }
            defer { FDConvSession.runAgent = original }
            try await h.sendAndWait("Say hello.")
            running.agent?.abort()
            h.script.release()
            _ = await running.task?.result
            let records = h.records
            #expect(records.count == 3 && records.prefix(2) == ["user Say hello.", "assistant aborted Hello"], "\(records)")
            #expect(records.last?.hasPrefix("assistant error ") == true, "\(records)")
            #expect(Self.replies(h.store.tree).last?.errorMessage == "The run broke.")
            #expect(h.store.tree.entries.filter { !$0.isErased && Self.reply($0) != nil }.count == 2)
        }
    }

    /// The user's message cannot be written (the file refuses it): nothing is sent, a red error row says why, and the
    /// message is back in the composer. It is not kept: the next send that works shows the file without it.
    @Test @MainActor
    func `the message cannot be written: not sent, an error row, back in the composer`() async throws {
        try await Self.run(script: Script([])) { h in
            let id = h.conversation.id
            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            let file = h.store.jsonlURL
            let manager = FileManager.default
            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
            let finished = h.send("Hello.")
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            #expect(h.script.bodies.isEmpty, "nothing was sent")
            #expect(h.records.isEmpty, "\(h.records)")
            let row = try #require(h.session.messages.last)
            #expect(h.session.messages.count == 1 && row.role == .assistant && ReplyErrorDocument.description(in: row.document) != nil, "\(h.rows)")
            try await ConvTest.waitUntil { ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "Hello." }
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)

            try await h.sendAndWait("Hello.")
            #expect(h.records == ["user Hello.", "assistant stop Done."], "\(h.records)")
            #expect(h.rows == ["user Hello.", "assistant Done."], "\(h.rows)")
        }
    }

    /// A file of the message cannot be stored: the same, the file back in the composer with the text.
    @Test @MainActor
    func `an attachment cannot be stored: not sent, an error row, back in the composer`() async throws {
        try await Self.run(script: Script([])) { h in
            let id = h.conversation.id
            ConversationManager.shared.setRichEditorObject(identifier: id, nil)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            let folder = ConversationPackage.attachmentURL(package: h.store.packageURL, fileName: "x").deletingLastPathComponent()
            let manager = FileManager.default
            try? manager.removeItem(at: folder)
            #expect(manager.createFile(atPath: folder.path, contents: Data()), "a file where the attachments folder goes")
            defer { try? manager.removeItem(at: folder) }
            let finished = h.send("Look.", attachments: [ConvTest.imageAttachment()])
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            #expect(h.script.bodies.isEmpty, "nothing was sent")
            #expect(h.records.isEmpty, "\(h.records)")
            let row = try #require(h.session.messages.last)
            #expect(h.session.messages.count == 1 && row.role == .assistant && ReplyErrorDocument.description(in: row.document) != nil, "\(h.rows)")
            try await ConvTest.waitUntil {
                let object = ConversationManager.shared.getRichEditorObject(identifier: id)
                return object?.text == "Look." && object?.attachments.count == 1
            }
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)
        }
    }

    // MARK: Rows Other Features Add

    /// The system prompt, a hint, and an assistant row made empty and filled in later (compression): written to the
    /// file, the filled row once and whole when it is done (`finishFilling`, review item 12; no `save()` while it is
    /// filled in writes it, however often it finds it unchanged), and none to the database.
    @Test @MainActor
    func `rows other features add go to the file`() async throws {
        try await Self.run(script: Script([])) { h in
            h.session.prepareSystemPrompt()
            h.session.appendNewMessage(role: .hint) { $0.update(\.document, to: "A hint.") }
            #expect(h.records == ["system", "hint A hint."], "\(h.records)")

            let summary = h.session.appendNewMessage(role: .assistant)
            h.session.save()
            summary.update(\.document, to: "Part one")
            h.session.save()
            h.session.save()
            summary.update(\.document, to: "Part one, part two.")
            h.session.save()
            h.session.save()
            h.session.save()
            #expect(h.records == ["system", "hint A hint."], "not written while it is being filled in")
            h.engine.finishFilling(summary)
            #expect(h.records == ["system", "hint A hint.", "assistant stop Part one, part two."], "\(h.records)")
            h.session.save()
            #expect(h.records.count == 3)

            let user = h.session.appendNewMessage(role: .user) { $0.update(\.document, to: "From a shortcut.") }
            h.session.addAttachments([ConvTest.textAttachment()], to: user)
            h.session.save()
            #expect(h.records.last == "user From a shortcut.")
            #expect(h.databaseRows.messages == 0 && h.databaseRows.attachments == 0)
            await h.reopen()
            #expect(h.rows.contains("user From a shortcut.") && h.session.attachments(for: user.objectId).count == 1)
        }
    }

    // MARK: Seed Conversations

    /// Every seed conversation opened on the 6.0 path shows the rows today shows (`refreshContentsFromDatabase` on the
    /// database rows): the same ids, roles, texts, thinking, tool rows, metadata and attachments in order, leaving out
    /// today's assistant rows with no text and no thinking (the view shows nothing for them; the file keeps their calls
    /// in a reply that makes no row). Known differences: a tool row without a group whose output was empty keeps the text
    /// it is sent with (the converter's "Tool executed successfully with no output") as `model_output`; the times of
    /// previous versions are whole milliseconds and their ids are the file's (lowercase); a webSearch row's `toolStatus`
    /// name is its call's (the converter names the result after the call), which nothing reads for a webSearch row (the
    /// view shows its `webSearchStatus`).
    @Test @MainActor
    func `seed conversations: the rows built from the file are today's rows`() async throws {
        let fixture = try await ConversationFixtureTests.openSeed()
        defer {
            fixture.reader.close()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        let reader = fixture.reader
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-session-seed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = String(localized: "Empty message.")
        var compared = 0
        var rows = 0
        var knownDifferences = 0
        var hidden = 0
        var searchNames = 0
        var mismatches: [String] = []
        for id in try reader.legacyConversationIdentifiers() {
            guard let snapshot = try reader.legacyConversationSnapshot(identifier: id), !snapshot.conversation.removed else { continue }
            let store = try FDConvStore.open(conversationId: id, creation: snapshot.conversation.creation, root: root, storage: reader)
            let built = FDConvDisplayRows.rows(of: store.tree, conversationId: id, emptyMessage: empty, attachmentData: store.attachmentData)
            var today = Self.todayRows(reader, conversation: id, emptyMessage: empty)
            let shown = today.messages.filter { !($0.role == .assistant && $0.document.isEmpty && $0.reasoningContent.isEmpty) }
            hidden += today.messages.count - shown.count
            today.messages = shown
            compared += 1
            rows += today.messages.count
            let title = snapshot.conversation.title
            // Only these 3 seed conversations have legacy attachment_holder user rows, which 6.0 folds onto their
            // owning assistant or toolHint rows (removing fake right-side bubbles and "Received an image" placeholders).
            // All other 26 seed conversations stay 100% strictly identical to today's rows.
            let holderSeeds: Set<String> = ["Seed parallel-tools", "Seed generated-image", "Seed legacy-tool-rows"]
            if holderSeeds.contains(title) {
                let holderIds = Set(today.messages.compactMap { row -> String? in
                    guard row.role == .user, Self.metadata(row)["attachment_holder"] as? Bool == true else { return nil }
                    return row.objectId
                })
                #expect(!holderIds.isEmpty, "\(title): expected legacy holder rows in seed")
                #expect(built.messages.allSatisfy { Self.metadata($0)["attachment_holder"] as? Bool != true }, "\(title): no holder user rows left")
                #expect(built.messages.allSatisfy { !LegacyConversationConverter.isGeneratedImagePlaceholder($0.document) }, "\(title): no placeholder text left")
                let expectedNonHolder = today.messages.filter { !holderIds.contains($0.objectId) }
                #expect(built.messages.count == expectedNonHolder.count, "\(title): \(built.messages.count) vs \(expectedNonHolder.count)")
                for (new, old) in zip(built.messages, expectedNonHolder) {
                    #expect(new.objectId.lowercased() == old.objectId.lowercased() && new.role == old.role, "\(title): \(new.role) vs \(old.role)")
                    if old.role == .assistant, LegacyConversationConverter.isGeneratedImagePlaceholder(old.document) {
                        #expect(new.document.isEmpty, "\(title): cleared generated-image placeholder")
                    } else {
                        #expect(new.document == old.document, "\(title): \(new.document) vs \(old.document)")
                    }
                }
                let expectedFiles = today.attachments.values.flatMap { $0 }.map(Self.describe).sorted()
                let builtFiles = built.attachments.values.flatMap { $0 }.map(Self.describe).sorted()
                #expect(builtFiles == expectedFiles, "\(title): migrated attachments match byte for byte")
                let attachedRoles = Set(built.attachments.keys.compactMap { id in built.messages.first { $0.objectId == id }?.role })
                if title == "Seed generated-image" {
                    #expect(attachedRoles == [.assistant], "\(title): generated images attach to assistant rows")
                } else {
                    #expect(attachedRoles == [.toolHint], "\(title): tool images attach to toolHint rows")
                }
                continue
            }
            guard built.messages.count == today.messages.count else {
                mismatches.append("\(title): \(built.messages.count) rows, today \(today.messages.count): \(built.messages.map(Self.describe)) vs \(today.messages.map(Self.describe))")
                continue
            }
            for (new, old) in zip(built.messages, today.messages) {
                let label = "\(title) \(old.role.rawValue) \(old.objectId)"
                var differences: [String] = []
                if new.objectId.lowercased() != old.objectId.lowercased() { differences.append("id \(new.objectId)") }
                if new.role != old.role { differences.append("role \(new.role.rawValue)") }
                if new.document != old.document { differences.append("document \(new.document.debugDescription) vs \(old.document.debugDescription)") }
                if new.reasoningContent != old.reasoningContent { differences.append("reasoning") }
                if abs(new.thinkingDuration - old.thinkingDuration) > 0.001 { differences.append("thinking duration \(new.thinkingDuration) vs \(old.thinkingDuration)") }
                if new.isThinkingFold != old.isThinkingFold { differences.append("thinking fold") }
                if old.role == .toolHint {
                    if new.toolStatus.name != old.toolStatus.name || new.toolStatus.state != old.toolStatus.state || new.toolStatus.message != old.toolStatus.message {
                        differences.append("tool status \(new.toolStatus) vs \(old.toolStatus)")
                    }
                }
                if old.role == .webSearch, new.toolStatus.name != old.toolStatus.name { searchNames += 1 }
                if old.role == .webSearch, Self.searchJSON(new.webSearchStatus) != Self.searchJSON(old.webSearchStatus) { differences.append("web search status") }
                var newMetadata = Self.versionsInWholeMilliseconds(Self.metadata(new))
                let oldMetadata = Self.versionsInWholeMilliseconds(Self.metadata(old))
                if oldMetadata[FDConvDisplayRows.Key.modelOutput] == nil, oldMetadata[FDConvDisplayRows.Key.toolCallGroup] == nil,
                   newMetadata[FDConvDisplayRows.Key.modelOutput] as? String == LegacyConversationConverter.LegacyText.emptyToolOutput
                {
                    newMetadata[FDConvDisplayRows.Key.modelOutput] = nil
                    knownDifferences += 1
                }
                if !NSDictionary(dictionary: newMetadata).isEqual(to: oldMetadata) { differences.append("metadata \(newMetadata) vs \(oldMetadata)") }
                let newFiles = (built.attachments[new.objectId] ?? []).map(Self.describe)
                let oldFiles = (today.attachments[old.objectId] ?? []).map(Self.describe)
                if newFiles != oldFiles { differences.append("attachments \(newFiles) vs \(oldFiles)") }
                if !differences.isEmpty { mismatches.append("\(label): " + differences.joined(separator: "; ")) }
            }
        }
        for mismatch in mismatches { Issue.record(Comment(rawValue: mismatch)) }
        #expect(compared == 29, "29 seed conversations that are not deleted")
        FDConv.report(
            "fdconv seed rows: \(compared) conversations, \(rows) rows compared, \(mismatches.count) mismatching, \(hidden) empty assistant rows left out, "
                + "\(knownDifferences) empty ungrouped tool outputs kept as sent, \(searchNames) web search rows named after their call"
        )
    }

    /// Today's rows of a conversation: `refreshContentsFromDatabase(sanitizeInterrupted: true)` on the database rows.
    static func todayRows(_ reader: any LegacyDatabaseReading, conversation id: String, emptyMessage: String) -> FDConvDisplayRows.Rows {
        var rows = FDConvDisplayRows.Rows()
        for message in reader.listMessages(within: id) {
            let list = reader.attachment(for: message.objectId)
            if !list.isEmpty { rows.attachments[message.objectId] = list }
            if !message.reasoningContent.isEmpty, message.document.nilIfEmpty == nil { message.update(\.document, to: emptyMessage) }
            if message.role == .toolHint, message.toolStatus.state == 0 {
                var status = message.toolStatus
                status.state = 2
                status.message = String(localized: "Tool call was interrupted.")
                message.update(\.toolStatus, to: status)
                var metadata = Self.metadata(message)
                metadata[FDConvDisplayRows.Key.modelOutput] = ConversationSession.interruptedToolCallModelText
                message.update(\.metadata, to: try? JSONSerialization.data(withJSONObject: metadata))
            }
            rows.messages.append(message)
        }
        return rows
    }

    /// The previous versions with lowercase ids and times rounded to whole milliseconds (as the file keeps them).
    static func versionsInWholeMilliseconds(_ metadata: [String: Any]) -> [String: Any] {
        func milliseconds(_ value: Any?) -> Any? {
            guard let value else { return nil }
            let number = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
            return number.map { $0.rounded() } ?? value
        }
        var copy = metadata
        if let created = copy[FDConvDisplayRows.Key.versionCreatedAt] { copy[FDConvDisplayRows.Key.versionCreatedAt] = milliseconds(created) }
        if let versions = copy[FDConvDisplayRows.Key.previousVersions] as? [[String: Any]] {
            copy[FDConvDisplayRows.Key.previousVersions] = versions.map { version -> [String: Any] in
                var version = version
                if let id = version["id"] as? String { version["id"] = id.lowercased() }
                version["createdAt"] = milliseconds(version["createdAt"])
                return version
            }
        }
        return copy
    }

    static func metadata(_ row: Row) -> [String: Any] {
        row.metadata.flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) as? [String: Any] } ?? [:]
    }

    static func searchJSON(_ status: Row.WebSearchStatus) -> Data {
        var copy = status
        copy.id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(copy)) ?? Data()
    }

    static func describe(_ attachment: Attachment) -> String {
        [
            attachment.objectId.lowercased(), attachment.type, attachment.name, attachment.storageSuffix,
            ConversationAttachmentFile.sha256Hex(attachment.previewImageData), ConversationAttachmentFile.sha256Hex(attachment.imageRepresentation),
            ConversationAttachmentFile.sha256Hex(Data(attachment.representedDocument.utf8)),
        ].joined(separator: " ")
    }
}
