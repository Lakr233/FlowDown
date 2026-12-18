@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// What the PM's simulator retest of commit 7 against DeepSeek found (commit 8 addendum): Compress to New Chat from the
/// menu's background task, deleting the version shown, the overflow decision of both paths for a small context with
/// tools, and a reply cut short by a crash.
@Suite(.serialized, .globalAppState)
struct FDConvRetestTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias A = FDConvActionsTests
    typealias Script = FDConvSessionTests.Script

    // MARK: A3: Compress To New Chat

    /// The menu runs Compress to New Chat in a background task. The new conversation, its session (on the 6.0 path its
    /// file) and its rows are made on the main thread, the summary streams into its row there, and it is written once,
    /// whole: on the 6.0 path to the file, with the switch off to the database as today.
    @Test @MainActor
    func `compress from a background task makes the conversation on the main thread and writes the summary once`() async throws {
        final class Box: @unchecked Sendable {
            var continuation: AsyncThrowingStream<ChatResponseChunk, Error>.Continuation?
            var created: Conversation.ID?
            var createdOnMain: Bool?
            var outcome: Result<Conversation.ID, Error>?
        }
        let box = Box()
        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { box.continuation = $0 })
        })
        let guide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = guide }
        try await S.run(script: Script([])) { h in
            try await h.sendAndWait("Hello.")
            let source = h.conversation.id
            let model = h.modelID
            /// Compresses as the menu does, from a detached task, and streams `summary` into the new conversation.
            @MainActor func compress(_ summary: [String]) async throws -> (id: Conversation.ID, session: ConversationSession) {
                box.continuation = nil
                box.created = nil
                box.outcome = nil
                Task.detached {
                    ConversationManager.shared.compressConversation(identifier: source, model: model, onConversationCreated: { id in
                        box.createdOnMain = Thread.isMainThread
                        box.created = id
                    }, completion: { box.outcome = $0 })
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { box.created != nil && box.continuation != nil }
                let id = try #require(box.created)
                let session = try #require(ConversationSessionManager.shared.cachedSession(for: id))
                for part in summary {
                    box.continuation?.yield(.text(part))
                    try await Task.sleep(for: .milliseconds(20))
                }
                box.continuation?.finish()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { box.outcome != nil }
                #expect((try? box.outcome?.get()) == id)
                #expect(box.createdOnMain == true)
                return (id, session)
            }

            try await ConvTest.withChatService(spy) {
                let file = try await compress(["Summary", " of the chat."])
                defer { ConversationManager.shared.deleteConversation(identifier: file.id) }
                let store = try #require(file.session.engine?.store)
                #expect(S.records(store.tree).filter { $0.hasPrefix("assistant") } == ["assistant stop Summary of the chat."], "\(S.records(store.tree))")
                #expect(S.records(store.tree).contains { $0.hasPrefix("hint ") })
                #expect(sdb.listMessages(within: file.id).isEmpty)

                let original = ConversationSessionManager.usesConversationFile
                ConversationSessionManager.usesConversationFile = { false }
                defer { ConversationSessionManager.usesConversationFile = original }
                let today = try await compress(["Second", " summary."])
                defer { ConversationManager.shared.deleteConversation(identifier: today.id) }
                #expect(today.session.engine == nil)
                let rows = sdb.listMessages(within: today.id)
                #expect(rows.filter { $0.role == .assistant }.map(\.document) == ["Second summary."], "\(rows.map(\.document))")
                #expect(rows.filter { $0.role == .hint }.count == 1)
            }
        }
    }

    // MARK: A1: Deleting The Version Shown

    /// The system records of the active branch's file that are not erased.
    static func systemRecords(_ tree: ConversationTree) -> Int {
        tree.entries.filter { entry in
            guard !entry.isErased, case .message(.system(_)) = entry.body else { return false }
            return true
        }.count
    }

    /// Three versions of a reply with Dynamic System Info on: each retry writes a system record of its own under the
    /// message (the branch up to the message records no sections), and its reply below it. Deleting the version shown
    /// opens the newest remaining one with the switcher (2 versions), in the session and from the file after a reopen;
    /// deleting down to one leaves no switcher; the next turn's request is valid.
    @Test @MainActor
    func `deleting the version shown opens a remaining one, with the switcher, also after a reopen`() async throws {
        let script = Script([.stream(Script.text("First.")), .stream(Script.text("Second.")), .stream(Script.text("Third.")), .stream(Script.text("Next."))])
        try await S.run(dynamicInfo: true, script: script) { h in
            try await h.sendAndWait("Hello.")
            h.session.retry(byClearAfter: try A.row(h, "assistant First.").objectId)
            try await A.waitIdle(h)
            h.session.retry(byClearAfter: try A.row(h, "assistant Second.").objectId)
            try await A.waitIdle(h)
            #expect(try A.versions(h, "assistant Third.").sorted() == ["First.", "Second."])
            #expect(Self.systemRecords(h.store.tree) == 3, "each retry wrote a system record: \(S.records(h.store.tree))")

            @MainActor func replies() -> [String] { h.rows.filter { $0.hasPrefix("assistant") } }
            h.session.delete(messageIdentifier: try A.row(h, "assistant Third.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant Third.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.") == ["First."])
            #expect(Self.systemRecords(h.store.tree) == 2, "the deleted version's system record goes with it: \(S.records(h.store.tree))")
            await h.reopen()
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.") == ["First."])
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            // The other version chosen, then deleted: the one left shows, without a switcher.
            let first = try #require(h.session.previousVersions(of: try A.row(h, "assistant Second.")).first)
            h.session.restorePreviousVersion(id: first.id, for: try A.row(h, "assistant Second.").objectId)
            try await ConvTest.waitUntil { h.rows.contains("assistant First.") }
            h.session.delete(messageIdentifier: try A.row(h, "assistant First.").objectId)
            try await ConvTest.waitUntil { !h.rows.contains("assistant First.") }
            try await A.waitIdle(h)
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.").isEmpty)
            await h.reopen()
            #expect(replies() == ["assistant Second."], "\(h.rows)")
            #expect(try A.versions(h, "assistant Second.").isEmpty)
            #expect(FDConv.piLastLinePath(h.store.tree) == FDConv.livePath(h.store.tree))

            try await h.sendAndWait("Go on.")
            let body = try #require(h.script.bodies.last)
            #expect(FDConvReviewTests.wireProblems(body).isEmpty, "\(FDConvReviewTests.wireProblems(body))")
            #expect(A.userTexts(body).count == 2 && FDConvCoverageTests.assistantTexts(body) == ["Second."], "\(FDConvCoverageTests.assistantTexts(body))")
        }
    }

    // MARK: A2: What Today's Path Keeps Of A Reply Cut Short

    /// What today's path keeps of a reply streaming when the app stops at that moment (what a crash leaves): the reply's
    /// row is saved empty when the reply starts, and its text and thinking only once the request's stream ends, so the
    /// database holds an empty reply, which shows nothing when the conversation opens again; the text received is lost.
    /// The 6.0 path keeps it instead (the draft, `FDConvStreamingTests`), as the stopped reply the stop button leaves.
    /// Today's path changes its rows on the task that runs the reply, so the test reads them only where that task
    /// announces them. Not in `FDConvStreamingTests`, which runs under Thread Sanitizer: today's path changes its rows
    /// off the main thread by design, which the sanitizer reports.
    @Test @MainActor
    func `today's path keeps nothing of a reply streaming when the app stops then`() async throws {
        let manager = ModelManager.shared
        let model = PromptCacheHarness.makeModel(identifier: "unit/stream-model", capabilities: [])
        manager.insertCloudModel(model)
        defer { manager.removeCloudModel(identifier: model.id) }
        let gate = FDConvStreamingTests.Gate()
        let service = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                continuation.yield(.text("Partial"))
                Task {
                    await gate.wait()
                    continuation.yield(.text(" answer."))
                    continuation.finish()
                }
            })
        })
        try await ConvTest.withSession(modelID: model.id, shouldAutoRename: false, setChatModel: true) { conversation, session in
            #expect(session.engine == nil)
            let shown = FDConvStreamingTests.Latch()
            let watching = session.messagesDidChange.sink { rows, _ in
                if rows.contains(where: { $0.role == .assistant && $0.document == "Partial" }) { shown.set() }
            }
            defer { watching.cancel() }
            try await ConvTest.withChatService(service) {
                let finished = FDConvStreamingTests.Latch()
                session.doInfere(modelID: model.id, inputObject: .init(text: "Tell me more.")) { finished.set() }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { shown.value }
                let stored = sdb.listMessages(within: conversation.id)
                #expect(stored.contains { $0.role == .user && $0.document == "Tell me more." })
                let replies = stored.filter { $0.role == .assistant }
                #expect(replies.count == 1 && replies.allSatisfy { $0.document.isEmpty && $0.reasoningContent.isEmpty }, "\(replies.map(\.document))")
                gate.open()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                let saved = sdb.listMessages(within: conversation.id).filter { $0.role == .assistant }
                #expect(saved.map(\.document) == ["Partial answer."], "\(saved.map(\.document))")
            }
        }
    }

    // MARK: A4: Overflow Parity

    typealias P = FDConvPromptCacheTests

    /// What a path did with the last message of a conversation on a 4k model with tools.
    struct Outcome: Equatable, CustomStringConvertible {
        /// The last message's request went out.
        var sent = false
        /// The error its turn ended with.
        var error: String?
        /// The hints written in the conversation.
        var hints: [String] = []
        /// Its request left out the first message.
        var leftOutFirst = false
        /// Its request held the attached file.
        var sentFile = false
        var description: String { "sent \(sent), error \(error ?? "none"), hints \(hints), left out the first \(leftOutFirst), file \(sentFile)" }
    }

    static let fileText = "Quarterly report."

    /// One tool set for every request of these tests, on both paths, so both offer the very same definitions.
    static let toolSet = ModelToolSet(tools: PromptCacheTools.all)

    /// A text file of `words` words.
    static func file(words: Int) -> RichEditorView.Object.Attachment {
        RichEditorView.Object.Attachment(
            type: .text, name: "report.txt", previewImage: .init(), imageRepresentation: .init(),
            textRepresentation: fileText + "\n" + String(repeating: "word ", count: words), storageSuffix: UUID().uuidString,
        )
    }

    /// "Fill" and `words` more words: each " word" is one token of the estimate.
    static func fill(_ words: Int) -> String { "Fill" + String(repeating: " word", count: words) }

    static func outcome(_ wire: Data?, earlier: [String], error: String?, hints: [String]) -> Outcome {
        let texts = wire.map(A.userTexts) ?? []
        return Outcome(
            sent: wire != nil, error: error, hints: hints,
            leftOutFirst: wire != nil && !earlier.isEmpty && !texts.contains { $0.contains(earlier[0]) },
            sentFile: texts.contains { $0.contains(fileText) },
        )
    }

    /// Today's path: `earlier` sent and answered, then `last` (with `attachments`). Also the last message's request.
    @MainActor
    static func today(_ earlier: [String], _ last: String, attachments: [RichEditorView.Object.Attachment] = [], tools: Bool = true) async throws -> (Outcome, ChatRequestBody?) {
        var result: (Outcome, ChatRequestBody?) = (Outcome(), nil)
        try await PromptCacheHarness.run(context: .short_4k, capabilities: [], tools: PromptCacheTools.all) { h in
            ModelToolsManager.shared.toolSetProvider = { Self.toolSet }
            for text in earlier { try await h.send(text, tools: tools, replies: [[.text("Answer to \(text)")]]) }
            let request = try await h.send(last, attachments: attachments, tools: tools, replies: []).last
            let row = h.session.messages.last { $0.role == .assistant }
            let error = row.flatMap { ReplyErrorDocument.description(in: $0.document) }
            result = (Self.outcome(request?.wire, earlier: earlier, error: error, hints: h.hints), request?.body)
        }
        return result
    }

    /// The 6.0 path, the same conversation on the same kind of model.
    @MainActor
    static func onFile(_ earlier: [String], _ last: String, attachments: [RichEditorView.Object.Attachment] = [], tools: Bool = true) async throws -> Outcome {
        var result = Outcome()
        let script = Script(earlier.map { Script.Reply.stream(Script.text("Answer to \($0)")) } + [.stream(Script.text("OK"))])
        try await S.run(tools: PromptCacheTools.all, capabilities: [.tool], context: .short_4k, script: script) { h in
            ModelToolsManager.shared.toolSetProvider = { Self.toolSet }
            for text in earlier { try await h.sendAndWait(text, tools: tools) }
            let before = h.script.bodies.count
            try await h.sendAndWait(last, attachments: attachments, tools: tools)
            let wire = h.script.bodies.count > before ? h.script.bodies.last : nil
            let row = h.session.messages.last { $0.role == .assistant }
            let error = row.flatMap { ReplyErrorDocument.description(in: $0.document) }
            result = Self.outcome(wire, earlier: earlier, error: error, hints: P.hints(h))
        }
        return result
    }

    /// Today's estimate (`calculateEstimateTokensUsingCommonEncoder`) of a request's messages, without its tools.
    static func estimate(_ body: ChatRequestBody) async throws -> Int {
        try await ConvTest.runOffMain { ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: body.messages, tools: [], includingReasoning: false) }
    }

    /// What the tools add to today's estimate, over `samples` counts. It is not one number: the estimate writes the tools
    /// as JSON with `JSONEncoder` without sorted keys, which lists each object's keys in a new order every time, and the
    /// count of the text moves with the order. So near the edge today's path itself sends a request once and refuses
    /// the same request the next time; the 6.0 path counts with the same function and the same definitions. Runs have
    /// seen it anywhere from 448 to 464 tokens for these tools, so it is sampled often enough to find both ends.
    static func toolsCounts(samples: Int = 256) async throws -> ClosedRange<Int> {
        let definitions = toolSet.definitions ?? []
        let counts = try await ConvTest.runOffMain {
            (0 ..< samples).map { _ in ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: [], tools: definitions, includingReasoning: false) }
        }
        let lowest = try #require(counts.min())
        let highest = try #require(counts.max())
        return lowest ... highest
    }

    /// `body` with the last user message's `fill(from)` replaced by `fill(words)`: today's request for that message.
    static func body(_ body: ChatRequestBody, from: Int = 1, filling words: Int) throws -> ChatRequestBody {
        var body = body
        let index = try #require(body.messages.lastIndex { if case .user = $0 { true } else { false } })
        guard case let .user(.text(text), name) = body.messages[index], text.hasSuffix(fill(from)) else {
            Issue.record("the last user message is not fill(\(from)): \(body.messages[index])")
            return body
        }
        body.messages[index] = .user(content: .text(String(text.dropLast(fill(from).count)) + fill(words)), name: name)
        return body
    }

    /// Today's path sent the last message whole: no cut, no hint, no error.
    @MainActor
    static func todaySendsWhole(_ earlier: [String], _ words: Int, tools: Bool) async throws -> Bool {
        let (outcome, _) = try await today(earlier, fill(words), tools: tools)
        return outcome == Outcome(sent: true)
    }

    /// With the tools off (nothing in the request changes from one count to the next): the most words `fill` can hold
    /// after `earlier` for today's path to send the message whole on a 4k model. First near it by the estimate of the
    /// request today sent, then exactly by what today's path does: it sends whole at the edge, and one word more not.
    @MainActor
    static func edge(after earlier: [String]) async throws -> Int {
        let (probe, request) = try await today(earlier, fill(1), tools: false)
        let probeBody = try #require(request)
        #expect(probe == Outcome(sent: true), "\(probe)")
        let limit = ModelContextLength.short_4k.rawValue
        let probeEstimate = try await estimate(probeBody)
        var words = 1 + limit - probeEstimate
        while try await estimate(body(probeBody, filling: words)) > limit { words -= 1 }
        while try await estimate(body(probeBody, filling: words + 1)) <= limit { words += 1 }
        let estimated = words
        var steps = 0
        if try await todaySendsWhole(earlier, words, tools: false) {
            while try await todaySendsWhole(earlier, words + 1, tools: false) {
                words += 1
                steps += 1
                try #require(steps < 40, "the edge is far from the estimate of the request sent")
            }
        } else {
            repeat {
                words -= 1
                steps += 1
                try #require(steps < 40, "the edge is far from the estimate of the request sent")
            } while try await !todaySendsWhole(earlier, words, tools: false)
        }
        print("A4 edge without tools after \(earlier.count) earlier messages: \(estimated) words by the request sent, \(words) by today's decision")
        return words
    }

    /// With the tools on: `fit` words today's path sends whole whatever the tools count to, and `over` words it never
    /// sends whole. Between them today's own decision changes from one request to the next (`toolsCounts`). Found from
    /// the estimate of the request today sent, its messages and the tools apart, with `margin` tokens to spare on each
    /// side, and checked by what today's path does.
    @MainActor
    static func sureEdges(after earlier: [String], margin: Int = 4) async throws -> (fit: Int, over: Int, tools: ClosedRange<Int>) {
        let (probe, request) = try await today(earlier, fill(1))
        let probeBody = try #require(request)
        #expect(probe == Outcome(sent: true), "\(probe)")
        let tools = try await toolsCounts()
        let limit = ModelContextLength.short_4k.rawValue
        let messages = try await estimate(probeBody)
        #expect(try await estimate(body(probeBody, filling: 101)) == messages + 100, "each word of the fill is one token")
        let fit = 1 + limit - tools.upperBound - margin - messages
        let over = 1 + limit - tools.lowerBound + margin - messages + 1
        print("A4 edge with tools after \(earlier.count) earlier messages: tools count \(tools.lowerBound)...\(tools.upperBound), whole up to \(fit) words, never whole from \(over)")
        #expect(try await todaySendsWhole(earlier, fit, tools: true))
        #expect(try await !todaySendsWhole(earlier, over, tools: true))
        return (fit, over, tools)
    }

    /// Commit 7 retest: on a 4k model the 6.0 path must decide as today. A first message that just fits is sent on both
    /// paths; one token more fails on both with today's error (there is nothing earlier to leave out). With the tools
    /// off this holds to the token: both count the request the same way (today's estimate on the whole list, the
    /// system parts as separate system messages). With the tools on, today's count of the tools itself moves by a few
    /// tokens between requests (`toolsCounts`), so the two paths are compared where today's decision does not move.
    @Test @MainActor
    func `a first message at the edge of a 4k context is sent on both paths, and one token more fails on both`() async throws {
        let error = NSError(domain: String(localized: "Inference Service"), code: 1).localizedDescription
        let words = try await Self.edge(after: [])
        #expect(try await Self.onFile([], Self.fill(words), tools: false) == Outcome(sent: true))
        let (over, _) = try await Self.today([], Self.fill(words + 1), tools: false)
        #expect(over == Outcome(error: error), "\(over)")
        let overOnFile = try await Self.onFile([], Self.fill(words + 1), tools: false)
        #expect(overOnFile == over, "\(overOnFile)")

        let sure = try await Self.sureEdges(after: [])
        let fitWithTools = try await Self.onFile([], Self.fill(sure.fit))
        #expect(fitWithTools == Outcome(sent: true), "\(fitWithTools)")
        let (overWithTools, _) = try await Self.today([], Self.fill(sure.over))
        #expect(overWithTools == Outcome(error: error), "\(overWithTools)")
        let overWithToolsOnFile = try await Self.onFile([], Self.fill(sure.over))
        #expect(overWithToolsOnFile == overWithTools, "\(overWithToolsOnFile)")
    }

    /// The same at the edge of a second turn: a message that just fits goes out with the earlier turn and no hint on both
    /// paths; one token more makes the same cut on both (the earlier turn left out, the cache reset hint for the cut).
    /// With the tools on, again where today's own decision does not move.
    @Test @MainActor
    func `a second message at the edge of a 4k context is cut on both paths or on neither`() async throws {
        // Long enough that leaving it out (and its answer, which repeats it) makes room past the tools' moving count.
        let earlier = [P.long("Earlier question.", words: 300)]
        let cut = Outcome(sent: true, hints: [P.contextTrimmed], leftOutFirst: true)
        let words = try await Self.edge(after: earlier)
        let fits = try await Self.onFile(earlier, Self.fill(words), tools: false)
        #expect(fits == Outcome(sent: true), "\(fits)")
        let (over, _) = try await Self.today(earlier, Self.fill(words + 1), tools: false)
        #expect(over == cut, "\(over)")
        let overOnFile = try await Self.onFile(earlier, Self.fill(words + 1), tools: false)
        #expect(overOnFile == over, "\(overOnFile)")

        let sure = try await Self.sureEdges(after: earlier)
        let fitWithTools = try await Self.onFile(earlier, Self.fill(sure.fit))
        #expect(fitWithTools == Outcome(sent: true), "\(fitWithTools)")
        let (overWithTools, _) = try await Self.today(earlier, Self.fill(sure.over))
        #expect(overWithTools == cut, "\(overWithTools)")
        let overWithToolsOnFile = try await Self.onFile(earlier, Self.fill(sure.over))
        #expect(overWithToolsOnFile == overWithTools, "\(overWithToolsOnFile)")
    }

    /// A file attached to the message is part of its turn on both paths, never an earlier message a cut may leave out:
    /// a first message with a file over the context fails on both; a later one keeps the file and leaves out the earlier
    /// turn on both.
    @Test @MainActor
    func `a large file in the current turn counts as the turn on both paths`() async throws {
        let error = NSError(domain: String(localized: "Inference Service"), code: 1).localizedDescription
        let (first, _) = try await Self.today([], "Summarize the attached file.", attachments: [Self.file(words: 5000)])
        #expect(first == Outcome(error: error), "\(first)")
        #expect(try await Self.onFile([], "Summarize the attached file.", attachments: [Self.file(words: 5000)]) == first)

        let earlier = [P.long("Topic A")]
        let (later, _) = try await Self.today(earlier, "Summarize the attached file.", attachments: [Self.file(words: 2500)])
        #expect(later == Outcome(sent: true, hints: [P.contextTrimmed], leftOutFirst: true, sentFile: true), "\(later)")
        #expect(try await Self.onFile(earlier, "Summarize the attached file.", attachments: [Self.file(words: 2500)]) == later)
    }
}
