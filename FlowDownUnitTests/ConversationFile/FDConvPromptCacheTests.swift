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
    static let earlierMessagesChanged = "Inference cache reset: earlier messages changed."
    static let systemPromptChanged = "Inference cache reset: the system prompt changed."
    static let other = "Inference cache reset."
    static let compacted = KWWKContextPolicy.compactedHintText

    // MARK: Helpers

    static func long(_ firstLine: String, words: Int = 1100) -> String { firstLine + "\n" + String(repeating: "word ", count: words) }

    @MainActor
    static func hints(_ h: Harness) -> [String] { h.session.messages.filter { $0.role == .hint }.map(\.document) }

    @MainActor
    static func compactions(_ h: Harness) -> [String] { h.session.messages.filter { $0.role == .compaction }.map(\.document) }

    static func isCompactionRequest(_ body: Data) -> Bool {
        String(decoding: body, as: UTF8.self).contains("<conversation_records_jsonl>")
    }

    @MainActor
    static func liveBodies(_ h: Harness) -> [Data] { h.script.bodies.filter { !isCompactionRequest($0) } }

    @MainActor
    static func compactionBodies(_ h: Harness) -> [Data] { h.script.bodies.filter(isCompactionRequest) }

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
        return ChatServiceSpy(streamHandler: { body in
            let isCompaction = body.messages.contains { message in
                if case let .user(.text(text), _) = message { return text.contains("<conversation_records_jsonl>") }
                return false
            }
            if isCompaction {
                return AnyAsyncSequence(makeResponseStream([.text("Summary of earlier turns.")]))
            }
            let text = queue.withLock { $0.isEmpty ? "OK" : $0.removeFirst() }
            return AnyAsyncSequence(makeResponseStream([.text(text)]))
        })
    }

    static func systemText(_ body: Data) -> String {
        let system = KWWKBridgeTests.messages(body).first { $0["role"] as? String == "system" }
        return system?["content"] as? String ?? ""
    }

    static func compactionRecap(_ body: Data) -> String? {
        userTexts(body).first { $0.contains("<previous-session-summary>") }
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

    // MARK: Auto-Compaction

    @Test @MainActor
    func `a cloud conversation auto-compacts at 80% across reopen without redundant cache-reset hints, and later turns reuse the compacted prefix`() async throws {
        let script = Script(
            [
                .stream(Script.text(Self.long("Answer A", words: 550))), .stream(Script.text(Self.long("Answer B", words: 550))), .stream(Script.text("Short answer C.")),
                .stream(Script.text("Short answer D.")), .stream(Script.text(Self.long("Answer E", words: 1_150))), .stream(Script.text("Short answer F.")),
            ],
            compactionHandler: { body in
                if body.contains("Topic C") || body.contains("Topic E") {
                    return .stream(Script.text("Summary 2: covered Topic A through Topic E."))
                }
                return .stream(Script.text("Summary 1: covered Topic A and Topic B."))
            },
        )
        try await S.run(capabilities: [], context: .short_4k, script: script) { h in
            try await Self.send(h, Self.long("Topic A", words: 550))
            try await Self.send(h, Self.long("Topic B", words: 550))
            #expect(Self.compactions(h).isEmpty, "turns A and B stay below 80% of 4k")
            await h.reopen()

            // Crossing 80% after reopen triggers auto-compaction once, writes one `.compaction` row, and suppresses cache-reset hints.
            try await Self.send(h, Self.long("Topic C", words: 1_100))
            #expect(Self.compactions(h) == [Self.compacted], "\(h.rows)")
            #expect(Self.hints(h).isEmpty, "\(h.rows)")
            let liveAfterC = Self.liveBodies(h)
            try #require(liveAfterC.count == 3)
            let recap1 = try #require(Self.compactionRecap(liveAfterC[2]))
            #expect(recap1.contains("Summary 1: covered Topic A and Topic B."))
            try await Self.send(h, "Short question D.")
            try await Self.send(h, Self.long("Topic E", words: 1_150))
            let liveAfterE = Self.liveBodies(h)
            try #require(liveAfterE.count == 5)
            #expect(Self.compactions(h) == [Self.compacted])
            #expect(Self.hints(h).isEmpty)
            #expect(try WireJSON.continues(liveAfterE[2], into: liveAfterE[3]))
            #expect(try WireJSON.continues(liveAfterE[3], into: liveAfterE[4]))

            // Crossing 80% again triggers a second compaction without adding a prompt-cache reset hint.
            try await Self.send(h, "Short question F.")
            let liveAfterF = Self.liveBodies(h)
            try #require(liveAfterF.count == 6)
            #expect(Self.compactions(h) == [Self.compacted, Self.compacted], "\(h.rows)")
            #expect(Self.hints(h).isEmpty, "\(h.rows)")
            let recap2 = try #require(Self.compactionRecap(liveAfterF[5]))
            #expect(recap2 != recap1 && recap2.contains("Summary 2: covered Topic A through Topic E."))
        }
    }

    @Test @MainActor
    func `auto-compaction for a local model compacts once and reuses the compacted prefix`() async throws {
        let service = Self.localService([Self.long("Answer A", words: 2000), Self.long("Answer B", words: 2000), "Short answer C.", "Short answer D."])
        try await Self.withLocalModels(["unit-test-local-model"], service: service) {
            try await S.run(script: Script([])) { h in
                let local = "unit-test-local-model"
                try #require(ModelManager.shared.modelContextLength(identifier: local) == ModelContextLength.short_8k.rawValue)
                try await Self.send(h, Self.long("Topic A", words: 2000), model: local)
                try await Self.send(h, Self.long("Topic B", words: 2000), model: local)
                #expect(Self.compactions(h).isEmpty && Self.hints(h).isEmpty)
                try await Self.send(h, Self.long("Topic C", words: 2000), model: local)
                #expect(Self.compactions(h) == [Self.compacted] && Self.hints(h).isEmpty, "\(h.rows)")
                try await Self.send(h, "Short question D.", model: local)
                #expect(Self.compactions(h) == [Self.compacted] && Self.hints(h).isEmpty)
                let live = service.receivedBodies.filter { body in
                    !body.messages.contains { message in
                        if case let .user(.text(text), _) = message { return text.contains("<conversation_records_jsonl>") }
                        return false
                    }
                }
                try #require(live.count == 4)
                let compacted = live[2].messages.map { "\($0)" }
                let reused = live[3].messages.map { "\($0)" }
                #expect(reused.starts(with: compacted) && compacted.contains { $0.contains("<previous-session-summary>") }, "the next request keeps the compacted prefix")
            }
        }
    }

    // MARK: Context Overflow Direct Error

    /// A first turn over 100% of the context limit is never sent (zero compaction calls, zero deleted messages) and
    /// ends directly with the localized overflow error.
    @Test @MainActor
    func `a first request over the context limit fails directly with the overflow error without sending`() async throws {
        let script = Script([.stream(Script.text("Short answer."))], defaultCompactionReply: .stream(Script.text("Summary of oversized failed turn.")))
        try await S.run(capabilities: [], context: .short_4k, script: script) { h in
            try await Self.send(h, Self.long("Far too long", words: 6000))
            #expect(h.script.bodies.isEmpty, "nothing was sent, including zero compaction calls")
            let error = KWWKContextPolicy.overflowErrorMessage
            let row = try #require(h.session.messages.last)
            #expect(row.role == .assistant && ReplyErrorDocument.description(in: row.document) == error, "\(h.rows)")
            #expect(h.records.count == 2 && h.records.last?.hasPrefix("assistant error ") == true, "\(h.records)")
            #expect(S.replies(h.store.tree).last?.errorMessage == error)
            #expect(Self.hints(h).isEmpty && Self.compactions(h).isEmpty)
            await h.reopen()
            #expect(ReplyErrorDocument.description(in: h.session.messages.last?.document ?? "") == error, "\(h.rows)")

            // A subsequent short message auto-compacts the oversized failed earlier turn cleanly instead of silently dropping it.
            try await Self.send(h, "Short.")
            #expect(Self.compactions(h) == [Self.compacted] && Self.hints(h).isEmpty, "\(h.rows)")
            let live = Self.liveBodies(h)
            try #require(live.count == 1)
            #expect(Self.compactionRecap(live[0])?.contains("Summary of oversized failed turn.") == true)
            #expect(!Self.userTexts(live[0]).contains { $0.contains("Far too long") })
        }
    }

    /// A tool result over 100% of the context limit fails directly with the overflow error (no bypass for `followsToolCalls`).
    @Test @MainActor
    func `a tool result over the context limit fails directly with the overflow error`() async throws {
        let script = Script([.stream(Script.calls([Call("call_report", "huge_report")])), .stream(Script.text("Should never send."))])
        try await S.run(tools: [PromptCacheTools.hugeReport], capabilities: [.tool], context: .short_4k, script: script) { h in
            try await Self.send(h, "Fetch the huge report.", tools: true)
            #expect(h.script.bodies.count == 1, "oversized tool follow-up must never be sent: \(h.rows)")
            let row = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(ReplyErrorDocument.description(in: row.document) == KWWKContextPolicy.overflowErrorMessage, "\(h.rows)")
            #expect(Self.hints(h).isEmpty && Self.compactions(h).isEmpty, "\(h.rows)")
        }
    }

    /// Auto-compaction during tool rounds (Node 2): crossing 80% after a tool result compacts earlier turns while
    /// keeping the active turn's tool call and result verbatim, keeps that compacted prefix across the next round and
    /// next turn, writes one compaction row, and produces valid wire requests throughout.
    @Test @MainActor
    func `auto-compaction during tool rounds compacts earlier turns and keeps the compacted prefix across rounds`() async throws {
        let mediumReport = PromptCacheTools.StubTool("report") { _ in
            .init(text: "Full report.\n" + String(repeating: "word ", count: 650))
        }
        let script = Script(
            [
                .stream(Script.text(Self.long("Answer A", words: 1350))),
                .stream(Script.calls([Call("call_report", "report")])),
                .stream(Script.calls([Call("call_lookup", "lookup", #"{"query":"tea"}"#)])),
                .stream(Script.text("Done.")),
                .stream(Script.text("You are welcome.")),
            ],
            defaultCompactionReply: .stream(Script.text("Summary of Topic A.")),
        )
        try await S.run(tools: [mediumReport, PromptCacheTools.lookup], capabilities: [.tool], context: .short_4k, script: script) { h in
            try await Self.send(h, Self.long("Topic A", words: 1350), tools: true)
            try await Self.send(h, "Look up the full report.", tools: true)
            let live = Self.liveBodies(h)
            try #require(live.count == 4, "\(h.rows)")
            #expect(Self.compactionBodies(h).count >= 1)
            #expect(S.entries(h.store.tree) { $0.isFlowDownCompaction }.count == 1)
            #expect(Self.compactionRecap(live[1]) == nil, "the first request of the turn fits below 80%")
            let afterReport = String(decoding: live[2], as: UTF8.self)
            #expect(!afterReport.contains("Topic A\\nword") && !afterReport.contains("Answer A\\nword"), "the earlier turn is compacted away")
            #expect(Self.compactionRecap(live[2])?.contains("Summary of Topic A.") == true)
            #expect(afterReport.contains("Look up the full report.") && KWWKToolBridgeTests.toolTexts(live[2])["call_report"]?.hasPrefix("Full report.") == true)
            #expect(try WireJSON.continues(live[2], into: live[3]), "the next round keeps the compacted prefix")
            #expect(Self.compactionRecap(live[3]) == Self.compactionRecap(live[2]))
            #expect(Self.compactions(h) == [Self.compacted] && Self.hints(h).isEmpty, "\(h.rows)")

            try await Self.send(h, "Thanks.", tools: true)
            #expect(Self.compactions(h) == [Self.compacted] && Self.hints(h).isEmpty, "\(h.rows)")
            #expect(try WireJSON.continues(live[3], into: #require(Self.liveBodies(h).last)), "the next turn keeps the compacted prefix")
            for body in Self.liveBodies(h) { #expect(FDConvReviewTests.wireProblems(body).isEmpty, "\(FDConvReviewTests.wireProblems(body))") }
            #expect(h.rows.last == "assistant You are welcome.", "\(h.rows)")
        }
    }

    @Test @MainActor
    func `persisted compaction clears lastSentRequest so a failed post-compaction turn or local compaction never triggers a spurious cache-reset hint on the next cloud turn`() async throws {
        // Case A: Turn 1 succeeds on cloud (sets lastSentRequest). Turn 2 compacts and persists, then fails with
        // post-compaction overflow before entering `noteRequest`. Turn 3 sends a short prompt to the cloud model:
        // because `persistCompaction` cleared `session.lastSentRequest = nil`, zero cache-reset hint is emitted.
        let postCompactOverflowScript = Script(
            [
                .stream(Script.text(Self.long("Answer A", words: 800))),
                .stream(Script.text("Answer C after recovery.")),
            ],
            defaultCompactionReply: .stream(Script.text(Self.long("Verbose recap", words: 550))),
        )
        try await S.run(capabilities: [], context: .short_4k, script: postCompactOverflowScript) { h in
            try await Self.send(h, Self.long("Topic A", words: 800))
            #expect(h.session.lastSentRequest != nil)
            try await Self.send(h, Self.long("Topic B", words: 3_600))
            #expect(Self.compactions(h) == [Self.compacted])
            #expect(h.session.lastSentRequest == nil, "persistCompaction must immediately clear session.lastSentRequest")
            #expect(Self.hints(h).isEmpty)

            // Turn 3 sends to cloud after the failed post-compaction turn: must NOT emit a spurious cache-reset hint.
            try await Self.send(h, "Short recovery question.")
            #expect(Self.hints(h).isEmpty, "must not emit spurious cache-reset hint after compacted turn failed: \(h.rows)")
        }

        // Case B: Turn 1 runs on cloud (sets lastSentRequest), Turn 2 compacts on a local model (which does not
        // record a cloud PromptCacheSnapshot), and Turn 3 returns to cloud: zero spurious cache-reset hint.
        let localService = Self.localService([Self.long("Local answer B", words: 2_500), "Local answer C."])
        let cloudScript = Script([
            .stream(Script.text(Self.long("Cloud answer A", words: 2_500))),
            .stream(Script.text("Cloud answer D.")),
        ])
        try await Self.withLocalModels(["unit-test-local-compact"], service: localService) {
            try await S.run(capabilities: [], context: .medium_64k, script: cloudScript) { h in
                try await Self.send(h, Self.long("Cloud topic A", words: 2_500))
                #expect(h.session.lastSentRequest != nil)

                // Local 8k model crosses 80% on Turn 2 and persists compaction without entering cloud `noteRequest`.
                try await Self.send(h, Self.long("Local topic B", words: 2_500), model: "unit-test-local-compact")
                #expect(Self.compactions(h) == [Self.compacted])
                #expect(h.session.lastSentRequest == nil)

                // Returning to cloud model must not compare against pre-compaction Turn 1 snapshot.
                try await Self.send(h, "Back to cloud.")
                #expect(Self.hints(h).isEmpty, "local compaction must clear cloud lastSentRequest: \(h.rows)")
            }
        }
    }

    // MARK: Helpers

    static func userTexts(_ body: Data) -> [String] { FDConvActionsTests.userTexts(body) }
}
