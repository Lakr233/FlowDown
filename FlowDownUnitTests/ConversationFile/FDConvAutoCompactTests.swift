@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Comprehensive suite for FlowDown 6.0.5 Auto-Compact (`min(80%, 400k)`) and Context Overflow Direct Error.
@Suite(.serialized, .globalAppState)
struct FDConvAutoCompactTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias P = FDConvPromptCacheTests
    typealias Call = KWWKToolBridgeTests.Call

    // MARK: 1. Policy Thresholds & Model Context Windows

    @Test(arguments: [
        (4_096, 3_276, 1_024, 300, true),
        (8_000, 6_400, 2_000, 300, true),
        (16_000, 12_800, 4_000, 500, true),
        (32_000, 25_600, 8_000, 900, true),
        (64_000, 51_200, 16_000, 900, true),
        (200_000, 160_000, 20_000, 900, true),
        (262_144, 209_715, 20_000, 900, true),
        (500_000, 400_000, 20_000, 900, true),
        (1_000_000, 400_000, 20_000, 900, true),
        (ModelContextLength.infinity.rawValue, 400_000, 20_000, 900, false),
    ] as [(Int, Int, Int, Int, Bool)])
    func `auto-compact thresholds, keepRecentTokens, summaryWordTarget, and hard-limit enforcement match policy`(
        window: Int, expectedThreshold: Int, expectedKeepRecent: Int, expectedWords: Int, enforcesHard: Bool,
    ) {
        #expect(KWWKContextPolicy.compactThreshold(for: window) == expectedThreshold)
        #expect(KWWKContextPolicy.keepRecentTokens(for: window) == expectedKeepRecent)
        #expect(KWWKContextPolicy.summaryWordTarget(for: window) == expectedWords)
        #expect(KWWKContextPolicy.enforcesHardLimit(for: window) == enforcesHard)
        let config = KWWKContextPolicy.compactionConfig(for: window)
        #expect(config.minMessages == 2 && config.keepRecentTokens == expectedKeepRecent && config.summaryWordTarget == expectedWords && !config.useNativeCompaction)
        #expect(config.summaryRetryPolicy.maxAttempts == 1)
    }

    @Test @MainActor
    func `model context lengths report 4096 for Apple Intelligence and unquantized windows for subscription models`() async throws {
        let manager = ModelManager.shared
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            #expect(manager.modelContextLength(identifier: AppleIntelligenceModel.shared.modelIdentifier) == 4_096)
        }

        let accountID = "11111111-2222-4333-8444-555555555555"
        let account = ManagedModelFile(
            objectId: accountID,
            provider: SubscriptionProvider.chatGPT.rawValue,
            account: .init(subject: "sub-ctx", email: "ctx@example.com", clientID: "cid"),
            models: [
                .init(identifier: "ctx-256k", name: "Ctx 256K", capabilities: [.tool], contextLength: 262_144),
                .init(identifier: "ctx-400k", name: "Ctx 400K", capabilities: [.tool], contextLength: 400_000),
                .init(identifier: "ctx-512k", name: "Ctx 512K", capabilities: [.tool], contextLength: 512_000),
            ],
        )
        let id256 = SubscriptionModelID(accountID: accountID, modelIdentifier: "ctx-256k").id
        let id400 = SubscriptionModelID(accountID: accountID, modelIdentifier: "ctx-400k").id
        let id512 = SubscriptionModelID(accountID: accountID, modelIdentifier: "ctx-512k").id

        try await SubscriptionTest.with(accounts: [account]) { manager in
            #expect(manager.modelContextLength(identifier: id256) == 262_144)
            #expect(manager.modelContextLength(identifier: id400) == 400_000)
            #expect(manager.modelContextLength(identifier: id512) == 512_000)
            #expect(KWWKModelRegistry.model(for: id256)?.contextWindow == 262_144)
            #expect(KWWKModelRegistry.model(for: id400)?.contextWindow == 400_000)
            #expect(KWWKModelRegistry.model(for: id512)?.contextWindow == 512_000)
        }
    }

    // MARK: 2. Small-Window Bridge Model Compaction & Overflow Classification

    @Test
    func `ChatServiceBridgeProvider sets omitsAutomaticOutputLimit so a 4096-window model compacts without summaryInputTooLarge`() async throws {
        let model = ChatServiceBridgeProvider.model(
            identifier: "apple.intelligence.ondevice",
            scope: .appleIntelligence,
            capabilities: [],
            contextWindow: 4_096,
        )
        #expect(model.compat?.omitsAutomaticOutputLimit == true)
        #expect(model.compat?.maxImagesPerRequest == Int.max)

        let filler = String(repeating: "history content token ", count: 350)
        let messages: [KWWKAI.Message] = [
            .user(KWWKAI.UserMessage(text: "Turn 1: \(filler)", timestamp: 1)),
            .assistant(KWWKAI.AssistantMessage(
                content: [.text(KWWKAI.TextContent(text: "Answer 1: \(filler)"))],
                api: model.api, provider: model.provider, model: model.id, stopReason: .stop, timestamp: 2,
            )),
            .user(KWWKAI.UserMessage(text: "Turn 2: short follow-up.", timestamp: 3)),
        ]
        let streamFn: StreamFn = { reqModel, _, _ in
            let (stream, continuation) = AssistantMessageStream.makeStream()
            let reply = KWWKAI.AssistantMessage(
                content: [.text(KWWKAI.TextContent(text: "## Goal\nCompact 4k summary."))],
                api: reqModel.api, provider: reqModel.provider, model: reqModel.id, stopReason: .stop, timestamp: 4,
            )
            continuation.push(.done(reason: .stop, message: reply))
            continuation.end(reply)
            return stream
        }
        let outcome = await AgentContextCompactor.compactContext(
            context: AgentContext(systemPrompt: "You are FlowDown.", messages: messages, tools: []),
            model: model,
            compactionModel: model,
            sessionId: nil,
            config: KWWKContextPolicy.compactionConfig(for: 4_096),
            targetTokens: nil,
            additionalMessages: [],
            respectMinimumMessages: false,
            summaryReasoning: nil,
            streamFn: streamFn,
            cancellation: nil,
        )
        switch outcome {
        case let .success(result):
            let pure = try #require(KWWKContextCompactor.extractPureSummary(from: result.messages))
            #expect(pure.contains("Compact 4k summary."))
        case let .failure(failure):
            Issue.record("expected 4096-window bridge model compaction to succeed, got failure: \(failure)")
        }
    }

    @Test
    func `FoundationModels context window errors and HTTP 400 subscription overflow classify as contextOverflow`() {
        let syntheticError = NSError(
            domain: "FoundationModels.LanguageModelSession.GenerationError",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "exceededContextWindowSize: exceeded context window of 4096 tokens"],
        )
        let bridgeFailure = ChatServiceBridgeProvider(scope: .appleIntelligence).failure(for: syntheticError)
        #expect(bridgeFailure.category == .contextOverflow && bridgeFailure.shouldRetry == false)
        #expect(KWWKContextPolicy.isRemoteContextOverflow(failure: bridgeFailure, message: bridgeFailure.message))
        #expect(KWWKContextPolicy.isRemoteContextOverflow(error: syntheticError))

        let body = Data(#"{"error":{"message":"This model's maximum context length is 4096 tokens.","code":"context_length_exceeded"}}"#.utf8)
        let subFailure = SubscriptionRequestFailure.failure(status: 400, body: body, requestID: "req_ctx", provider: .chatGPT)
        #expect(subFailure.category == .contextOverflow && subFailure.shouldRetry == false)
        #expect(KWWKContextPolicy.isRemoteContextOverflow(failure: subFailure, message: subFailure.message))

        let formatted = KWWKContextPolicy.formattedOverflowError(rawDetail: "This model's maximum context length is 4096 tokens.")
        #expect(formatted.hasPrefix(KWWKContextPolicy.overflowErrorMessage))
        #expect(formatted.contains("maximum context length is 4096 tokens"))
        #expect(KWWKContextPolicy.formattedOverflowError(rawDetail: KWWKContextPolicy.overflowErrorMessage) == KWWKContextPolicy.overflowErrorMessage)
    }

    // MARK: 3. Empty `tools: []` Stripping & Subscription Provider Forwarding

    @Test
    func `KWWKRequestRewrite strips tools, tool_choice, and parallel_tool_calls when tools are empty or absent`() throws {
        let config = KWWKModelFactory.Configuration(
            identifier: "gpt-4.1",
            endpoint: KWWKParity.endpoint,
            token: KWWKParity.token,
            responseFormat: .chatCompletions,
        )
        let rewrite = KWWKRequestRewrite(config, tools: nil)

        var completionsBody: [String: Any] = [
            "model": "gpt-4.1",
            "messages": [["role": "user", "content": "Summarize"]],
            "tools": [] as [Any],
            "tool_choice": "none",
            "parallel_tool_calls": false,
        ]
        #expect(KWWKRequestRewrite.needsEmptyToolsCleanup(completionsBody))
        rewrite.apply(toBody: &completionsBody)
        #expect(completionsBody["tools"] == nil && completionsBody["tool_choice"] == nil && completionsBody["parallel_tool_calls"] == nil)

        var responsesBody: [String: Any] = [
            "model": "gpt-4.1",
            "input": [["role": "user", "content": "Summarize"]],
            "tool_choice": "none",
            "parallel_tool_calls": false,
        ]
        #expect(KWWKRequestRewrite.needsEmptyToolsCleanup(responsesBody))
        rewrite.apply(toBody: &responsesBody)
        #expect(responsesBody["tools"] == nil && responsesBody["tool_choice"] == nil && responsesBody["parallel_tool_calls"] == nil)

        // Non-empty tools preserve tool_choice and parallel_tool_calls.
        var withTools: [String: Any] = [
            "model": "gpt-4.1",
            "tools": [["type": "function", "function": ["name": "lookup"]]],
            "tool_choice": "auto",
            "parallel_tool_calls": true,
        ]
        #expect(!KWWKRequestRewrite.needsEmptyToolsCleanup(withTools))
        rewrite.apply(toBody: &withTools)
        #expect(withTools["tool_choice"] as? String == "auto" && withTools["parallel_tool_calls"] as? Bool == true)
    }

    @Test
    func `KWWKSubscriptionAPIProvider strips tool_choice and parallel_tool_calls on empty tools and preserves contextOverflow`() async throws {
        let server = SubscriptionServer([
            .status(400, #"{"error":{"message":"Your input exceeds the context window of this model.","code":"context_length_exceeded"}}"#),
        ])
        let tokens = FakeSubscriptionTokens()
        let provider = KWWKSubscriptionAPIProvider(
            api: "openai-completions",
            accountID: "acc-xai",
            provider: .xai,
            region: nil,
            sessionID: nil,
            tokens: tokens,
            httpClient: server,
        )
        let model = KWWKAI.Model(
            id: "grok-3",
            name: "grok-3",
            api: "openai-completions",
            provider: "xai",
            baseURL: "https://api.x.ai/v1",
            contextWindow: 131_072,
        )
        let context = KWWKAI.Context(
            systemPrompt: "Summarize",
            messages: [.user(KWWKAI.UserMessage(text: "Records"))],
            tools: [],
        )
        let options = StreamOptions(toolChoice: .none, parallelToolCalls: false)
        let stream = provider.stream(model: model, context: context, options: options)
        let result = await stream.result()

        let request = try #require(server.requests.first)
        #expect(request.body["tools"] == nil && request.body["tool_choice"] == nil && request.body["parallel_tool_calls"] == nil, "\(request.body)")
        #expect(result.stopReason == .error)
        #expect(result.failure?.category == .contextOverflow, "\(String(describing: result.failure))")
    }

    // MARK: 4. Consecutive User Messages Wire Compatibility

    @Test
    func `consecutive compactionSummary and user messages encode validly on Chat Completions, Responses, Anthropic, and Bridge`() async throws {
        let messages: [KWWKAI.Message] = [
            .user(KWWKAI.UserMessage(text: "<previous-session-summary>\nEarlier recap.\n</previous-session-summary>", timestamp: 1, source: .compaction)),
            .user(KWWKAI.UserMessage(text: "Follow-up question.", timestamp: 2)),
        ]
        let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: messages, tools: [])

        // 1. Bridge (Apple Intelligence / Local MLX / PCC): system prompt + 2 consecutive user messages.
        let bridged = ChatServiceBridgeRequest.messages(context, input: [.text], placement: .finalUserMessage)
        #expect(bridged.count == 3)
        #expect(bridged.filter { if case .user = $0 { true } else { false } }.count == 2)

        // 2. OpenAI Chat Completions
        let completionsServer = SubscriptionServer([.status(200, "")])
        let completionsConfig = KWWKModelFactory.Configuration(identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, responseFormat: .chatCompletions)
        let completionsProvider = try KWWKModelFactory.provider(completionsConfig, tools: nil, client: completionsServer)
        _ = await completionsProvider.stream(model: KWWKModelFactory.model(completionsConfig), context: context, options: StreamOptions(toolChoice: .none, parallelToolCalls: false)).result()
        let completionsReq = try #require(completionsServer.requests.first)
        #expect(FDConvReviewTests.wireProblems(completionsReq.data).isEmpty)
        #expect(completionsReq.body["tool_choice"] == nil && completionsReq.body["parallel_tool_calls"] == nil)
        let compMsgs = try #require(completionsReq.body["messages"] as? [[String: Any]])
        #expect(compMsgs.filter { $0["role"] as? String == "user" }.count == 2)

        // 3. OpenAI Responses
        let responsesServer = SubscriptionServer([.status(200, "")])
        let responsesConfig = KWWKModelFactory.Configuration(identifier: "gpt-4.1", endpoint: "https://api.openai.com/v1/responses", token: KWWKParity.token, responseFormat: .responses)
        let responsesProvider = try KWWKModelFactory.provider(responsesConfig, tools: nil, client: responsesServer)
        _ = await responsesProvider.stream(model: KWWKModelFactory.model(responsesConfig), context: context, options: StreamOptions(toolChoice: .none, parallelToolCalls: false)).result()
        let responsesReq = try #require(responsesServer.requests.first)
        #expect(responsesReq.body["tool_choice"] == nil && responsesReq.body["parallel_tool_calls"] == nil)
        #expect(responsesReq.input.count == 2)

        // 4. Anthropic Messages (merges consecutive user messages into a single user turn)
        let anthropicServer = SubscriptionServer([.status(200, "")])
        let anthropicProvider = AnthropicProvider(client: anthropicServer)
        let anthropicModel = KWWKAI.Model(
            id: "claude-sonnet-4-5",
            name: "claude-sonnet-4-5",
            api: "anthropic-messages",
            provider: "anthropic",
            baseURL: "https://api.anthropic.com",
            contextWindow: 200_000,
        )
        _ = await anthropicProvider.stream(model: anthropicModel, context: context, options: StreamOptions(apiKey: "test-token")).result()
        let anthropicReq = try #require(anthropicServer.requests.first)
        let anthropicMessages = try #require(anthropicReq.body["messages"] as? [[String: Any]])
        #expect(anthropicMessages.count == 1 && anthropicMessages[0]["role"] as? String == "user", "Anthropic merges consecutive user messages cleanly: \(anthropicMessages)")
        let anthropicText = String(decoding: anthropicReq.data, as: UTF8.self)
        #expect(anthropicText.contains("Earlier recap.") && anthropicText.contains("Follow-up question."))
    }

    // MARK: 5. Projection Bridge: Compaction Summary & Post-Compaction Usage Filtering

    @Test
    func `KWWKProjectionBridge wraps plain markdown summaries, excludes them from historyCount end, and ignores pre-compaction keptTail usage`() async throws {
        let baseMs: Int64 = 1_750_000_000_000
        let ts = ConversationTimestamp.string(milliseconds: baseMs)
        let modelA = "model-a"
        let modelB = "model-b"

        var preUsage = PIUsage()
        preUsage.input = 95_000
        preUsage.output = 500
        preUsage.totalTokens = 95_500

        var postUsage = PIUsage()
        postUsage.input = 1_400
        postUsage.output = 200
        postUsage.totalTokens = 1_600

        var otherModelUsage = PIUsage()
        otherModelUsage.input = 88_000
        otherModelUsage.output = 100
        otherModelUsage.totalTokens = 88_100

        let sysSnapshot = PISystemMessage(content: .text("System snapshot."), sections: ["runtimeInfo": .string("Runtime.")], timestamp: baseMs)
        let compaction = ConversationCompaction(
            summary: "## Goal\nPlain markdown recap from pi.",
            firstKeptEntryId: "u2",
            tokensBefore: 100_000,
            tokensAfter: 1_500,
            systemMessage: sysSnapshot,
        )
        let compactionPayload = try ConversationJSONCoding.encode(compaction)

        let entries: [ConversationEntry] = [
            ConversationEntry(id: "u1", parentId: nil, timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Old question"), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "Old answer"))], api: "openai-completions", provider: "fd", model: "m",
                usage: preUsage, stopReason: "stop", timestamp: baseMs, fd: MessageFD(modelId: modelA),
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Kept question"), timestamp: baseMs)))),
            ConversationEntry(id: "a2", parentId: "u2", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "Kept answer"))], api: "openai-completions", provider: "fd", model: "m",
                usage: preUsage, stopReason: "stop", timestamp: baseMs, fd: MessageFD(modelId: modelA),
            )))),
            ConversationEntry(id: "c1", parentId: "a2", timestamp: ts, body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: compactionPayload)),
            ConversationEntry(id: "u3", parentId: "c1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Post question"), timestamp: baseMs)))),
        ]

        let target = KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint, contextWindow: 128_000))
        let bridge = KWWKProjectionBridge(target: target, capabilities: [], attachmentData: { _ in nil }, modelID: modelA)

        // Immediately after compaction: a2 is in keptTail (PRE-compaction), so its huge 95k usage MUST be ignored!
        let treeBeforePostReply = try Self.tree(entries)
        let outBeforePostReply = await bridge.convert(treeBeforePostReply)
        #expect(outBeforePostReply.messages.count == outBeforePostReply.entryIDs.count)
        #expect(outBeforePostReply.lastPostCompactionUsage == nil, "pre-compaction keptTail assistant usage must never be reused")
        if case let .user(recap) = outBeforePostReply.messages.first {
            #expect(recap.source == .compaction)
            let text = recap.content.compactMap { if case let .text(t) = $0 { t.text } else { nil } }.joined()
            #expect(text.hasPrefix("<previous-session-summary>") && text.contains("Plain markdown recap from pi.") && text.hasSuffix("</previous-session-summary>"))
        } else {
            Issue.record("expected compactionSummary first")
        }
        // historyCount covers [recap, u2, a2] (3 messages) before the current user turn u3.
        #expect(outBeforePostReply.historyCount == 3)

        // After a post-compaction reply from modelA followed by a reply from modelB: only modelA's post-compaction usage counts.
        let withPostReplies = entries + [
            ConversationEntry(id: "a3", parentId: "u3", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "Post answer A"))], api: "openai-completions", provider: "fd", model: "m",
                usage: postUsage, stopReason: "stop", timestamp: baseMs, fd: MessageFD(modelId: modelA),
            )))),
            ConversationEntry(id: "u4", parentId: "a3", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Switch model"), timestamp: baseMs)))),
            ConversationEntry(id: "a4", parentId: "u4", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "Post answer B"))], api: "openai-completions", provider: "fd", model: "m",
                usage: otherModelUsage, stopReason: "stop", timestamp: baseMs, fd: MessageFD(modelId: modelB),
            )))),
        ]
        let treeWithPostReplies = try Self.tree(withPostReplies)
        let outWithPostReplies = await bridge.convert(treeWithPostReplies)
        let foundUsage = try #require(outWithPostReplies.lastPostCompactionUsage)
        #expect(foundUsage.usage.input == 1_400 && foundUsage.usage.output == 200)
        #expect(outWithPostReplies.entryIDs[foundUsage.messageIndex] == "a3")
    }

    // MARK: 6. End-to-End Auto-Compact: Persistence, System Snapshot, Multi-Attachment Integrity, Second Compaction

    @Test @MainActor
    func `auto-compaction persists full system snapshot, preserves multi-attachment turn, suppresses spurious diffs, and chains second compaction`() async throws {
        let script = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_000))),
                .stream(Script.text("Answer B with files.")),
                .stream(Script.text(P.long("Answer C", words: 1_000))),
                .stream(Script.text("Answer D.")),
            ],
            compactionReplies: [
                .stream(Script.text("## Goal\nFirst recap of Topic A.")),
                .stream(Script.text("## Goal\nSecond recap combining Topic A and Topic C.")),
            ],
            defaultCompactionReply: .stream(Script.text("## Goal\nFallback recap.")),
        )
        try await S.run(tools: [PromptCacheTools.lookup], dynamicInfo: true, capabilities: [.tool], context: .short_4k, script: script) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_000), tools: true)

            let file1 = RichEditorView.Object.Attachment(
                type: .text, name: "alpha.txt", previewImage: .init(), imageRepresentation: .init(),
                textRepresentation: "Alpha body.\n" + String(repeating: "alpha ", count: 700), storageSuffix: UUID().uuidString,
            )
            let file2 = RichEditorView.Object.Attachment(
                type: .text, name: "beta.txt", previewImage: .init(), imageRepresentation: .init(),
                textRepresentation: "Beta body.\n" + String(repeating: "beta ", count: 700), storageSuffix: UUID().uuidString,
            )
            try await h.sendAndWait("Analyze both files.", attachments: [file1, file2], tools: true)

            // Verify compaction persisted with full systemMessage snapshot and zero tool_choice on summary wire request.
            let compRequests = P.compactionBodies(h)
            #expect(compRequests.count >= 1)
            let compJSON = try ConvTest.jsonObject(try #require(compRequests.first))
            #expect(compJSON["tools"] == nil && compJSON["tool_choice"] == nil && compJSON["parallel_tool_calls"] == nil)

            let compEntries = S.entries(h.store.tree) { $0.isFlowDownCompaction }
            try #require(compEntries.count == 1)
            let decoded = try #require(compEntries[0].decodedCompaction)
            #expect(decoded.summary.contains("First recap of Topic A.") && !decoded.summary.hasPrefix("<previous-session-summary>"))
            #expect(decoded.tokensBefore > 0 && (decoded.tokensAfter ?? 0) > 0)
            let snapshot = decoded.systemMessage
            #expect(snapshot.sections?[KWWKProjectionBridge.SystemSection.runtimeInfo]?.stringValue?.isEmpty == false)
            #expect(snapshot.toolsAdded?.isEmpty == false)

            // Multi-attachment user entry must NOT be split: both alpha.txt and beta.txt and prompt text went on the wire.
            let liveAfterB = P.liveBodies(h)
            try #require(liveAfterB.count == 2)
            let wireB = String(decoding: liveAfterB[1], as: UTF8.self)
            #expect(wireB.contains("Alpha body.") && wireB.contains("Beta body.") && wireB.contains("Analyze both files."))
            #expect(wireB.contains("<previous-session-summary>") && wireB.contains("First recap of Topic A."))

            // Full UI history stays intact + one `.compaction` row, zero `.hint` rows, zero "Some messages have been removed...".
            #expect(P.compactions(h) == [KWWKContextPolicy.compactedHintText] && P.hints(h).isEmpty)
            #expect(h.rows.contains { $0.hasPrefix("user Topic A") })
            #expect(!h.rows.contains { $0.contains("Some messages have been removed") })

            // Reopen and send Turn 3: zero spurious extra `system` record written after compaction!
            let systemCountBefore = S.entries(h.store.tree) { if case .message(.system) = $0.body { true } else { false } }.count
            await h.reopen()
            #expect(P.compactions(h) == [KWWKContextPolicy.compactedHintText] && h.rows.contains { $0.hasPrefix("user Topic A") })
            try await h.sendAndWait(P.long("Topic C", words: 1_000), tools: true)
            let systemCountAfter = S.entries(h.store.tree) { if case .message(.system) = $0.body { true } else { false } }.count
            #expect(systemCountAfter == systemCountBefore, "compaction systemMessage snapshot prevents spurious system diff records")

            // Turn 4 triggers a SECOND compaction whose first chunk receives `prior_summary_json_string` referencing the first recap!
            let compCountBeforeTurn4 = P.compactionBodies(h).count
            try await h.sendAndWait("Short question D.", tools: true)
            let allCompRequests = P.compactionBodies(h)
            try #require(allCompRequests.count > compCountBeforeTurn4)
            let secondCompFirstChunk = String(decoding: allCompRequests[compCountBeforeTurn4], as: UTF8.self)
            #expect(secondCompFirstChunk.contains("prior_summary_json_string") && secondCompFirstChunk.contains("First recap of Topic A."))
            #expect(P.compactions(h).count == 2 && P.hints(h).isEmpty)
        }
    }

    // MARK: 7. Post-Compaction Overflow, Remote Overflow & Shortcuts Overflow

    @Test @MainActor
    func `post-compaction context still over 100% fails directly with overflow error without sending the live request`() async throws {
        // Turn 1 fits in a single summary chunk (~1,600 tokens). Turn 2 alone fits under 4,000 (~3,650 tokens, so not
        // fast-failed as irreducible), but after compacting Turn 1 into a ~550-token recap, recap + Turn 2 > 4,000.
        let script = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 800))),
                .stream(Script.text("Should never be sent.")),
            ],
            defaultCompactionReply: .stream(Script.text(P.long("Summary recap", words: 550))),
        )
        try await S.run(capabilities: [], context: .short_4k, script: script) { h in
            try await h.sendAndWait(P.long("Topic A", words: 800))
            try await h.sendAndWait(P.long("Topic B", words: 3_600))
            // Only Turn 1 live + compaction summary were sent; Turn 2 live request was blocked after post-compaction re-check.
            #expect(P.liveBodies(h).count == 1)
            #expect(P.compactionBodies(h).count >= 1)
            let lastRow = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(ReplyErrorDocument.description(in: lastRow.document) == KWWKContextPolicy.overflowErrorMessage, "\(h.rows)")
        }
    }

    @Test @MainActor
    func `remote HTTP 400 context overflow fails directly with localized guidance and raw detail, with zero retries or compaction`() async throws {
        let serverMessage = "This model's maximum context length is 4096 tokens. However, your messages resulted in 4200 tokens."
        let script = Script([
            .status(400, #"{"error":{"message":"\#(serverMessage)","type":"invalid_request_error","code":"context_length_exceeded"}}"#),
        ])
        try await S.run(capabilities: [], context: .medium_64k, script: script) { h in
            try await h.sendAndWait("Hello.")
            #expect(h.script.bodies.count == 1, "remote overflow must never retry or trigger compaction")
            #expect(P.compactions(h).isEmpty && P.hints(h).isEmpty)
            let row = try #require(h.session.messages.last { $0.role == .assistant })
            let error = try #require(ReplyErrorDocument.description(in: row.document))
            #expect(error.hasPrefix(KWWKContextPolicy.overflowErrorMessage) && error.contains("4096 tokens"), "\(error)")
        }
    }

    @Test
    func `Shortcuts InferenceIntentHandler throws localized overflow error before invoking streamingInfer`() async throws {
        let rec = STTest.Recorder()
        var deps = STTest.dependencies(defaultModelID: "shortcut-4k", responseText: "Should not run", recorder: rec)
        deps.modelContextLength = { _ in 4_096 }

        let hugeMessage = String(repeating: "shortcut token ", count: 4_500)
        do {
            _ = try await STTest.execute(hugeMessage, deps: deps)
            Issue.record("expected Shortcuts inference to throw overflow error")
        } catch {
            #expect(error.localizedDescription == KWWKContextPolicy.overflowErrorMessage)
        }
        #expect(rec.streamedMessages.isEmpty, "streamingInfer must not be called when Shortcuts input overflows context")
    }

    // MARK: 8. Cancellation During Compaction (Node 1 & Node 2)

    @Test @MainActor
    func `cancelling during Node 1 compaction cancels cleanly without persisting compaction or error row`() async throws {
        let script = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_400))),
                .stream(Script.text("Should not arrive.")),
            ],
            compactionReplies: [
                .held([Script.chunk(["role": "assistant", "content": "Partial summary"])], then: [Script.chunk(["content": " finish"]), Script.chunk([:], finish: "stop"), Script.done]),
            ],
        )
        try await S.run(capabilities: [], context: .short_4k, script: script) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_400))
            let finished = h.send(P.long("Topic B", words: 800))
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !P.compactionBodies(h).isEmpty }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await FDConvActionsTests.waitIdle(h)

            #expect(S.entries(h.store.tree) { $0.isFlowDownCompaction }.isEmpty, "cancelled compaction must never persist")
            #expect(P.compactions(h).isEmpty)
            #expect(h.session.messages.allSatisfy { ReplyErrorDocument.description(in: $0.document) == nil }, "no error row on cancel: \(h.rows)")
            #expect(P.hints(h) == [InferenceUserCancellationError().localizedDescription], "\(h.rows)")
        }
    }

    @Test @MainActor
    func `cancelling during Node 2 tool-loop compaction cancels cleanly without persisting compaction or error row`() async throws {
        let mediumReport = PromptCacheTools.StubTool("report") { _ in
            .init(text: "Full report.\n" + String(repeating: "word ", count: 650))
        }
        let script = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_350))),
                .stream(Script.calls([Call("call_report", "report")])),
                .stream(Script.text("Should not arrive.")),
            ],
            compactionReplies: [
                .held([Script.chunk(["role": "assistant", "content": "Partial tool recap"])], then: [Script.chunk(["content": " end"]), Script.chunk([:], finish: "stop"), Script.done]),
            ],
        )
        try await S.run(tools: [mediumReport], capabilities: [.tool], context: .short_4k, script: script) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_350), tools: true)
            let finished = h.send("Look up report.", tools: true)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !P.compactionBodies(h).isEmpty }
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await FDConvActionsTests.waitIdle(h)

            #expect(S.entries(h.store.tree) { $0.isFlowDownCompaction }.isEmpty, "cancelled Node 2 compaction must never persist")
            #expect(P.compactions(h).isEmpty)
            #expect(h.session.messages.allSatisfy { ReplyErrorDocument.description(in: $0.document) == nil }, "no error row on cancel: \(h.rows)")
            #expect(P.hints(h) == [InferenceUserCancellationError().localizedDescription], "\(h.rows)")
        }
    }

    // MARK: 9. Compaction Failure & Same-Prefix Breaker

    @Test @MainActor
    func `compaction failure trips same-prefix breaker, proceeding when under 100% and erroring when over 100%`() async throws {
        // Case A: between 80% (~3276) and 100% (4096) -> compaction fails (HTTP 500) -> proceeds with live request cleanly!
        let fittingScript = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_400))),
                .stream(Script.text("Answer B despite failed compaction.")),
            ],
            compactionReplies: [
                .status(500, #"{"error":{"message":"Compaction backend unavailable."}}"#),
            ],
        )
        try await S.run(capabilities: [], context: .short_4k, script: fittingScript) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_400))
            // ~2800 + ~750 = ~3550 (between 3276 and 4096).
            try await h.sendAndWait(P.long("Topic B", words: 750))
            #expect(P.compactionBodies(h).count == 1)
            #expect(P.liveBodies(h).count == 2)
            #expect(P.compactions(h).isEmpty)
            #expect(h.rows.last == "assistant Answer B despite failed compaction.", "\(h.rows)")
        }

        // Case B: over 100% (> 4096) -> compaction fails (HTTP 500) -> fails immediately with overflow error!
        let overflowingScript = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_400))),
                .stream(Script.text("Should never send.")),
            ],
            compactionReplies: [
                .status(500, #"{"error":{"message":"Compaction backend unavailable."}}"#),
            ],
        )
        try await S.run(capabilities: [], context: .short_4k, script: overflowingScript) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_400))
            // ~2800 + ~1600 = ~4400 (> 4096), while irreducible ~1700 <= 4096.
            try await h.sendAndWait(P.long("Topic B", words: 1_600))
            #expect(P.compactionBodies(h).count == 1)
            #expect(P.liveBodies(h).count == 1, "oversized live request must not be sent after failed compaction")
            let lastRow = try #require(h.session.messages.last { $0.role == .assistant })
            #expect(ReplyErrorDocument.description(in: lastRow.document) == KWWKContextPolicy.overflowErrorMessage, "\(h.rows)")
        }
    }

    // MARK: 10. Deleting Adjacent Messages, Retry-Branch Delete & Retry-Cancel Cleanup

    @Test @MainActor
    func `deleting adjacent messages preserves compaction row, retry-cancel erases aborted retry compaction, and deleting a retry reply cleans orphaned compaction`() async throws {
        // Part A: Deleting the reply right after a compaction row (or the adjacent user message) does NOT delete the compaction row.
        let deleteScript = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_400))),
                .stream(Script.text("Answer B.")),
            ],
            defaultCompactionReply: .stream(Script.text("Summary A.")),
        )
        try await S.run(capabilities: [], context: .short_4k, script: deleteScript) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_400))
            try await h.sendAndWait(P.long("Topic B", words: 800))
            #expect(P.compactions(h) == [KWWKContextPolicy.compactedHintText])

            let replyAfterCompaction = try #require(h.session.messages.last { $0.role == .assistant })
            h.session.delete(messageIdentifier: replyAfterCompaction.objectId)
            try await h.settle()
            #expect(P.compactions(h) == [KWWKContextPolicy.compactedHintText], "compaction row is not a supplement and must stay when deleting the reply after it")

            let secondUser = try #require(h.session.messages.last { $0.role == .user })
            h.session.delete(messageIdentifier: secondUser.objectId)
            try await h.settle()
            #expect(P.compactions(h) == [KWWKContextPolicy.compactedHintText], "deleting the adjacent user message must not delete the compaction row")
        }

        // Part B: Retrying triggers compaction on the retry branch, then cancelling before any reply arrives erases that retry branch's compaction.
        let retryCancelScript = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_400))),
                .stream(Script.text("Original Answer B.")),
                .held([], then: [Script.chunk(["role": "assistant", "content": "Never arrives"]), Script.chunk([:], finish: "stop"), Script.done]),
            ],
            compactionReplies: [
                .stream(Script.text("Summary on cancelled retry branch.")),
            ],
            defaultCompactionReply: .stream(Script.text("Summary fallback.")),
        )
        try await S.run(tools: PromptCacheTools.all, capabilities: [.tool], context: .short_4k, script: retryCancelScript) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_400), tools: false)
            try await h.sendAndWait(P.long("Topic B", words: 250), tools: false)
            #expect(P.compactions(h).isEmpty)
            let originalReply = try #require(h.session.messages.last { $0.role == .assistant })

            // Enable tools for the retry so tools push the retry request across 80% and compact on the retry branch.
            ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
            defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }

            let liveBeforeRetry = P.liveBodies(h).count
            h.session.retry(byClearAfter: originalReply.objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { P.liveBodies(h).count > liveBeforeRetry }
            #expect(P.compactionBodies(h).count >= 1, "retry branch must have compacted before live send")
            #expect(S.entries(h.store.tree) { $0.isFlowDownCompaction }.count == 1)
            h.session.cancelCurrentTask {}
            try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.currentTask == nil }
            try await FDConvActionsTests.waitIdle(h)

            #expect(S.entries(h.store.tree) { $0.isFlowDownCompaction }.isEmpty, "cancelling a retry before any reply arrives must erase the retry branch compaction")
            #expect(h.rows.last == "assistant Original Answer B.", "\(h.rows)")
        }

        // Part C: Deleting the completed reply on a retry branch that compacted cleans up the orphaned trailing `flowdown.compaction`.
        let retryDeleteScript = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_400))),
                .stream(Script.text("Original Answer B.")),
                .stream(Script.text("Retried Answer B.")),
            ],
            compactionReplies: [
                .stream(Script.text("Summary on deleted retry branch.")),
            ],
            defaultCompactionReply: .stream(Script.text("Summary fallback.")),
        )
        try await S.run(tools: PromptCacheTools.all, capabilities: [.tool], context: .short_4k, script: retryDeleteScript) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_400), tools: false)
            try await h.sendAndWait(P.long("Topic B", words: 250), tools: false)
            #expect(P.compactions(h).isEmpty)
            let originalReply = try #require(h.session.messages.last { $0.role == .assistant })

            ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, .init(options: [.tools: .bool(true)]))
            defer { ConversationManager.shared.setRichEditorObject(identifier: h.conversation.id, nil) }

            let liveBeforeRetry = P.liveBodies(h).count
            h.session.retry(byClearAfter: originalReply.objectId)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { P.liveBodies(h).count > liveBeforeRetry && h.session.currentTask == nil }
            try await h.settle()
            #expect(P.compactions(h) == [KWWKContextPolicy.compactedHintText])
            let retryReply = try #require(h.session.messages.last { $0.role == .assistant && $0.document == "Retried Answer B." })

            h.session.delete(messageIdentifier: retryReply.objectId)
            try await h.settle()
            #expect(P.compactions(h).isEmpty, "deleting the retry reply must clean up the orphaned compaction on that retry branch")
            #expect(h.rows.last == "assistant Original Answer B.", "\(h.rows)")
        }
    }

    // MARK: 11. MessageListView Compaction Row & Explicit Activity Reporting

    @Test @MainActor
    func `MessageListView renders compaction rows as hints and shows explicit non-empty isLoading even after a running summary`() async throws {
        try await withTemporarySession { session in
            session.addUser("Long chat.")
            session.appendNewMessage(role: .compaction) {
                $0.update(\.document, to: KWWKContextPolicy.compactedHintText)
            }
            let tool = session.addTool("flowdown_script")
            session.addAttachments([AttachmentsBar.Item(type: .image, name: "photo", previewImage: Data([1]), imageRepresentation: Data([1]))], to: tool)

            let entries = session.listEntries(isExecuting: true)
            let compactionHints = entries.compactMap { entry -> (String, String)? in
                if case let .hint(id, text) = entry, id.hasPrefix("compaction.") { return (id, text) }
                return nil
            }
            #expect(compactionHints.count == 1 && compactionHints[0].1 == KWWKContextPolicy.compactedHintText)
            #expect(MessageListView.endsInRunningSummary(entries))
            #expect(!MessageListView.shouldShowActivityReporting(isLoading: "", entries: entries), "blank indicator stays suppressed after a running summary")
            #expect(MessageListView.shouldShowActivityReporting(isLoading: KWWKContextPolicy.compactingActivityText, entries: entries), "explicit Compacting context indicator must show even after a running summary")
            #expect(!MessageListView.shouldShowActivityReporting(isLoading: nil, entries: entries))
        }
    }

    // MARK: 12. Pre-Merge Review Regression Suite (Items 1-4 & 8)

    @Test
    func `item 1: zero-eviction and non-shrinking compactions trip prefix breaker without persisting or looping`() async throws {
        let baseMs: Int64 = 1_750_000_000_000
        let ts = ConversationTimestamp.string(milliseconds: baseMs)
        let model = KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint, contextWindow: 4_096))

        // 1a. hasEvictedHistory rejects first-message keep and repeated compaction keeping the prior compaction's firstKeptEntryId.
        let sys = PISystemMessage(content: .text("System."), timestamp: baseMs)
        let c1Payload = try ConversationJSONCoding.encode(
            ConversationCompaction(summary: "Recap 1", firstKeptEntryId: "u2", tokensBefore: 3_500, tokensAfter: 800, systemMessage: sys),
        )
        let entries: [ConversationEntry] = [
            ConversationEntry(id: "s0", parentId: nil, timestamp: ts, body: .message(.system(sys))),
            ConversationEntry(id: "u1", parentId: "s0", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Old"), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "Old reply"))], api: "openai-completions", provider: "fd", model: "m", stopReason: "stop", timestamp: baseMs,
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Kept"), timestamp: baseMs)))),
            ConversationEntry(id: "c1", parentId: "u2", timestamp: ts, body: .custom(customType: ConversationFileFormat.CustomType.compaction, data: c1Payload)),
            ConversationEntry(id: "a2", parentId: "c1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "Reply 2"))], api: "openai-completions", provider: "fd", model: "m", stopReason: "stop", timestamp: baseMs,
            )))),
            ConversationEntry(id: "u3", parentId: "a2", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Current"), timestamp: baseMs)))),
        ]
        let tree = try Self.tree(entries)
        let path = tree.path(to: "u3")
        let proj = tree.projection(leafId: "u3")
        #expect(!KWWKContextCompactor.hasEvictedHistory(before: "u2", path: path, rawProjection: proj), "only c1 precedes u2 in active projection")
        #expect(KWWKContextCompactor.hasEvictedHistory(before: "u3", path: path, rawProjection: proj), "u2 and a2 are evicted before u3")

        let singleTurnTree = try Self.tree([
            ConversationEntry(id: "s0", parentId: nil, timestamp: ts, body: .message(.system(sys))),
            ConversationEntry(id: "u1", parentId: "s0", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Only"), timestamp: baseMs)))),
        ])
        #expect(!KWWKContextCompactor.hasEvictedHistory(before: "u1", path: singleTurnTree.path(to: "u1"), rawProjection: singleTurnTree.projection(leafId: "u1")))

        // 1b. Non-shrinking compaction (estimatedAfter >= tokensBefore) under 100% does NOT persist and trips breaker.
        let bridge = KWWKProjectionBridge(target: model, capabilities: [], attachmentData: { _ in nil })
        let shortHistoryEntries: [ConversationEntry] = [
            ConversationEntry(id: "s0", parentId: nil, timestamp: ts, body: .message(.system(sys))),
            ConversationEntry(id: "u1", parentId: "s0", timestamp: ts, body: .message(.user(PIUserMessage(content: .text(P.long("Short q", words: 120)), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: P.long("Short a", words: 120)))], api: "openai-completions", provider: "fd", model: "m", stopReason: "stop", timestamp: baseMs,
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text(P.long("Big turn", words: 3_400)), timestamp: baseMs)))),
        ]
        let shortTree = try Self.tree(shortHistoryEntries)
        let shortPath = shortTree.path(to: "u2")
        let shortProj = shortTree.projection(leafId: "u2")
        let shortOutput = await bridge.convert(shortProj)

        let summaryCallCount = ModelTest.Locked(0)
        let persistedCount = ModelTest.Locked(0)
        let bloatedStream: StreamFn = { reqModel, _, _ in
            summaryCallCount.withLock { $0 += 1 }
            let (stream, continuation) = AssistantMessageStream.makeStream()
            let reply = KWWKAI.AssistantMessage(
                content: [.text(KWWKAI.TextContent(text: "## Goal\n" + P.long("Bloated summary larger than history", words: 500)))],
                api: reqModel.api, provider: reqModel.provider, model: reqModel.id, stopReason: .stop, timestamp: 1,
            )
            continuation.push(.done(reason: .stop, message: reply))
            continuation.end(reply)
            return stream
        }
        let compactor = KWWKContextCompactor(
            model: model,
            modelID: "m",
            contextLimit: 4_096,
            capabilities: [],
            placement: .finalUserMessage,
            tools: [],
            summaryReasoning: nil,
            compactionStreamFn: bloatedStream,
            initialOutput: shortOutput,
            setCompactingActivity: { _ in },
            currentProjection: {
                KWWKContextCompactor.ProjectionSnapshot(output: shortOutput, path: shortPath, rawProjection: shortProj)
            },
            persistCompaction: { _ in
                persistedCount.withLock { $0 += 1 }
            },
        )
        let firstResult = try await compactor.prepareBeforeFirstRequest(initialOutput: shortOutput)
        #expect(summaryCallCount.withLock { $0 } == 1)
        #expect(persistedCount.withLock { $0 } == 0, "non-shrinking compaction must never persist")
        #expect(firstResult.messages.count == shortOutput.messages.count)
        // Re-running with identical prefix must hit failedPrefixDigests and NOT re-invoke summary generation.
        _ = try await compactor.prepareBeforeFirstRequest(initialOutput: shortOutput)
        #expect(summaryCallCount.withLock { $0 } == 1, "failedPrefixDigests must break re-compaction loop")

        // 1c. Non-shrinking compaction over 100% does NOT persist and throws overflowError.
        let overEntries: [ConversationEntry] = [
            ConversationEntry(id: "s0", parentId: nil, timestamp: ts, body: .message(.system(sys))),
            ConversationEntry(id: "u1", parentId: "s0", timestamp: ts, body: .message(.user(PIUserMessage(content: .text(P.long("Small hist", words: 250)), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: P.long("Small ans", words: 250)))], api: "openai-completions", provider: "fd", model: "m", stopReason: "stop", timestamp: baseMs,
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text(P.long("Huge turn", words: 3_700)), timestamp: baseMs)))),
        ]
        let overTree = try Self.tree(overEntries)
        let overPath = overTree.path(to: "u2")
        let overProj = overTree.projection(leafId: "u2")
        let overOutput = await bridge.convert(overProj)
        let overPersisted = ModelTest.Locked(0)
        let overCompactor = KWWKContextCompactor(
            model: model,
            modelID: "m",
            contextLimit: 4_096,
            capabilities: [],
            placement: .finalUserMessage,
            tools: [],
            summaryReasoning: nil,
            compactionStreamFn: { reqModel, _, _ in
                let (stream, continuation) = AssistantMessageStream.makeStream()
                let reply = KWWKAI.AssistantMessage(
                    content: [.text(KWWKAI.TextContent(text: "## Goal\n" + P.long("Even bigger summary", words: 900)))],
                    api: reqModel.api, provider: reqModel.provider, model: reqModel.id, stopReason: .stop, timestamp: 1,
                )
                continuation.push(.done(reason: .stop, message: reply))
                continuation.end(reply)
                return stream
            },
            initialOutput: overOutput,
            setCompactingActivity: { _ in },
            currentProjection: {
                KWWKContextCompactor.ProjectionSnapshot(output: overOutput, path: overPath, rawProjection: overProj)
            },
            persistCompaction: { _ in overPersisted.withLock { $0 += 1 } },
        )
        do {
            _ = try await overCompactor.prepareBeforeFirstRequest(initialOutput: overOutput)
            Issue.record("expected overflowError when non-shrinking compaction leaves tokensBefore > contextLimit")
        } catch {
            #expect(error.localizedDescription == KWWKContextPolicy.overflowErrorMessage)
        }
        #expect(overPersisted.withLock { $0 } == 0)
    }

    @Test
    func `item 2: resolveFirstKeptEntryId never falls back to recordId and clamps to active irreducible turn in Node 1 and Node 2`() throws {
        let baseMs: Int64 = 1_750_000_000_000
        let ts = ConversationTimestamp.string(milliseconds: baseMs)

        // Node 1 path: [u1, a1, u2] (u2 is current unanswered user turn).
        let node1Path: [ConversationEntry] = [
            ConversationEntry(id: "u1", parentId: nil, timestamp: ts, body: .message(.user(PIUserMessage(content: .text("q1"), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "r1"))], api: "openai-completions", provider: "fd", model: "m", stopReason: "stop", timestamp: baseMs,
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("q2"), timestamp: baseMs)))),
        ]
        let node1IDs: [String?] = ["u1", "a1", "u2"]
        // nil or out-of-bounds index MUST clamp to u2, never nil/recordId.
        #expect(KWWKContextCompactor.resolveFirstKeptEntryId(firstKeptMessageIndex: nil, nonSystemEntryIDs: node1IDs, path: node1Path, maxFirstKeptEntryId: "u2") == "u2")
        #expect(KWWKContextCompactor.resolveFirstKeptEntryId(firstKeptMessageIndex: 99, nonSystemEntryIDs: node1IDs, path: node1Path, maxFirstKeptEntryId: "u2") == "u2")
        // Without a valid maxFirstKeptEntryId, returns nil instead of fabricating a recordId.
        #expect(KWWKContextCompactor.resolveFirstKeptEntryId(firstKeptMessageIndex: nil, nonSystemEntryIDs: node1IDs, path: node1Path, maxFirstKeptEntryId: nil) == nil)

        // Node 2 path: [u1, a1, u2, a2(call1), tr1] (a2 is owning assistant of active tool group).
        let node2Path: [ConversationEntry] = node1Path + [
            ConversationEntry(id: "a2", parentId: "u2", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.toolCall(PIToolCallContent(id: "call_1", name: "lookup", arguments: .object([:])))],
                api: "openai-completions", provider: "fd", model: "m", stopReason: "toolUse", timestamp: baseMs,
            )))),
            ConversationEntry(id: "tr1", parentId: "a2", timestamp: ts, body: .message(.toolResult(PIToolResultMessage(
                toolCallId: "call_1", toolName: "lookup", content: [.text(PITextContent(text: "res"))], isError: false, timestamp: baseMs,
            )))),
        ]
        let node2IDs: [String?] = ["u1", "a1", "u2", "a2", "tr1"]
        // nil, out-of-bounds, or pointing at tr1 MUST clamp to owning assistant a2.
        #expect(KWWKContextCompactor.resolveFirstKeptEntryId(firstKeptMessageIndex: nil, nonSystemEntryIDs: node2IDs, path: node2Path, maxFirstKeptEntryId: "a2") == "a2")
        #expect(KWWKContextCompactor.resolveFirstKeptEntryId(firstKeptMessageIndex: 4, nonSystemEntryIDs: node2IDs, path: node2Path, maxFirstKeptEntryId: "a2") == "a2")
        #expect(KWWKContextCompactor.resolveFirstKeptEntryId(firstKeptMessageIndex: 2, nonSystemEntryIDs: node2IDs, path: node2Path, maxFirstKeptEntryId: "a2") == "u2")
    }

    @Test
    func `item 3: summaryReasoning passes medium for reasoning or mandatory-reasoning models and Node 2 updates currentSystemPrompt`() async throws {
        let nonReasoning = KWWKAI.Model(id: "gpt-4.1", name: "gpt-4.1", api: "openai-completions", provider: "fd", baseURL: "https://example.com", reasoning: false, contextWindow: 128_000)
        let reasoningModel = KWWKAI.Model(id: "kimi-for-coding", name: "kimi", api: "anthropic-messages", provider: "fd", baseURL: "https://api.kimi.ai", reasoning: true, contextWindow: 262_144)

        #expect(KWWKContextPolicy.summaryReasoning(for: nonReasoning, mandatoryReasoning: false) == ReasoningLevel?.none)
        #expect(KWWKContextPolicy.summaryReasoning(for: reasoningModel, mandatoryReasoning: false) == ReasoningLevel.medium)
        #expect(KWWKContextPolicy.summaryReasoning(for: nonReasoning, mandatoryReasoning: true) == ReasoningLevel.medium)
        #expect(KWWKContextPolicy.summaryReasoning(for: reasoningModel, mandatoryReasoning: true) == ReasoningLevel.medium)

        // Verify KWWKContextCompactor forwards summaryReasoning to compactionStreamFn and updates currentSystemPrompt on Node 2 compaction.
        let baseMs: Int64 = 1_750_000_000_000
        let ts = ConversationTimestamp.string(milliseconds: baseMs)
        let model = KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint, capabilities: [.developerRole], contextWindow: 4_096))
        #expect(model.reasoning == true)
        #expect(KWWKContextPolicy.summaryReasoning(for: model, mandatoryReasoning: false) == .medium)

        let sys1 = PISystemMessage(content: .text("Initial system prompt."), timestamp: baseMs)
        let preEntries: [ConversationEntry] = [
            ConversationEntry(id: "s0", parentId: nil, timestamp: ts, body: .message(.system(sys1))),
            ConversationEntry(id: "u1", parentId: "s0", timestamp: ts, body: .message(.user(PIUserMessage(content: .text(P.long("Old q", words: 1_400)), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: P.long("Old a", words: 1_400)))], api: model.api, provider: model.provider, model: model.id, stopReason: "stop", timestamp: baseMs,
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Run tool"), timestamp: baseMs)))),
        ]
        let postToolEntries = preEntries + [
            ConversationEntry(id: "a2", parentId: "u2", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.toolCall(PIToolCallContent(id: "call_1", name: "report", arguments: .object([:])))],
                api: model.api, provider: model.provider, model: model.id, stopReason: "toolUse", timestamp: baseMs,
            )))),
            ConversationEntry(id: "tr1", parentId: "a2", timestamp: ts, body: .message(.toolResult(PIToolResultMessage(
                toolCallId: "call_1", toolName: "report", content: [.text(PITextContent(text: P.long("Report", words: 700)))], isError: false, timestamp: baseMs,
            )))),
        ]
        let bridge = KWWKProjectionBridge(target: model, capabilities: [.developerRole], attachmentData: { _ in nil })
        let initialTree = try Self.tree(preEntries)
        let initialOutput = await bridge.convert(initialTree)
        let diskTree = try Self.tree(postToolEntries)
        let diskProj = diskTree.projection(leafId: "tr1")
        let diskOutput = await bridge.convert(diskProj)

        let postCompactionOutput = KWWKProjectionBridge.Output(
            systemPrompt: "Updated Node 2 system prompt.",
            systemParts: ["Updated Node 2 system prompt."],
            messages: [
                .user(KWWKAI.UserMessage(text: "<previous-session-summary>\nCompact recap.\n</previous-session-summary>", timestamp: baseMs, source: .compaction)),
                diskOutput.messages[diskOutput.messages.count - 2],
                diskOutput.messages[diskOutput.messages.count - 1],
            ],
            entryIDs: [nil, "a2", "tr1"],
            lastPostCompactionUsage: nil,
            losses: [],
            historyCount: 1,
        )

        let capturedReasoning = ModelTest.Locked<ReasoningLevel?>(nil)
        let didPersist = ModelTest.Locked(false)
        let compactor = KWWKContextCompactor(
            model: model,
            modelID: "m",
            contextLimit: 4_096,
            capabilities: [.developerRole],
            placement: .finalUserMessage,
            tools: [],
            summaryReasoning: KWWKContextPolicy.summaryReasoning(for: model, mandatoryReasoning: false),
            compactionStreamFn: { reqModel, _, options in
                capturedReasoning.withLock { $0 = options?.reasoning }
                let (stream, continuation) = AssistantMessageStream.makeStream()
                let reply = KWWKAI.AssistantMessage(
                    content: [.text(KWWKAI.TextContent(text: "## Goal\nCompact recap."))],
                    api: reqModel.api, provider: reqModel.provider, model: reqModel.id, stopReason: .stop, timestamp: 1,
                )
                continuation.push(.done(reason: .stop, message: reply))
                continuation.end(reply)
                return stream
            },
            initialOutput: initialOutput,
            setCompactingActivity: { _ in },
            currentProjection: {
                if didPersist.withLock({ $0 }) {
                    return KWWKContextCompactor.ProjectionSnapshot(output: postCompactionOutput, path: diskTree.path(to: "tr1"), rawProjection: diskProj)
                }
                return KWWKContextCompactor.ProjectionSnapshot(output: diskOutput, path: diskTree.path(to: "tr1"), rawProjection: diskProj)
            },
            persistCompaction: { _ in didPersist.withLock { $0 = true } },
        )
        #expect(compactor.currentSystemPrompt == "Initial system prompt.")
        _ = await compactor.transformContext(diskOutput.messages, cancellation: nil)
        #expect(capturedReasoning.withLock { $0 } == .medium)
        #expect(didPersist.withLock { $0 } == true)
        #expect(compactor.currentSystemPrompt == "Updated Node 2 system prompt.")
    }

    @Test
    func `item 4: lastPostCompactionUsage invalidates on post-anchor system change, context_edit, or erasure, and Node 2 scans from initialMessageCount`() async throws {
        let baseMs: Int64 = 1_750_000_000_000
        let ts = ConversationTimestamp.string(milliseconds: baseMs)
        let modelA = "model-a"
        let target = KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint, contextWindow: 128_000))
        let bridge = KWWKProjectionBridge(target: target, capabilities: [], attachmentData: { _ in nil }, modelID: modelA)

        var usage = PIUsage()
        usage.input = 3_500
        usage.output = 200
        usage.totalTokens = 3_700

        let baseEntries: [ConversationEntry] = [
            ConversationEntry(id: "s0", parentId: nil, timestamp: ts, body: .message(.system(PISystemMessage(
                content: .text("Base prompt"), sections: ["runtimeInfo": .string("v1")], timestamp: baseMs,
            )))),
            ConversationEntry(id: "u1", parentId: "s0", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Q1"), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: "A1"))], api: "openai-completions", provider: "fd", model: "m",
                usage: usage, stopReason: "stop", timestamp: baseMs, fd: MessageFD(modelId: modelA),
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Q2"), timestamp: baseMs)))),
        ]

        // Baseline: valid usage anchor at a1.
        let baselineOut = await bridge.convert(try Self.tree(baseEntries))
        #expect(baselineOut.lastPostCompactionUsage?.usage.input == 3_500)

        // 4a. Post-anchor system change (sections/tools) invalidates lastPostCompactionUsage.
        let withSystemChange = baseEntries + [
            ConversationEntry(id: "s1", parentId: "u2", timestamp: ts, body: .message(.system(PISystemMessage(
                content: .text(""),
                sections: ["toolGuidance": .string("Use tools carefully.")],
                toolsAdded: [.object(["name": .string("big_tool"), "description": .string("Big tool")])],
                timestamp: baseMs + 1,
            )))),
        ]
        let sysChangedOut = await bridge.convert(try Self.tree(withSystemChange))
        #expect(sysChangedOut.lastPostCompactionUsage == nil, "post-anchor system/tools change must invalidate usage anchor")

        // 4b. Post-anchor context_edit targeting a pre-anchor entry invalidates lastPostCompactionUsage.
        let withPreAnchorEdit = baseEntries + [
            ConversationEntry(id: "e1", parentId: "u2", timestamp: ts, body: .contextEdit(
                targetId: "u1",
                replacement: ConversationContextReplacement(content: .text("Q1 edited")),
            )),
        ]
        let preEditOut = await bridge.convert(try Self.tree(withPreAnchorEdit))
        #expect(preEditOut.lastPostCompactionUsage == nil, "context_edit targeting pre-anchor message must invalidate usage anchor")

        // Post-anchor context_edit targeting a post-anchor entry (u2) preserves a1's usage anchor.
        let withPostAnchorEdit = baseEntries + [
            ConversationEntry(id: "e2", parentId: "u2", timestamp: ts, body: .contextEdit(
                targetId: "u2",
                replacement: ConversationContextReplacement(content: .text("Q2 edited")),
            )),
        ]
        let postEditOut = await bridge.convert(try Self.tree(withPostAnchorEdit))
        #expect(postEditOut.lastPostCompactionUsage?.usage.input == 3_500, "context_edit targeting post-anchor message keeps anchor valid")

        // 4c. Pre-anchor erasure invalidates lastPostCompactionUsage; post-anchor erasure preserves it.
        let baseData = try Self.treeData(baseEntries)
        let erasedPreAnchor = ConversationTree(data: ConversationErasure.erase(ids: ["u1"], rev: 99, in: baseData))
        let erasedPreOut = await bridge.convert(erasedPreAnchor)
        #expect(erasedPreOut.lastPostCompactionUsage == nil, "pre-anchor erasure must invalidate usage anchor")

        let erasedPostAnchor = ConversationTree(data: ConversationErasure.erase(ids: ["u2"], rev: 99, in: baseData))
        let erasedPostOut = await bridge.convert(erasedPostAnchor)
        #expect(erasedPostOut.lastPostCompactionUsage?.usage.input == 3_500, "post-anchor erasure keeps anchor valid")

        // 4d. Node 2 liveUsageSearchStart uses initialMessageCount when compactedBase == nil, ignoring stale usage
        // stamped on projected history entries (< initialMessageCount).
        let staleHistoryAssistant = KWWKAI.Message.assistant(KWWKAI.AssistantMessage(
            content: [.text(KWWKAI.TextContent(text: "Old short reply"))],
            api: target.api, provider: target.provider, model: target.id,
            usage: KWWKAI.Usage(input: 50_000, output: 100),
            stopReason: .stop, timestamp: baseMs,
        ))
        let initialMessages: [KWWKAI.Message] = [
            .user(KWWKAI.UserMessage(text: "Q1", timestamp: baseMs)),
            staleHistoryAssistant,
            .user(KWWKAI.UserMessage(text: "Q2", timestamp: baseMs + 1)),
        ]
        let initialOut = KWWKProjectionBridge.Output(
            systemPrompt: "Sys", systemParts: ["Sys"], messages: initialMessages,
            entryIDs: ["u1", "a1", "u2"], lastPostCompactionUsage: nil, losses: [], historyCount: 2,
        )
        let liveMessages = initialMessages + [
            .assistant(KWWKAI.AssistantMessage(
                content: [.toolCall(KWWKAI.ToolCall(id: "c1", name: "ping", arguments: .object([:])))],
                api: target.api, provider: target.provider, model: target.id,
                usage: KWWKAI.Usage(), stopReason: .toolUse, timestamp: baseMs + 2,
            )),
            .toolResult(KWWKAI.ToolResultMessage(
                toolCallId: "c1", toolName: "ping", content: [.text(KWWKAI.TextContent(text: "pong"))], isError: false, timestamp: baseMs + 3,
            )),
        ]
        let node2Compactor = KWWKContextCompactor(
            model: target,
            modelID: modelA,
            contextLimit: 4_096,
            capabilities: [],
            placement: .finalUserMessage,
            tools: [],
            summaryReasoning: nil,
            compactionStreamFn: { reqModel, _, _ in
                Issue.record("Node 2 must not read pre-initialMessageCount usage and trigger compaction")
                let (stream, continuation) = AssistantMessageStream.makeStream()
                let empty = KWWKAI.AssistantMessage(content: [], api: reqModel.api, provider: reqModel.provider, model: reqModel.id, stopReason: .error, timestamp: 1)
                continuation.end(empty)
                return stream
            },
            initialOutput: initialOut,
            setCompactingActivity: { _ in },
            currentProjection: {
                KWWKContextCompactor.ProjectionSnapshot(
                    output: initialOut,
                    path: [],
                    rawProjection: ConversationTree(contents: ConversationFileContents(header: nil, lines: [])).projection(),
                )
            },
            persistCompaction: { _ in Issue.record("must not persist compaction") },
        )
        _ = await node2Compactor.transformContext(liveMessages, cancellation: nil)
        let reqState = node2Compactor.takeRequest()
        #expect(!reqState.overflow && !reqState.cancelled && reqState.followsToolCalls)
    }

    @Test @MainActor
    func `item 8: zero threshold returns Int max, Node 1 handles toolResult parent, search skips compaction rows, and zh-Hant uses 新增對話`() async throws {
        // 8a. compactThreshold(for:) returns Int.max when contextLimit <= 0.
        #expect(KWWKContextPolicy.compactThreshold(for: 0) == Int.max)
        #expect(KWWKContextPolicy.compactThreshold(for: -1) == Int.max)
        #expect(KWWKContextPolicy.compactThreshold(for: -4_096) == Int.max)

        // 8b. Node 1 uses KWWKContextPolicy.followsToolCalls(rawMessages) when parent is a toolResult (e.g. retry).
        let baseMs: Int64 = 1_750_000_000_000
        let ts = ConversationTimestamp.string(milliseconds: baseMs)
        let target = KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint, contextWindow: 4_096))
        let bridge = KWWKProjectionBridge(target: target, capabilities: [], attachmentData: { _ in nil })
        let retryToolEntries: [ConversationEntry] = [
            ConversationEntry(id: "u1", parentId: nil, timestamp: ts, body: .message(.user(PIUserMessage(content: .text(P.long("Old q", words: 1_400)), timestamp: baseMs)))),
            ConversationEntry(id: "a1", parentId: "u1", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.text(PITextContent(text: P.long("Old a", words: 1_400)))], api: target.api, provider: target.provider, model: target.id, stopReason: "stop", timestamp: baseMs,
            )))),
            ConversationEntry(id: "u2", parentId: "a1", timestamp: ts, body: .message(.user(PIUserMessage(content: .text("Call tool"), timestamp: baseMs)))),
            ConversationEntry(id: "a2", parentId: "u2", timestamp: ts, body: .message(.assistant(PIAssistantMessage(
                content: [.toolCall(PIToolCallContent(id: "call_r", name: "report", arguments: .object([:])))],
                api: target.api, provider: target.provider, model: target.id, stopReason: "toolUse", timestamp: baseMs,
            )))),
            ConversationEntry(id: "tr1", parentId: "a2", timestamp: ts, body: .message(.toolResult(PIToolResultMessage(
                toolCallId: "call_r", toolName: "report", content: [.text(PITextContent(text: P.long("Huge tool result", words: 4_500)))], isError: false, timestamp: baseMs,
            )))),
        ]
        let retryTree = try Self.tree(retryToolEntries)
        let retryOut = await bridge.convert(retryTree)
        #expect(KWWKContextPolicy.followsToolCalls(retryOut.messages) == true)
        let retryCompactor = KWWKContextCompactor(
            model: target,
            modelID: "m",
            contextLimit: 4_096,
            capabilities: [],
            placement: .finalUserMessage,
            tools: [],
            summaryReasoning: nil,
            compactionStreamFn: { reqModel, _, _ in
                Issue.record("irreducible oversized toolResult must fast-fail in Node 1 without calling summary")
                let (stream, continuation) = AssistantMessageStream.makeStream()
                let empty = KWWKAI.AssistantMessage(content: [], api: reqModel.api, provider: reqModel.provider, model: reqModel.id, stopReason: .error, timestamp: 1)
                continuation.end(empty)
                return stream
            },
            initialOutput: retryOut,
            setCompactingActivity: { _ in },
            currentProjection: {
                KWWKContextCompactor.ProjectionSnapshot(output: retryOut, path: retryTree.path(to: "tr1"), rawProjection: retryTree.projection(leafId: "tr1"))
            },
            persistCompaction: { _ in Issue.record("must not persist on irreducible toolResult fast-fail") },
        )
        do {
            _ = try await retryCompactor.prepareBeforeFirstRequest(initialOutput: retryOut)
            Issue.record("expected fast-fail overflowError when Node 1 starts on oversized toolResult")
        } catch {
            #expect(error.localizedDescription == KWWKContextPolicy.overflowErrorMessage)
        }

        // 8c. ConversationArchive localizes unopened compaction rows and ConversationManager search skips `.compaction` rows.
        let conv = Conversation(deviceId: Storage.deviceId)
        conv.update(\.title, to: "Normal Chat")
        let userMsg = Message(deviceId: Storage.deviceId)
        userMsg.update(\.conversationId, to: conv.id)
        userMsg.update(\.role, to: .user)
        userMsg.update(\.document, to: "Hello world")
        let compMsg = Message(deviceId: Storage.deviceId)
        compMsg.update(\.conversationId, to: conv.id)
        compMsg.update(\.role, to: .compaction)
        compMsg.update(\.document, to: KWWKContextPolicy.compactedHintText)
        let searchResults = ConversationManager.buildSearchResults(
            query: "automatically compacted",
            conversations: [conv],
            messagesProvider: { _ in [userMsg, compMsg] },
        )
        #expect(searchResults.isEmpty, "Cmd+K search must skip .compaction rows")
        #expect(ConversationManager.latestNonSystemMessagePreview(in: [userMsg, compMsg]) == "Hello world")

        let archiveScript = Script(
            [
                .stream(Script.text(P.long("Answer A", words: 1_400))),
                .stream(Script.text("Answer B.")),
            ],
            defaultCompactionReply: .stream(Script.text("Summary A.")),
        )
        try await S.run(capabilities: [], context: .short_4k, script: archiveScript) { h in
            try await h.sendAndWait(P.long("Topic A", words: 1_400))
            try await h.sendAndWait(P.long("Topic B", words: 800))
            #expect(P.compactions(h) == [KWWKContextPolicy.compactedHintText])

            let convID = h.conversation.id
            ConversationSessionManager.shared.invalidateSession(for: convID)
            defer { AppLanguage.use(nil) }
            AppLanguage.use("zh-Hans")
            let expectedZhCompacted = KWWKContextPolicy.compactedHintText
            #expect(expectedZhCompacted == "上下文已自动压缩。")

            let archiveRows = await Task.detached { ConversationArchive.dataAreaRows(for: convID) }.value
            let compactionRows = try #require(archiveRows?.messages.filter { $0.role == .compaction })
            #expect(compactionRows.count == 1 && compactionRows[0].document == expectedZhCompacted, "unopened ConversationArchive must localize compaction rows")

            let liveSearchZh = await Task.detached {
                ConversationManager.shared.searchConversations(query: expectedZhCompacted)
            }.value
            #expect(!liveSearchZh.contains { $0.conversation.id == convID }, "searchConversations must skip .compaction rows")
            let liveSearchEn = await Task.detached {
                ConversationManager.shared.searchConversations(query: "Context automatically compacted")
            }.value
            #expect(!liveSearchEn.contains { $0.conversation.id == convID }, "searchConversations must not match default English compaction text")
        }

        // 8d. zh-Hant localization uses 請新增對話 (not 請新建對話).
        if let zhHantPath = Bundle.main.path(forResource: "zh-Hant", ofType: "lproj"),
           let zhHantBundle = Bundle(path: zhHantPath)
        {
            let key = "The conversation exceeds the model's context length limit. Start a new conversation or switch to a model with a larger context window."
            let localized = zhHantBundle.localizedString(forKey: key, value: nil, table: nil)
            #expect(localized.contains("請新增對話"), "zh-Hant overflow copy must use 請新增對話: \(localized)")
            #expect(!localized.contains("請新建對話"), "zh-Hant overflow copy must not contain 請新建對話: \(localized)")
        }
    }

    // MARK: Helpers

    private static func treeData(_ entries: [ConversationEntry]) throws -> Data {
        let header = PISessionHeader(id: "conv-test", timestamp: ConversationTimestamp.string(milliseconds: 1_750_000_000_000))
        var data = try ConversationLine(encoding: header).raw
        data.append(UInt8(ascii: "\n"))
        for entry in entries {
            data.append(try ConversationLine(encoding: entry).raw)
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }

    private static func tree(_ entries: [ConversationEntry]) throws -> ConversationTree {
        try ConversationTree(data: treeData(entries))
    }
}
