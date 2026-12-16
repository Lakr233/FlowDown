@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing

/// Commit 4 of step 2: every FlowDown model on kwwk. Cloud models (`KWWKModelFactory`, `KWWKModelRegistry`): each on its
/// own provider in a private registry, sending today's URL, headers and body on both APIs. MLX, Apple Intelligence and
/// Private Cloud Compute (`ChatServiceBridgeProvider`): today's client through `ModelManager.streamingInfer`, one local
/// model at a time, today's chunks as kwwk's events, failures sent once. Fakes only: kwwk's HTTP client is
/// `KWWKCapturingHTTPClient` and the bridge's client a `ChatServiceSpy` or a closure.
@Suite(.serialized, .globalAppState)
struct KWWKModelsTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias Scope = ChatServiceBridgeProvider.Scope

    static func lowercased(_ headers: [String: String]) -> [String: String] {
        Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, new in new })
    }

    static func input(_ data: Data) -> [[String: Any]] {
        KWWKBridgeTests.object(data)["input"] as? [[String: Any]] ?? []
    }

    /// The `type` of every content part of every Responses input item.
    static func inputPartTypes(_ data: Data) -> [String] {
        input(data).flatMap { item in (item["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String } }
    }

    /// The JSON of today's messages, reasoning included, for comparing them (`ChatRequestBody.Message` is not `Equatable`).
    static func json(_ messages: [ChatRequestBody.Message]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.userInfo[.preservesReasoningContent] = true
        return (try? encoder.encode(messages)).map { String(decoding: $0, as: UTF8.self) } ?? "<not encodable>"
    }

    // MARK: Responses API Content

    /// The Responses API counterpart of `KWWKBridgeTests`' seed test: today's `RemoteResponsesChatClient` body against
    /// kwwk's after `KWWKRequestRewrite`, for every seed conversation and every configuration. The rewrite gives kwwk's
    /// body today's `instructions`, item ids, `annotations`, image `detail`, no `store` and today's encoder; what is left
    /// is on `compareResponses`' allow-list.
    @Test @MainActor
    func `Responses API seed conversations: kwwk sends today's body for every capability and context option, the allow-list apart`() async throws {
        let seed = try await KWWKBridgeTests.seed()
        var all: [KWWKParity.Pair] = []
        var byTitle: [String: [KWWKParity.Pair]] = [:]
        for snapshot in seed.snapshots {
            let title = snapshot.conversation.title
            let pairs = try await KWWKParity.pairs(
                title, snapshot, model: KWWKBridgeTests.modelIdentifier(of: snapshot, models: seed.models), tools: KWWKBridgeTests.tools(for: snapshot),
                configurations: KWWKBridgeTests.configurations, models: seed.models, responseFormat: .responses,
            )
            KWWKParity.expectNoOtherDifferences("Responses \(title)", pairs)
            byTitle[title] = pairs
            all += pairs
            FDConv.report("kwwk responses \(title): \(pairs.count) requests, allowed [\(KWWKParity.describe(KWWKParity.allowedTotals(pairs)))], \(pairs.map(\.comparison.differences.count).reduce(0, +)) other differences, \(pairs.map(\.output.losses.count).reduce(0, +)) losses")
        }
        #expect(seed.snapshots.count >= 7)
        #expect(all.count == seed.snapshots.count * KWWKBridgeTests.configurations.count)
        let totals = KWWKParity.allowedTotals(all)
        FDConv.report("kwwk responses seed: \(seed.snapshots.count) conversations, \(all.count) requests, allowed [\(KWWKParity.describe(totals))], \(all.filter { !$0.comparison.differences.isEmpty }.count) with other differences, \(all.filter { $0.kwwk.body == $0.today.body }.count) byte-identical")
        // What the rewrite makes today's leaves nothing of the chat-completions allowances that do not apply here.
        for allowance in [KWWKWireComparison.Allowance.developerPromptFirst, .nullCallContent, .deepSeekReasoning] {
            #expect(totals[allowance] == nil, "\(allowance.rawValue)")
        }
        for pair in all {
            #expect(pair.kwwk.url.absoluteString == KWWKParity.responsesEndpoint && pair.today.url == pair.kwwk.url)
            let body = KWWKBridgeTests.object(pair.kwwk.body)
            #expect(body["store"] == nil && body["reasoning"] == nil && body["include"] == nil && body["prompt_cache_key"] == nil, "\(pair.configuration)")
            #expect(!Self.input(pair.kwwk.body).contains { ["system", "developer"].contains($0["role"] as? String ?? "") }, "\(pair.configuration): the prompt is in instructions")
            // Every image and audio is sent, as today.
            let media = { (data: Data) in Self.inputPartTypes(data).filter { $0 == "input_image" || $0 == "input_audio" } }
            #expect(media(pair.kwwk.body) == media(pair.today.body), "\(pair.configuration)")
        }
        // The two images parallel-tools' script returned: kwwk's carrier after the result for a vision model (today: one
        // user message per image after the results), nothing for the others.
        for pair in try #require(byTitle["Seed parallel-tools"]) {
            let carriers = pair.comparison.allowed[.toolMediaCarrier] ?? 0
            #expect(pair.configuration.capabilities.contains(.visual) ? carriers > 0 : carriers == 0, "\(pair.configuration): \(pair.comparison)")
        }
        // Conversations without tools come out byte for byte.
        for pair in try #require(byTitle["Seed reasoning"]) {
            #expect(pair.kwwk.body == pair.today.body, "\(pair.configuration): \(pair.comparison)")
        }
    }

    // MARK: Cloud Requests

    /// For each API, with and without the model's body fields and headers: today's URL, today's headers (kwwk's
    /// `accept` is not sent, as today), and today's bytes: `/` as it is, or `\/` with body fields, as today's client
    /// writes it (kwwk leaves it as it is since yellowplushq/kwwk#391; with body fields, and on the Responses API, the body
    /// is written again by `KWWKRewritingHTTPClient`).
    @Test @MainActor
    func `cloud requests on both APIs: today's URL, headers and bytes, with and without body fields and headers`() async throws {
        let prompt = "You are FlowDown. See https://flowdown.ai/docs for help."
        let context = KWWKAI.Context(systemPrompt: prompt, messages: [.user(KWWKAI.UserMessage(text: "Hello / bonjour"))])
        let todayMessages: [ChatRequestBody.Message] = [.system(content: .text(prompt)), .user(content: .text("Hello / bonjour"))]
        let settings: [(bodyFields: String, headers: [String: String])] = [
            ("", [:]),
            (#"{"temperature":0.3,"web":{"url":"https://example.org/a"}}"#, ["X-Title": "FlowDown", "HTTP-Referer": "https://flowdown.ai/", "authorization": "Bearer from-headers"]),
            (#"{"top_p":0.9}"#, ["Accept": "application/json"]),
        ]
        for format in [CloudModel.ResponseFormat.chatCompletions, .responses] {
            let endpoint = format == .responses ? "https://api.example.invalid/openai/v1/responses?api-version=2025-04-01" : "https://api.example.invalid/openai/v1/chat/completions?api-version=2025-04-01"
            for setting in settings {
                let configuration = KWWKModelFactory.Configuration(
                    identifier: "gpt-4.1", endpoint: endpoint, token: KWWKParity.token, headers: setting.headers, bodyFields: setting.bodyFields,
                    responseFormat: format,
                )
                let captured = try await KWWKSend.capture(configuration, context: context, tools: nil)
                let today = try TodayWire.request(TodayWire.body(todayMessages, capabilities: [], tools: nil), configuration)
                let label = "\(format) \(setting.bodyFields) \(setting.headers)"
                #expect(captured.url == today.url && captured.url.absoluteString == endpoint, "\(label)")
                #expect(Self.lowercased(captured.headers) == Self.lowercased(today.headers), "\(label): kwwk \(captured.headers), today \(today.headers)")
                #expect(captured.body == today.body, "\(label): kwwk \(String(decoding: captured.body, as: UTF8.self)), today \(String(decoding: today.body, as: UTF8.self))")
                #expect((KWWKWireComparison.writerEscapedSlashes(captured.body) > 0) == !setting.bodyFields.isEmpty, "\(label)")
            }
        }

        // With tools and a tool round: no difference outside the allow-list on either API.
        let (factory, _) = LegacyScenarios.toolGroup()
        let tools = try #require(KWWKParity.flowDownTools())
        for format in [CloudModel.ResponseFormat.chatCompletions, .responses] {
            let pairs = try await KWWKParity.pairs(
                "tool-group-\(format)", factory.snapshot, model: "gpt-4.1", tools: tools, configurations: [ConversationRequestParityTests.Configuration.all[0]],
                models: FDConv.models, bodyFields: #"{"temperature":0.2}"#, headers: ["X-Title": "FlowDown"], responseFormat: format,
            )
            KWWKParity.expectNoOtherDifferences("tool-group-\(format)", pairs)
            for pair in pairs {
                #expect(Self.lowercased(pair.kwwk.headers) == Self.lowercased(pair.today.headers), "\(format)")
            }
        }
    }

    /// No `sessionId` is passed (`KWWKModelFactory.streamFn`): kwwk would name the conversation in `x-grok-conv-id` for
    /// xAI on both APIs, which FlowDown does not send today. Without one, the request to xAI is today's.
    @Test @MainActor
    func `xAI: no conversation header without a session id, and today's request on both APIs`() async throws {
        let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Hi"))])
        let todayMessages: [ChatRequestBody.Message] = [.system(content: .text("You are FlowDown.")), .user(content: .text("Hi"))]
        for (format, endpoint) in [(CloudModel.ResponseFormat.chatCompletions, "https://api.x.ai/v1/chat/completions"), (.responses, "https://api.x.ai/v1/responses")] {
            let configuration = KWWKModelFactory.Configuration(identifier: "grok-4", endpoint: endpoint, token: KWWKParity.token, responseFormat: format)
            let captured = try await KWWKSend.capture(configuration, context: context, tools: nil)
            let today = try TodayWire.request(TodayWire.body(todayMessages, capabilities: [], tools: nil), configuration)
            #expect(!Self.lowercased(captured.headers).keys.contains("x-grok-conv-id"), "\(format)")
            #expect(Self.lowercased(captured.headers) == Self.lowercased(today.headers), "\(format)")
            #expect(captured.body == today.body, "\(format)")
            // Why it stays nil: with one, the header goes out.
            let named = try await KWWKSend.capture(configuration, context: context, tools: nil, options: StreamOptions(sessionId: "conversation-1"))
            #expect(Self.lowercased(named.headers)["x-grok-conv-id"] == "conversation-1", "\(format)")
        }
    }

    /// Each cloud model has its own provider under `fd.<CloudModel.id>` in a registry of the run's own, so two models of the
    /// same name on different hosts each go to their own endpoint with their own token; the bridge answers for the MLX,
    /// Apple Intelligence and Private Cloud Compute scopes; an endpoint that makes no URL fails at once, as today.
    @Test @MainActor
    func `registry: one provider per cloud model under its own scope, and the bridge under each on-device scope`() async throws {
        let first = CloudModel(deviceId: "test", objectId: "cloud-a", model_identifier: "gpt-4.1", endpoint: "https://a.example.invalid/v1/chat/completions", token: "token-a", headers: [:])
        let second = CloudModel(deviceId: "test", objectId: "cloud-b", model_identifier: "gpt-4.1", endpoint: "https://b.example.invalid/v1/responses", token: "token-b", headers: ["X-Title": "B"], response_format: .responses)
        let third = CloudModel(deviceId: "test", objectId: "cloud-c", model_identifier: "qwen-plus", endpoint: "https://c.example.invalid/compatible-mode/v1/chat/completions", token: "token-c", headers: [:], bodyFields: #"{"enable_search":true}"#)
        let broken = CloudModel(deviceId: "test", objectId: "cloud-broken", model_identifier: "m", endpoint: "", token: "", headers: [:])
        let client = KWWKCapturingHTTPClient()
        let registry = await KWWKModelRegistry.registry(cloudModels: [first, second, third, broken], tools: nil, client: client)
        let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Hi"))])
        for cloud in [first, second, third] {
            let model = KWWKModelFactory.model(.init(cloud))
            #expect(model.provider == "fd.\(cloud.id)" && model.provider == KWWKModelFactory.providerScope(for: cloud.id))
            let stream = try await KWWKAI.stream(model: model, context: context, options: nil, registry: registry)
            for await _ in stream {}
            let reply = await stream.result()
            // The canned reply is a chat-completions stream; the Responses provider does not read it as a reply.
            if cloud.response_format == .chatCompletions { #expect(reply.stopReason == .stop, "\(cloud.id): \(reply.errorMessage ?? "")") }
            let captured = try #require(client.requests.last)
            #expect(captured.url.absoluteString == cloud.endpoint)
            #expect(Self.lowercased(captured.headers)["authorization"] == "Bearer \(cloud.token)")
            #expect(KWWKBridgeTests.object(captured.body)["model"] as? String == cloud.model_identifier)
        }
        #expect(Self.lowercased(client.requests[1].headers)["x-title"] == "B")
        #expect(KWWKBridgeTests.object(client.requests[2].body)["enable_search"] as? Bool == true)
        #expect(client.requests.count == 3)
        // Scopes do not answer for each other.
        #expect(await registry.provider(scope: "fd.cloud-a", api: KWWKModelFactory.responsesAPI) == nil)
        #expect(await registry.provider(scope: "flowdown", api: KWWKModelFactory.completionsAPI) == nil)
        for scope in Scope.allCases {
            #expect(await registry.provider(scope: scope.rawValue, api: ChatServiceBridgeProvider.apiName) != nil, "\(scope)")
        }

        let failed = try await KWWKAI.stream(model: KWWKModelFactory.model(.init(broken)), context: context, options: nil, registry: registry)
        for await _ in failed {}
        let message = await failed.result()
        #expect(message.stopReason == .error && message.errorMessage == RemoteCompletionsChatClient.Error.invalidURL.localizedDescription)
        #expect(message.failure?.shouldRetry == false && message.failure?.isRetryable == false)
        #expect(client.requests.count == 3)
    }

    /// `ModelManager.chatService(for:)`'s order: Apple Intelligence, Private Cloud Compute, the settings' cloud models, then
    /// downloaded MLX models; and the kwwk model each gets.
    @Test @MainActor
    func `routes and models: Apple Intelligence, Private Cloud Compute, cloud and MLX models, in today's order`() async throws {
        try await ModelTest.withIsolatedManager { manager, _ in
            let cloud = CloudModel(
                deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: "https://api.example.invalid/v1/responses", token: "t", headers: [:],
                context: .long_200k, capabilities: [.visual, .tool, .developerRole], response_format: .responses,
            )
            let painter = CloudModel(
                deviceId: Storage.deviceId, model_identifier: "image-model", endpoint: "https://api.example.invalid/v1/chat/completions", headers: [:],
                bodyFields: #"{"modalities":["image","text"]}"#,
            )
            manager.insertCloudModel(cloud)
            manager.insertCloudModel(painter)
            defer {
                manager.removeCloudModel(identifier: cloud.id)
                manager.removeCloudModel(identifier: painter.id)
            }
            manager.localModels.send([ModelTest.localModel("mlx-community/Qwen3-VL-4B", "mlx-community/Qwen3-VL-4B", capabilities: [.visual], context: .medium_64k)])

            #expect(KWWKModelRegistry.route(for: PrivateCloudComputeCenter.modelIdentifier, manager: manager) == .chatService(.privateCloudCompute))
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                #expect(KWWKModelRegistry.route(for: AppleIntelligenceModel.shared.modelIdentifier, manager: manager) == .chatService(.appleIntelligence))
                let model = try #require(KWWKModelRegistry.model(for: AppleIntelligenceModel.shared.modelIdentifier, manager: manager))
                #expect(model.provider == Scope.appleIntelligence.rawValue && model.api == ChatServiceBridgeProvider.apiName && model.input == [.text])
            }
            #expect(KWWKModelRegistry.route(for: cloud.id, manager: manager) == .cloud(cloud.id))
            #expect(KWWKModelRegistry.route(for: "mlx-community/Qwen3-VL-4B", manager: manager) == .chatService(.mlx))
            #expect(KWWKModelRegistry.route(for: "no-such-model", manager: manager) == nil)
            #expect(KWWKModelRegistry.model(for: "no-such-model", manager: manager) == nil)

            let pcc = try #require(KWWKModelRegistry.model(for: PrivateCloudComputeCenter.modelIdentifier, manager: manager))
            #expect(pcc.id == PrivateCloudComputeCenter.modelIdentifier && pcc.provider == Scope.privateCloudCompute.rawValue && pcc.api == ChatServiceBridgeProvider.apiName)
            #expect(pcc.contextWindow == manager.modelContextLength(identifier: PrivateCloudComputeCenter.modelIdentifier))
            let cloudModel = try #require(KWWKModelRegistry.model(for: cloud.id, manager: manager))
            #expect(cloudModel.id == "gpt-4.1" && cloudModel.provider == "fd.\(cloud.id)" && cloudModel.api == KWWKModelFactory.responsesAPI)
            #expect(cloudModel.input == [.text, .image] && cloudModel.contextWindow == ModelContextLength.long_200k.rawValue && cloudModel.reasoning)
            let mlx = try #require(KWWKModelRegistry.model(for: "mlx-community/Qwen3-VL-4B", manager: manager))
            #expect(mlx.id == "mlx-community/Qwen3-VL-4B" && mlx.provider == Scope.mlx.rawValue && mlx.api == ChatServiceBridgeProvider.apiName)
            #expect(mlx.input == [.text, .image] && mlx.contextWindow == ModelContextLength.medium_64k.rawValue && mlx.compat?.maxImagesPerRequest == Int.max)

            #expect(KWWKModelRegistry.unsupported(painter.id, manager: manager) == .generatesImages)
            #expect(KWWKModelRegistry.unsupported(cloud.id, manager: manager) == nil)
            #expect(KWWKModelRegistry.unsupported("mlx-community/Qwen3-VL-4B", manager: manager) == nil)
            #expect(KWWKModelRegistry.unsupported(PrivateCloudComputeCenter.modelIdentifier, manager: manager) == nil)
        }
    }

    /// PM decision 3: a model set to answer with images is not run on the kwwk path in step 2. The flag is the body
    /// fields the model editor's Modalities menu writes; ModelCapabilities has none.
    @Test
    func `image generation: a model set to answer with images is unsupported on the kwwk path`() {
        let cases: [(String, Bool)] = [
            (#"{"modalities":["image","text"]}"#, true),
            (#"{"output_modalities":["image"]}"#, true),
            (#"{"modalities":"image"}"#, true),
            (#"{"modalities":[" Image "]}"#, true),
            (#"{"modalities":["text"],"output_modalities":["text"]}"#, false),
            (#"{"image":true,"note":"image"}"#, false),
            (#"["image"]"#, false),
            ("not json", false),
            ("", false),
        ]
        for (fields, expected) in cases {
            #expect(KWWKModelFactory.generatesImages(bodyFields: fields) == expected, "\(fields)")
            let configuration = KWWKModelFactory.Configuration(identifier: "m", endpoint: KWWKParity.endpoint, bodyFields: fields)
            #expect(configuration.unsupported == (expected ? .generatesImages : nil), "\(fields)")
        }
        // The menu's own output, both directions.
        for direction in BodyFieldsPreset.ModalityDirection.allCases {
            var fields: [String: Any] = [:]
            BodyFieldsPreset.toggleModality(direction: direction, modality: .image, in: &fields)
            let data = try? JSONSerialization.data(withJSONObject: fields)
            #expect(KWWKModelFactory.generatesImages(bodyFields: data.map { String(decoding: $0, as: UTF8.self) } ?? ""), "\(direction)")
        }
    }

    // MARK: Bridge Events

    static let lookup = ChatRequestBody.Tool.function(
        name: "lookup", description: "Looks a thing up.",
        parameters: ["type": .string("object"), "properties": .object(["q": .object(["type": .string("string")])]), "required": .array([.string("q")])],
        strict: false,
    )

    static func bridgeModel(_ scope: Scope = .mlx, capabilities: Set<ModelCapabilities> = []) -> KWWKAI.Model {
        ChatServiceBridgeProvider.model(identifier: "local-model", scope: scope, capabilities: capabilities, contextWindow: 8192)
    }

    static let pingContext = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Ping"))])

    static func run(
        _ provider: ChatServiceBridgeProvider, model: KWWKAI.Model = KWWKModelsTests.bridgeModel(), context: KWWKAI.Context = KWWKModelsTests.pingContext,
        options: StreamOptions? = nil,
    ) async -> (events: [AssistantMessageEvent], message: KWWKAI.AssistantMessage) {
        let stream = provider.stream(model: model, context: context, options: options)
        var events: [AssistantMessageEvent] = []
        for await event in stream {
            events.append(event)
        }
        return (events, await stream.result())
    }

    static func chunks(_ chunks: [ChatResponseChunk]) -> ChatServiceBridgeProvider.Infer {
        { _, _, _ in makeResponseStream(chunks) }
    }

    /// C3's mapping, every chunk kind: reasoning and text open and close their blocks; a call is start, the arguments as
    /// the delta, end; arguments that are not a JSON object stay in `unparsedArguments` with `{}`; empty arguments are
    /// repaired from the schema first, as today; an image adds no block but is signalled; the end is `.toolUse` with calls.
    @Test
    func `bridge events: reasoning, text, calls with object, non-object and empty arguments, images, and the stop reason`() async throws {
        let signals = ModelTest.Locked([ChatServiceBridgeProvider.Signal]())
        let image = ChatClientKit.ImageContent(data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        let provider = ChatServiceBridgeProvider(scope: .mlx, definitions: [Self.lookup], infer: Self.chunks([
            .reasoning("Let me "), .reasoning(""), .reasoning("think."),
            .text("Hello"), .text(""), .text(" there."),
            .reasoning("More."),
            .tool(ToolRequest(id: "call_1", name: "lookup", args: #"{"q":"x"}"#)),
            .tool(ToolRequest(id: "call_2", name: "lookup", args: "not json")),
            .tool(ToolRequest(id: "call_3", name: "lookup", args: "[1,2]")),
            .tool(ToolRequest(id: "call_4", name: "lookup", args: "  ")),
            .image(image),
            .text("Done."),
        ]), onSignal: { signal in signals.withLock { $0.append(signal) } })
        let (events, message) = await Self.run(provider, context: KWWKAI.Context(
            systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Ping"))], tools: KWWKToolConversion.tools(from: [Self.lookup]),
        ))
        #expect(events.map(\.type) == [
            "start",
            "thinking_start", "thinking_delta", "thinking_delta", "thinking_end",
            "text_start", "text_delta", "text_delta", "text_end",
            "thinking_start", "thinking_delta", "thinking_end",
            "toolcall_start", "toolcall_delta", "toolcall_end",
            "toolcall_start", "toolcall_delta", "toolcall_end",
            "toolcall_start", "toolcall_delta", "toolcall_end",
            "toolcall_start", "toolcall_delta", "toolcall_end",
            "text_start", "text_delta", "text_end",
            "done",
        ])
        let repaired = ToolCallArgumentRepair.normalize(arguments: "  ", forToolNamed: "lookup", using: [Self.lookup])
        let repairedValue = try JSONDecoder().decode(JSONValue.self, from: Data(repaired.utf8))
        guard case .object = repairedValue else {
            Issue.record("the repaired arguments are not an object: \(repaired)")
            return
        }
        let signature = KWWKProjectionBridge.reasoningSignature
        #expect(message.content == [
            .thinking(KWWKAI.ThinkingContent(thinking: "Let me think.", thinkingSignature: signature)),
            .text(KWWKAI.TextContent(text: "Hello there.")),
            .thinking(KWWKAI.ThinkingContent(thinking: "More.", thinkingSignature: signature)),
            .toolCall(KWWKAI.ToolCall(id: "call_1", name: "lookup", arguments: .object(["q": .string("x")]))),
            .toolCall(KWWKAI.ToolCall(id: "call_2", name: "lookup", arguments: .object([:]), unparsedArguments: "not json")),
            .toolCall(KWWKAI.ToolCall(id: "call_3", name: "lookup", arguments: .object([:]), unparsedArguments: "[1,2]")),
            .toolCall(KWWKAI.ToolCall(id: "call_4", name: "lookup", arguments: repairedValue)),
            .text(KWWKAI.TextContent(text: "Done.")),
        ])
        #expect(message.stopReason == .toolUse && message.errorMessage == nil && message.failure == nil)
        #expect(message.api == ChatServiceBridgeProvider.apiName && message.provider == Scope.mlx.rawValue && message.model == "local-model")
        #expect(signals.value == [.generatedImage(image)])
        // The deltas carry the arguments as they came; the end carries the call.
        let deltas = events.compactMap { event -> String? in
            if case let .toolCallDelta(_, delta, _) = event { return delta }
            return nil
        }
        #expect(deltas == [#"{"q":"x"}"#, "not json", "[1,2]", repaired])
        if case let .done(reason, done) = events.last { #expect(reason == .toolUse && done == message) } else { Issue.record("no done event") }

        // Text only ends with `.stop`; empty deltas add nothing; an empty reply still starts and stops.
        let text = await Self.run(ChatServiceBridgeProvider(scope: .appleIntelligence, infer: Self.chunks([.text(""), .text("Hi"), .reasoning("")])), model: Self.bridgeModel(.appleIntelligence))
        #expect(text.events.map(\.type) == ["start", "text_start", "text_delta", "text_end", "done"])
        #expect(text.message.stopReason == .stop && text.message.content == [.text(KWWKAI.TextContent(text: "Hi"))])
        let empty = await Self.run(ChatServiceBridgeProvider(scope: .mlx, infer: Self.chunks([])))
        #expect(empty.events.map(\.type) == ["start", "done"] && empty.message.stopReason == .stop && empty.message.content.isEmpty)
        // Only an image: no block, a signal, a plain stop.
        let imageOnly = ModelTest.Locked(0)
        let painted = await Self.run(ChatServiceBridgeProvider(scope: .mlx, infer: Self.chunks([.image(image)]), onSignal: { _ in imageOnly.withLock { $0 += 1 } }))
        #expect(painted.message.content.isEmpty && painted.message.stopReason == .stop && imageOnly.value == 1)
    }

    /// A failure keeps what came before it, carries the error's text as today shows it, and is never retried; Private
    /// Cloud Compute keeps its explanation (`failureText`), marked so commit 6 shows it as today's hint.
    @Test
    func `bridge errors: today's text, what came before kept, never retryable, Private Cloud Compute keeps its explanation`() async throws {
        struct Overloaded: LocalizedError { var errorDescription: String? { "  The server is overloaded (503). Try again.\n" } }
        let midway = ChatServiceBridgeProvider(scope: .mlx, infer: { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.text("Partial"))
                continuation.finish(throwing: Overloaded())
            }
        })
        let failed = await Self.run(midway)
        #expect(failed.events.map(\.type) == ["start", "text_start", "text_delta", "error"])
        #expect(failed.message.stopReason == .error && failed.message.errorMessage == "The server is overloaded (503). Try again.")
        #expect(failed.message.content == [.text(KWWKAI.TextContent(text: "Partial"))])
        let failure = try #require(failed.message.failure)
        #expect(failure.shouldRetry == false && failure.isRetryable == false && failure.providerCode == nil)
        // The same text without the flag is a server error kwwk would retry.
        #expect(ProviderFailure(message: failure.message).isRetryable && ProviderRetryPolicy().delay(for: failure, attempt: 0) == nil)
        if case let .error(reason, error) = failed.events.last { #expect(reason == .error && error == failed.message) } else { Issue.record("no error event") }

        // A client that cannot be made fails before any chunk.
        let unmade = await Self.run(ChatServiceBridgeProvider(scope: .mlx, infer: { _, _, _ in throw NSError.localized("Model not found.") }))
        #expect(unmade.events.map(\.type) == ["error"] && unmade.message.errorMessage == "Model not found." && unmade.message.failure?.shouldRetry == false)

        // Private Cloud Compute: today's explanation, and the marker; another scope gets the plain description.
        let pcc = await Self.run(
            ChatServiceBridgeProvider(scope: .privateCloudCompute, infer: { _, _, _ in throw PrivateCloudComputeCenter.NotEntitledError() }),
            model: Self.bridgeModel(.privateCloudCompute),
        )
        #expect(pcc.message.errorMessage == PrivateCloudComputePresentation.notEntitledText)
        #expect(pcc.message.failure?.providerCode == ChatServiceBridgeProvider.privateCloudComputeFailureCode && pcc.message.failure?.shouldRetry == false)
        #expect(ChatServiceBridgeProvider.isPrivateCloudComputeFailureText(pcc.message))
        #expect(!ChatServiceBridgeProvider.isPrivateCloudComputeFailureText(failed.message))
        let elsewhere = await Self.run(ChatServiceBridgeProvider(scope: .mlx, infer: { _, _, _ in throw Overloaded() }))
        #expect(elsewhere.message.failure?.providerCode == nil && !ChatServiceBridgeProvider.isPrivateCloudComputeFailureText(elsewhere.message))
    }

    /// kwwk's cancellation (the user stopping the run) cancels the request: the client's stream ends, the message settles
    /// as `.aborted` with today's text and what came so far.
    @Test
    func `bridge cancellation: the request is cancelled and the reply settles as aborted with what came so far`() async throws {
        let terminated = ModelTest.Locked(false)
        let provider = ChatServiceBridgeProvider(scope: .mlx, infer: { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.text("Still going"))
                continuation.onTermination = { _ in terminated.withLock { $0 = true } }
            }
        })
        let handle = CancellationHandle()
        let stream = provider.stream(model: Self.bridgeModel(), context: Self.pingContext, options: StreamOptions(cancellation: handle))
        var events: [AssistantMessageEvent] = []
        for await event in stream {
            events.append(event)
            if event.type == "text_delta" { handle.cancel(reason: "user") }
        }
        let message = await stream.result()
        #expect(events.map(\.type) == ["start", "text_start", "text_delta", "error"])
        if case let .error(reason, _) = events.last { #expect(reason == .aborted) }
        #expect(message.stopReason == .aborted && message.errorMessage == InferenceUserCancellationError().errorDescription)
        #expect(message.content == [.text(KWWKAI.TextContent(text: "Still going"))])
        #expect(await ModelTest.eventually { terminated.value })

        // Cancelled before it starts: no request.
        let requested = ModelTest.Locked(0)
        let early = CancellationHandle()
        early.cancel()
        let skipped = await Self.run(
            ChatServiceBridgeProvider(scope: .mlx, infer: { _, _, _ in
                requested.withLock { $0 += 1 }
                return makeResponseStream([.text("x")])
            }),
            options: StreamOptions(cancellation: early),
        )
        #expect(skipped.message.stopReason == .aborted && requested.value == 0)
        // The client reporting a cancellation is an abort too, not a failure.
        let thrown = await Self.run(ChatServiceBridgeProvider(scope: .mlx, infer: { _, _, _ in throw CancellationError() }))
        #expect(thrown.message.stopReason == .aborted)
    }

    // MARK: Bridge Requests

    static let wav = KWWKAI.AudioContent(data: "UklGRg==", mimeType: "audio/wav")
    static let png = KWWKAI.ImageContent(data: "iVBORw0KGgo=", mimeType: "image/png")

    static let history = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [
        .user(KWWKAI.UserMessage(text: "<context>\nCurrent time: A\n</context>\n\nFirst")),
        .assistant(KWWKAI.AssistantMessage(content: [
            .thinking(KWWKAI.ThinkingContent(thinking: "Plan", thinkingSignature: KWWKProjectionBridge.reasoningSignature)),
            .text(KWWKAI.TextContent(text: "Answer")),
            .toolCall(KWWKAI.ToolCall(id: "call_1", name: "lookup", arguments: .object(["q": .string("a/b")]))),
            .toolCall(KWWKAI.ToolCall(id: "call_2", name: "lookup", arguments: .object([:]), unparsedArguments: "oops")),
        ], api: ChatServiceBridgeProvider.apiName, provider: Scope.mlx.rawValue, model: "local-model", stopReason: .toolUse)),
        .toolResult(KWWKAI.ToolResultMessage(toolCallId: "call_1", toolName: "lookup", content: [.text(KWWKAI.TextContent(text: "R1")), .image(png)])),
        .toolResult(KWWKAI.ToolResultMessage(toolCallId: "call_2", toolName: "lookup", content: [.text(KWWKAI.TextContent(text: "R2")), .audio(wav)])),
        .user(KWWKAI.UserMessage(content: [.image(png), .text(KWWKAI.TextContent(text: "Look")), .audio(wav)])),
        .user(KWWKAI.UserMessage(text: "<context>\nCurrent time: B\n</context>\n\nSecond")),
    ], tools: [KWWKAI.Tool(name: "lookup", description: "Looks a thing up.", parameters: .object(["type": .string("object")])), KWWKAI.Tool(name: "other", description: "", parameters: .object(["type": .string("object")]))])

    /// The context as today's messages: MLX gets the context in the final user message, as today; Apple Intelligence and
    /// Private Cloud Compute get it in a system message after the prompt, as `appendMessages` puts it, and the user
    /// texts without it. Tool media goes after the results, one user message each, as today, for the models that take it.
    @Test
    func `bridge requests: today's messages, the context placed as today for MLX and for Apple Intelligence and Private Cloud Compute`() throws {
        let imageURL = try #require(URL(string: "data:image/png;base64,iVBORw0KGgo="))
        let assistant = ChatRequestBody.Message.assistant(
            content: .text("Answer"),
            toolCalls: [.init(id: "call_1", function: .init(name: "lookup", arguments: #"{"q":"a/b"}"#)), .init(id: "call_2", function: .init(name: "lookup", arguments: "oops"))],
            reasoning: "Plan",
        )
        let look = ChatRequestBody.Message.user(content: .parts([.imageURL(imageURL), .text("Look"), .audioBase64("UklGRg==", format: "wav")]))
        let mlx = ChatServiceBridgeRequest.messages(Self.history, input: [.text, .image], placement: Scope.mlx.contextPlacement)
        #expect(Self.json(mlx) == Self.json([
            .system(content: .text("You are FlowDown.")),
            .user(content: .text("<context>\nCurrent time: A\n</context>\n\nFirst")),
            assistant,
            .tool(content: .text("R1"), toolCallID: "call_1"),
            .tool(content: .text("R2"), toolCallID: "call_2"),
            .user(content: .parts([.imageURL(imageURL)])),
            look,
            .user(content: .text("<context>\nCurrent time: B\n</context>\n\nSecond")),
        ]))
        for scope in [Scope.appleIntelligence, .privateCloudCompute] {
            let messages = ChatServiceBridgeRequest.messages(Self.history, input: [.text], placement: scope.contextPlacement)
            #expect(Self.json(messages) == Self.json([
                .system(content: .text("You are FlowDown.")),
                .system(content: .text("Current time: B")),
                .user(content: .text("First")),
                assistant,
                .tool(content: .text("R1"), toolCallID: "call_1"),
                .tool(content: .text("R2"), toolCallID: "call_2"),
                look,
                .user(content: .text("Second")),
            ]), "\(scope)")
        }
        // An audio model gets the audio a tool returned.
        let auditory = ChatServiceBridgeRequest.messages(Self.history, input: [.text, .audio], placement: .finalUserMessage)
        #expect(Self.json(Array(auditory[3 ... 5])) == Self.json([
            .tool(content: .text("R1"), toolCallID: "call_1"), .tool(content: .text("R2"), toolCallID: "call_2"),
            .user(content: .parts([.audioBase64("UklGRg==", format: "wav")])),
        ]))

        // The request's own definitions are sent (strict included); a tool it does not define is built from kwwk's.
        let strict = ChatRequestBody.Tool.function(name: "lookup", description: "Looks a thing up.", parameters: ["type": .string("object")], strict: true)
        let tools = try #require(ChatServiceBridgeRequest.tools(Self.history.tools, definitions: [strict]))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(tools) == encoder.encode([strict, .function(name: "other", description: nil, parameters: ["type": .string("object")], strict: nil)]))
        #expect(ChatServiceBridgeRequest.tools([], definitions: [strict]) == nil && ChatServiceBridgeRequest.tools(nil, definitions: nil) == nil)
        #expect(ChatServiceBridgeRequest.contextSection(of: "No context") == nil)
        let section = try #require(ChatServiceBridgeRequest.contextSection(of: "<context>\nA\n\nB\n</context>\n\nText"))
        #expect(section.blocks == "A\n\nB" && section.text == "Text")
    }

    // MARK: Queue And Attempts

    /// Two kwwk requests to on-device models at once run one after the other through today's on-device queue
    /// (`ModelManager.streamingInfer`), with the model's client from `chatService(for:)`.
    @Test
    func `bridge queue: two concurrent local requests run one after the other`() async throws {
        try await ModelTest.withIsolatedManager(isolatedQueue: true, onDevice: true) { manager, _ in
            let stats = ModelTest.Locked((active: 0, maxActive: 0, completed: 0))
            let service = ChatServiceSpy(streamHandler: { _ in
                stats.withLock {
                    $0.active += 1
                    $0.maxActive = max($0.maxActive, $0.active)
                }
                return AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                    let task = Task {
                        continuation.yield(.text("Hello"))
                        try? await Task.sleep(for: .milliseconds(80))
                        stats.withLock {
                            $0.active -= 1
                            $0.completed += 1
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                })
            })
            manager.chatServiceFactory = { _, _ in service }
            let provider = ChatServiceBridgeProvider(scope: .mlx, manager: manager)
            let replies = try await withThrowingTaskGroup(of: KWWKAI.AssistantMessage.self) { group in
                for _ in 0 ..< 2 {
                    group.addTask { await Self.run(provider).message }
                }
                var replies: [KWWKAI.AssistantMessage] = []
                for try await reply in group {
                    replies.append(reply)
                }
                return replies
            }
            #expect(stats.value.maxActive == 1 && stats.value.completed == 2)
            #expect(replies.count == 2 && replies.allSatisfy { $0.stopReason == .stop && $0.content == [.text(KWWKAI.TextContent(text: "Hello"))] })
            #expect(await manager.localInferenceQueue.isBusy == false)
            // Today's request: the prompt as a system message, the user's text, no tools.
            #expect(service.receivedBodies.count == 2)
            for body in service.receivedBodies {
                #expect(Self.json(body.messages) == Self.json([.system(content: .text("You are FlowDown.")), .user(content: .text("Ping"))]))
                #expect(body.tools == nil)
            }
        }
    }

    /// A bridge failure is sent once: a real kwwk agent on the bridge, a failure kwwk would otherwise retry (a timeout),
    /// one request and no retry event. The bridge marks its failures not to be retried whatever the attempt budget.
    @Test
    func `bridge attempts: a failed local request is sent once, with no retry`() async throws {
        let attempts = ModelTest.Locked(0)
        let provider = ChatServiceBridgeProvider(scope: .mlx, infer: { _, _, _ in
            attempts.withLock { $0 += 1 }
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: [NSLocalizedDescriptionKey: "The request timed out."])
        })
        let registry = APIRegistry()
        await registry.register(provider, scope: Scope.mlx.rawValue)
        let agent = Agent(options: KWWKModelFactory.agentOptions(
            model: Self.bridgeModel(), capabilities: [], registry: registry, systemPrompt: "You are FlowDown.", messages: [], tools: [],
        ))
        let retries = ModelTest.Locked(0)
        let unsubscribe = agent.subscribe { event, _ in
            if case .streamRetry = event { retries.withLock { $0 += 1 } }
        }
        try await ModelTest.withTimeout(.seconds(20)) {
            try await agent.prompt("Hi")
            await agent.waitForIdle()
        }
        unsubscribe()
        #expect(attempts.value == 1 && retries.value == 0)
        guard case let .assistant(reply) = agent.state.messages.last else {
            Issue.record("no reply: \(agent.state.messages)")
            return
        }
        #expect(reply.stopReason == .error && reply.errorMessage == "The request timed out." && reply.failure?.shouldRetry == false)
        // kwwk would retry the same failure without the flag.
        #expect(ProviderFailure(message: "The request timed out.").isRetryable)
    }

    /// A cloud request is sent once, as today's client sends it (`KWWKModelFactory.providerAttempts`, yellowplushq/kwwk#390):
    /// a timeout, an unreachable server, a dropped connection, a server error or a rate limit, each of which kwwk's default
    /// budget would ask again for (8 attempts over 68–91 s, 5 for a timeout), ends the turn with its error at once, on both
    /// APIs. One request, no `streamRetry`, and the reply is the error.
    @Test
    func `cloud attempts: a timeout, an unreachable server or a server error is sent once, with no retry`() async throws {
        #expect(KWWKModelFactory.providerAttempts == 1)
        let failures: [(label: String, failure: KWWKFailingHTTPClient.Failure)] = [
            ("timeout", .thrown(URLError(.timedOut))),
            ("unreachable server", .thrown(URLError(.cannotConnectToHost))),
            ("dropped connection", .thrown(URLError(.networkConnectionLost))),
            ("server error", .status(503, #"{"error":{"message":"The server is overloaded."}}"#)),
            ("rate limit", .status(429, #"{"error":{"message":"Too many requests."}}"#)),
        ]
        for format in [CloudModel.ResponseFormat.chatCompletions, .responses] {
            for (label, failure) in failures {
                let client = KWWKFailingHTTPClient(failure)
                let configuration = KWWKModelFactory.Configuration(
                    identifier: "gpt-4.1", endpoint: format == .responses ? KWWKParity.responsesEndpoint : KWWKParity.endpoint, token: KWWKParity.token,
                    responseFormat: format,
                )
                let registry = try await KWWKModelFactory.registry(configuration, tools: nil, client: client)
                let options = KWWKModelFactory.agentOptions(configuration, registry: registry, systemPrompt: "You are FlowDown.", messages: [], tools: [])
                #expect(options.maxProviderAttempts == 1)
                let agent = Agent(options: options)
                let retries = ModelTest.Locked(0)
                let unsubscribe = agent.subscribe { event, _ in
                    if case .streamRetry = event { retries.withLock { $0 += 1 } }
                }
                let started = ContinuousClock.now
                try await ModelTest.withTimeout(.seconds(20)) {
                    try await agent.prompt("Hi")
                    await agent.waitForIdle()
                }
                let elapsed = ContinuousClock.now - started
                unsubscribe()
                let name = "\(format) \(label)"
                #expect(client.requests == 1 && retries.value == 0, "\(name): \(client.requests) requests, \(retries.value) retries")
                #expect(elapsed < .seconds(5), "\(name): the error after \(elapsed)")
                guard case let .assistant(reply) = agent.state.messages.last else {
                    Issue.record("\(name): no reply: \(agent.state.messages)")
                    continue
                }
                #expect(reply.stopReason == .error && reply.errorMessage?.isEmpty == false, "\(name): \(reply.stopReason) \(reply.errorMessage ?? "")")
                // kwwk's default budget would have asked again for it.
                #expect(reply.failure?.isRetryable == true, "\(name): \(String(describing: reply.failure))")
            }
        }
    }
}

/// kwwk's HTTP seam failing every request the same way: a thrown error (before any response) or an error status with
/// its body. Counts the requests.
final class KWWKFailingHTTPClient: HTTPClient, @unchecked Sendable {
    enum Failure {
        case thrown(any Error)
        case status(Int, String)
    }

    private let lock = NSLock()
    private let failure: Failure
    private var count = 0

    init(_ failure: Failure) { self.failure = failure }

    var requests: Int { lock.withLock { count } }

    func stream(url: URL, method _: String, headers _: [String: String], body _: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Swift.Error>) {
        lock.withLock { count += 1 }
        switch failure {
        case let .thrown(error):
            throw error
        case let .status(code, text):
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (response, AsyncThrowingStream { continuation in
                continuation.yield(Data(text.utf8))
                continuation.finish()
            })
        }
    }
}
