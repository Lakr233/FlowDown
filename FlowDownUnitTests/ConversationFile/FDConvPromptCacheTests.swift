@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// Today's prompt cache reset hint (#497) and context cut on the 6.0 path (commit 8, Ato 5365): the same hint in the same
/// situations as `PromptCacheTests` sections 2–5 check for today's session, written to the conversation file as a
/// `flowdown.hint` record before the reply and never sent; and a first request that does not fit with nothing left to cut
/// fails the turn with today's error.
@Suite(.serialized, .globalAppState)
struct FDConvPromptCacheTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Harness = FDConvSessionTests.Harness
    typealias Call = KWWKToolBridgeTests.Call

    static let modelChanged = "Inference cache reset: the model changed."
    static let toolsChanged = "Inference cache reset: the available tools changed."
    static let contextTrimmed = "Inference cache reset: earlier messages were left out to fit the context length."
    static let earlierMessagesChanged = "Inference cache reset: earlier messages changed."
    static let systemPromptChanged = "Inference cache reset: the system prompt changed."
    static let other = "Inference cache reset."
    static let trimmed = "Some messages have been removed to fit the model context length."

    // MARK: Helpers

    static func long(_ firstLine: String, words: Int = 1100) -> String { firstLine + "\n" + String(repeating: "word ", count: words) }

    @MainActor
    static func hints(_ h: Harness) -> [String] { h.session.messages.filter { $0.role == .hint }.map(\.document) }

    /// The hints so far, the same in the file (a `flowdown.hint` record each), the last one after the user message `text`
    /// and before its reply.
    @MainActor
    static func expectHints(_ h: Harness, _ expected: [String], lastAfter text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(hints(h) == expected, "\(h.rows)", sourceLocation: sourceLocation)
        #expect(h.records.filter { $0.hasPrefix("hint ") } == expected.map { "hint \($0)" }, "\(h.records)", sourceLocation: sourceLocation)
        let rows = h.session.messages
        guard let hint = rows.lastIndex(where: { $0.role == .hint }),
              let user = rows.lastIndex(where: { $0.role == .user && $0.document == text }),
              let reply = rows[user...].firstIndex(where: { $0.role == .assistant })
        else {
            Issue.record("expected a hint, the user message and its reply: \(h.rows)", sourceLocation: sourceLocation)
            return
        }
        #expect(user < hint && hint < reply, "\(h.rows)", sourceLocation: sourceLocation)
    }

    /// Sends `text` to `model` (the harness's model by default) as the composer does, and waits for the send to end.
    @MainActor
    static func send(_ h: Harness, _ text: String, model: ModelManager.ModelIdentifier? = nil, tools: Bool = false) async throws {
        let modelID = model ?? h.modelID
        h.session.models.chat = modelID
        let finished = ConvTest.Flag()
        h.session.doInfere(modelID: modelID, inputObject: .init(text: text, options: [.tools: .bool(tools)])) { finished.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(60)) { finished.value }
        try await h.settle()
    }

    /// Retry from the message menu, with the composer's tools on as today's test sends it.
    @MainActor
    static func retry(_ h: Harness, _ reply: FDConvSession.Row) async throws {
        let before = h.script.bodies.count
        ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
        defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }
        h.session.retry(byClearAfter: reply.objectId)
        try await ConvTest.waitUntil(timeout: .seconds(60)) { h.script.bodies.count > before && h.session.currentTask == nil }
    }

    /// Redo (Edit) of a user message as the menu does it, then the edited text sent.
    @MainActor
    static func editAndResend(_ h: Harness, _ message: FDConvSession.Row, as text: String, tools: Bool = false) async throws {
        h.session.noteResending(message.objectId)
        h.session.deleteCurrentAndAfter(messageIdentifier: message.objectId)
        try await ConvTest.waitUntil { !h.session.messages.contains { $0.objectId == message.objectId } }
        try await send(h, text, tools: tools)
    }

    @MainActor
    static func cloudModel(_ identifier: String, context: ModelContextLength = .medium_64k, capabilities: Set<ModelCapabilities> = [.tool, .visual]) -> CloudModel {
        CloudModel(
            deviceId: Storage.deviceId, model_identifier: identifier, endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            context: context, capabilities: capabilities, response_format: .chatCompletions,
        )
    }

    /// Local (MLX) models whose replies come from `service`, for the body of the test.
    @MainActor
    static func withLocalModels(_ identifiers: [String], service: ChatServiceSpy, _ body: @MainActor () async throws -> Void) async throws {
        let manager = ModelManager.shared
        let original = manager.localModels.value
        manager.localModels.send(identifiers.map { ModelTest.localModel($0, $0, context: .short_8k) })
        defer { manager.localModels.send(original) }
        try await ConvTest.withChatService(service) { try await body() }
    }

    static func localService(_ replies: [String]) -> ChatServiceSpy {
        let queue = ModelTest.Locked(replies)
        return ChatServiceSpy(streamHandler: { _ in
            let text = queue.withLock { $0.isEmpty ? "OK" : $0.removeFirst() }
            return AnyAsyncSequence(makeResponseStream([.text(text)]))
        })
    }

    static func systemText(_ body: Data) -> String {
        let system = KWWKBridgeTests.messages(body).first { $0["role"] as? String == "system" }
        return system?["content"] as? String ?? ""
    }

    static func note(_ body: Data) -> String? {
        let system = systemText(body)
        return system.range(of: ContextCut.notePrefix).map { String(system[$0.lowerBound...]) }
    }

    // MARK: One Hint per Reason

    @Test @MainActor
    func `switching the model adds one model hint before the reply and none on the next turn`() async throws {
        try await S.run(script: Script([])) { h in
            let other = Self.cloudModel("gpt-4.1-mini")
            ModelManager.shared.insertCloudModel(other)
            defer { ModelManager.shared.removeCloudModel(identifier: other.id) }
            try await Self.send(h, "Hello.")
            try await Self.send(h, "Hello again.", model: other.id)
            Self.expectHints(h, [Self.modelChanged], lastAfter: "Hello again.")
            try await Self.send(h, "Once more.", model: other.id)
            #expect(Self.hints(h) == [Self.modelChanged])
        }
    }

    @Test @MainActor
    func `changing the available tools adds one tools hint before the reply and none on the next turn`() async throws {
        try await S.run(tools: [PromptCacheTools.lookup], script: Script([])) { h in
            try await Self.send(h, "Hello.", tools: true)
            ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: [PromptCacheTools.lookup, PromptCacheTools.ping]) }
            try await Self.send(h, "Hello again.", tools: true)
            Self.expectHints(h, [Self.toolsChanged], lastAfter: "Hello again.")
            try await Self.send(h, "Once more.", tools: true)
            #expect(Self.hints(h) == [Self.toolsChanged])
        }
    }

    @Test @MainActor
    func `editing an earlier message adds one hint and none on the next turn`() async throws {
        try await S.run(script: Script([])) { h in
            try await Self.send(h, "First question.")
            try await Self.send(h, "Second question.")
            let first = try #require(h.session.messages.first { $0.role == .user })
            h.session.update(messageIdentifier: first.objectId, content: "First question, edited.")
            try await ConvTest.waitUntil { h.session.messages.first { $0.role == .user }?.document == "First question, edited." }
            try await Self.send(h, "Third question.")
            Self.expectHints(h, [Self.earlierMessagesChanged], lastAfter: "Third question.")
            try await Self.send(h, "Fourth question.")
            #expect(Self.hints(h) == [Self.earlierMessagesChanged])
        }
    }

    @Test @MainActor
    func `changing the system prompt adds one hint and none on the next turn`() async throws {
        try await S.run(dynamicInfo: true, script: Script([])) { h in
            try await Self.send(h, "Hello.")
            ModelManager.shared.includeDynamicSystemInfo = false
            try await Self.send(h, "Hello again.")
            Self.expectHints(h, [Self.systemPromptChanged], lastAfter: "Hello again.")
            try await Self.send(h, "Once more.")
            #expect(Self.hints(h) == [Self.systemPromptChanged])
        }
    }

    /// The system prompt changes with the language, as today. Unlike today, the earlier messages keep the time label they
    /// were sent with (the file holds it), so only the system prompt changed.
    @Test @MainActor
    func `switching the app language with Dynamic System Info on adds one hint, and the earlier messages keep their time labels`() async throws {
        try await S.run(dynamicInfo: true, script: Script([])) { h in
            defer { AppLanguage.use(nil) }
            try await Self.send(h, "Hello.")
            AppLanguage.use("zh-Hans")
            #expect(ConversationSystemPromptBuilder.messageTimestampContext("now") == "当前时间：now", "the language switch did not take effect: \(AppLanguage.diagnostics)")
            let zhHint = PromptCacheResetReason.systemPromptChanged.hintText
            #expect(zhHint == "推理缓存已失效：系统提示有变化。")
            try await Self.send(h, "你好。")
            Self.expectHints(h, [zhHint], lastAfter: "你好。")
            let bodies = h.script.bodies
            try #require(bodies.count == 2)
            #expect(Self.userTexts(bodies[1]).first { $0.contains("Hello.") }?.contains("Current Time: ") == true)
            #expect(Self.userTexts(bodies[1]).last?.contains("当前时间：") == true)
            try await Self.send(h, "再见。")
            #expect(Self.hints(h) == [zhHint])
        }
    }

    @Test @MainActor
    func `changing request settings adds one general hint and none on the next turn`() async throws {
        try await S.run(script: Script([])) { h in
            try await Self.send(h, "Hello.")
            ModelManager.shared.editCloudModel(identifier: h.modelID) { $0.update(\.bodyFields, to: #"{"temperature":0.2}"#) }
            try await Self.send(h, "Hello again.")
            Self.expectHints(h, [Self.other], lastAfter: "Hello again.")
            try await Self.send(h, "Once more.")
            #expect(Self.hints(h) == [Self.other])
        }
    }

    @Test @MainActor
    func `models other than cloud models never get a hint`() async throws {
        let service = Self.localService([])
        try await Self.withLocalModels(["unit-test-local-model", "unit-test-other-local-model"], service: service) {
            try await S.run(script: Script([])) { h in
                try await Self.send(h, "Hello.", model: "unit-test-local-model")
                try await Self.send(h, "Hello again.", model: "unit-test-other-local-model")
                #expect(Self.hints(h).isEmpty && service.receivedBodies.count == 2 && h.script.bodies.isEmpty, "\(h.rows)")
            }
        }
    }

    @Test @MainActor
    func `a turn on a local model in between does not count as a model change when the cloud model comes back`() async throws {
        let service = Self.localService([])
        try await Self.withLocalModels(["unit-test-local-model"], service: service) {
            try await S.run(script: Script([])) { h in
                try await Self.send(h, "Hello.")
                try await Self.send(h, "Hello from a local model.", model: "unit-test-local-model")
                try await Self.send(h, "Hello again.")
                #expect(Self.hints(h).isEmpty, "\(h.rows)")
                let bodies = h.script.bodies
                try #require(bodies.count == 2)
                #expect(try WireJSON.continues(bodies[0], into: bodies[1]))

                // A real change on the way back is still reported, against the last cloud request.
                ModelManager.shared.editCloudModel(identifier: h.modelID) { $0.update(\.bodyFields, to: #"{"temperature":0.2}"#) }
                try await Self.send(h, "Hello from the local model again.", model: "unit-test-local-model")
                try await Self.send(h, "And back.")
                Self.expectHints(h, [Self.other], lastAfter: "And back.")
            }
        }
    }

    // MARK: Retry and Redo (Edit)

    @Test @MainActor
    func `retrying or editing and resending the last message adds no hint, and retrying an earlier reply does`() async throws {
        let script = Script([
            .stream(Script.text("Visit the temples.")),
            .stream(Script.calls([Call("call_weather", "lookup", #"{"query":"Kyoto"}"#)])), .stream(Script.text("Sunny.")),
            .stream(Script.calls([Call("call_weather_2", "lookup", #"{"query":"Kyoto"}"#)])), .stream(Script.text("Still sunny.")),
            .stream(Script.text("Cloudy in Osaka.")), .stream(Script.text("You are welcome.")), .stream(Script.text("Visit the gardens.")),
        ])
        try await S.run(tools: [PromptCacheTools.lookup], dynamicInfo: true, script: script) { h in
            try await Self.send(h, "Plan a day in Kyoto.", tools: true)
            try await Self.send(h, "Check the weather first.", tools: true)
            let original = h.script.bodies
            try await Self.retry(h, try #require(h.session.messages.last { $0.role == .assistant }))
            #expect(Self.hints(h).isEmpty, "\(h.rows)")
            // Without the retry rule this would count as a reset: the last request, with the old tool round, does not start
            // the retried one.
            let retried = h.script.bodies[original.count]
            #expect(try !WireJSON.continues(#require(original.last), into: retried))

            let lastUser = try #require(h.session.messages.last { $0.role == .user })
            try await Self.editAndResend(h, lastUser, as: "Check the weather in Osaka first.", tools: true)
            #expect(Self.hints(h).isEmpty, "\(h.rows)")
            try await Self.send(h, "Thanks.", tools: true)
            #expect(Self.hints(h).isEmpty, "\(h.rows)")

            // Retrying an earlier reply leaves out the turns after it, so that one is a reset.
            try await Self.retry(h, try #require(h.session.messages.first { $0.role == .assistant }))
            #expect(Self.hints(h) == [Self.earlierMessagesChanged], "\(h.rows)")
            #expect(h.rows.last == "assistant Visit the gardens.", "\(h.rows)")
        }
    }

    // MARK: The Hint Is Never Sent

    @Test @MainActor
    func `hint rows are never part of a request, and a reopen shows them from the file`() async throws {
        let script = Script([
            .stream(Script.text("Hi.")), .stream(Script.calls([Call("call_1", "lookup", #"{"query":"tea"}"#)])), .stream(Script.text("Found it.")),
        ])
        try await S.run(tools: [PromptCacheTools.lookup], script: script) { h in
            try await Self.send(h, "Hello.", tools: true)
            ModelToolsManager.shared.toolSetProvider = { ModelToolSet(tools: [PromptCacheTools.lookup, PromptCacheTools.ping]) }
            try await Self.send(h, "Look something up.", tools: true)
            try await Self.send(h, "Thanks.", tools: true)
            #expect(Self.hints(h) == [Self.toolsChanged])
            #expect(h.script.bodies.count == 4)
            for body in h.script.bodies { #expect(!String(decoding: body, as: UTF8.self).contains("Inference cache reset")) }
            await h.reopen()
            #expect(Self.hints(h) == [Self.toolsChanged], "\(h.rows)")
            try await Self.send(h, "One more.", tools: true)
            // Nothing was sent since the reopen, so there is nothing to compare with.
            #expect(Self.hints(h) == [Self.toolsChanged])
            #expect(!String(decoding: try #require(h.script.bodies.last), as: UTF8.self).contains("Inference cache reset"))
        }
    }

    // MARK: Trimming

    @Test @MainActor
    func `a cloud request after a reopen that cuts shows the trim hint, and a cut against an earlier request only the reset hint`() async throws {
        let script = Script([
            .stream(Script.text(Self.long("Answer A"))), .stream(Script.text(Self.long("Answer B"))), .stream(Script.text("Short answer C.")),
            .stream(Script.text("Short answer D.")), .stream(Script.text(Self.long("Answer E"))), .stream(Script.text("Short answer F.")),
        ])
        try await S.run(capabilities: [], context: .short_4k, script: script) { h in
            try await Self.send(h, Self.long("Topic A"))
            try await Self.send(h, Self.long("Topic B"))
            await h.reopen()

            // Nothing was sent since the reopen, so there is nothing to compare with: the trim hint says what happened.
            try await Self.send(h, Self.long("Topic C"))
            Self.expectHints(h, [Self.trimmed], lastAfter: Self.long("Topic C"))
            let note = try #require(Self.note(h.script.bodies[2]))
            #expect(note.contains("user: Topic A") && note.contains("assistant: Answer A"))
            try await Self.send(h, "Short question D.")
            try await Self.send(h, Self.long("Topic E"))
            #expect(Self.hints(h) == [Self.trimmed])
            #expect(try WireJSON.continues(h.script.bodies[2], into: h.script.bodies[3]))
            #expect(try WireJSON.continues(h.script.bodies[3], into: h.script.bodies[4]))

            // The next cut is compared with the last request, so it shows the reset hint and not both.
            try await Self.send(h, "Short question F.")
            Self.expectHints(h, [Self.trimmed, Self.contextTrimmed], lastAfter: "Short question F.")
            #expect(try #require(Self.note(h.script.bodies[5])) != note)
        }
    }

    @Test @MainActor
    func `trimming for a local model shows the trim hint once per cut`() async throws {
        let service = Self.localService([Self.long("Answer A", words: 2000), Self.long("Answer B", words: 2000), "Short answer C.", "Short answer D."])
        try await Self.withLocalModels(["unit-test-local-model"], service: service) {
            try await S.run(script: Script([])) { h in
                let local = "unit-test-local-model"
                try #require(ModelManager.shared.modelContextLength(identifier: local) == ModelContextLength.short_8k.rawValue)
                try await Self.send(h, Self.long("Topic A", words: 2000), model: local)
                try await Self.send(h, Self.long("Topic B", words: 2000), model: local)
                #expect(Self.hints(h).isEmpty)
                try await Self.send(h, Self.long("Topic C", words: 2000), model: local)
                Self.expectHints(h, [Self.trimmed], lastAfter: Self.long("Topic C", words: 2000))
                try await Self.send(h, "Short question D.", model: local)
                #expect(Self.hints(h) == [Self.trimmed])
                try #require(service.receivedBodies.count == 4)
                let cut = service.receivedBodies[2].messages.map { "\($0)" }
                let reused = service.receivedBodies[3].messages.map { "\($0)" }
                #expect(reused.starts(with: cut) && cut.contains { $0.contains("The following messages were summarized") }, "the next request keeps the cut and its note")
            }
        }
    }

    // MARK: Over the Context With Nothing to Leave Out

    /// Today's `trimmedRequest`: the first request of a turn that does not fit with nothing left to cut is not sent; the
    /// turn ends with today's error (asked once, never again), as an error record the next request sends as today does.
    @Test @MainActor
    func `a first request over the context with nothing to leave out is not sent and fails with today's error`() async throws {
        try await S.run(capabilities: [], context: .short_4k, script: Script([])) { h in
            try await Self.send(h, Self.long("Far too long", words: 6000))
            #expect(h.script.bodies.isEmpty, "nothing was sent")
            let error = NSError(domain: String(localized: "Inference Service"), code: 1).localizedDescription
            let row = try #require(h.session.messages.last)
            #expect(row.role == .assistant && ReplyErrorDocument.description(in: row.document) == error, "\(h.rows)")
            #expect(h.records.count == 2 && h.records.last?.hasPrefix("assistant error ") == true, "\(h.records)")
            #expect(S.replies(h.store.tree).last?.errorMessage == error)
            #expect(Self.hints(h).isEmpty)
            await h.reopen()
            #expect(ReplyErrorDocument.description(in: h.session.messages.last?.document ?? "") == error, "\(h.rows)")

            // The next message goes out with the long one left out, as today: the trim hint, as nothing was sent before.
            try await Self.send(h, "Short.")
            #expect(h.script.bodies.count == 1)
            Self.expectHints(h, [Self.trimmed], lastAfter: "Short.")
            #expect(!Self.userTexts(h.script.bodies[0]).contains { $0.contains("Far too long") })
        }
    }

    /// A tool result over the context in the first turn: the request after the call goes out whole, as today (nothing
    /// earlier can be left out).
    @Test @MainActor
    func `a tool result over the context in the first turn is sent whole`() async throws {
        let script = Script([.stream(Script.calls([Call("call_report", "huge_report")])), .stream(Script.text("Done."))])
        try await S.run(tools: [PromptCacheTools.hugeReport], capabilities: [.tool], context: .short_4k, script: script) { h in
            try await Self.send(h, "Fetch the huge report.", tools: true)
            #expect(h.script.bodies.count == 2, "\(h.rows)")
            #expect(KWWKToolBridgeTests.toolTexts(h.script.bodies[1])["call_report"]?.hasPrefix("Full report.") == true)
            #expect(h.rows.last == "assistant Done." && Self.hints(h).isEmpty, "\(h.rows)")
        }
    }

    /// Review item 1 of commit 7, across tool rounds: the request after a call's long result leaves out only the earlier
    /// turn (never the call or its result), the next round of the same turn keeps that cut, and so does the next turn;
    /// one hint for the cut, and every request is valid.
    @Test @MainActor
    func `trimming during tool rounds leaves out only earlier turns and keeps the cut across the rounds`() async throws {
        let script = Script([
            .stream(Script.text(Self.long("Answer A"))),
            .stream(Script.calls([Call("call_report", "report")])),
            .stream(Script.calls([Call("call_lookup", "lookup", #"{"query":"tea"}"#)])),
            .stream(Script.text("Done.")),
            .stream(Script.text("You are welcome.")),
        ])
        try await S.run(tools: [PromptCacheTools.report, PromptCacheTools.lookup], capabilities: [.tool], context: .short_4k, script: script) { h in
            try await Self.send(h, Self.long("Topic A"), tools: true)
            try await Self.send(h, "Look up the full report.", tools: true)
            let bodies = h.script.bodies
            try #require(bodies.count == 4, "\(h.rows)")
            #expect(Self.note(bodies[1]) == nil, "the first request of the turn fits")
            let afterReport = String(decoding: bodies[2], as: UTF8.self)
            #expect(!afterReport.contains("Topic A\\nword") && !afterReport.contains("Answer A\\nword"), "the earlier turn is left out")
            #expect(afterReport.contains("Look up the full report.") && KWWKToolBridgeTests.toolTexts(bodies[2])["call_report"]?.hasPrefix("Full report.") == true)
            #expect(try WireJSON.continues(bodies[2], into: bodies[3]), "the next round keeps the cut")
            #expect(Self.note(bodies[3]) == Self.note(bodies[2]))
            #expect(Self.hints(h) == [Self.contextTrimmed], "\(h.rows)")

            try await Self.send(h, "Thanks.", tools: true)
            #expect(Self.hints(h) == [Self.contextTrimmed], "\(h.rows)")
            #expect(try WireJSON.continues(bodies[3], into: #require(h.script.bodies.last)), "the next turn keeps the cut")
            for body in h.script.bodies { #expect(FDConvReviewTests.wireProblems(body).isEmpty, "\(FDConvReviewTests.wireProblems(body))") }
            #expect(h.rows.last == "assistant You are welcome.", "\(h.rows)")
        }
    }

    // MARK: Helpers

    static func userTexts(_ body: Data) -> [String] { FDConvActionsTests.userTexts(body) }
}
