@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
@testable import Storage
import Testing
import UIKit

/// The 6.0 kwwk path's request, built from a conversation file (`KWWKProjectionBridge`, then FlowDown's `convertToLlm`
/// passes, then the provider `KWWKModelFactory` makes), against the request today's path builds from the same rows. Only
/// the differences on `KWWKWireComparison.Allowance` are accepted; any other difference, or anything the bridge cannot
/// carry, fails. Nothing leaves the process: kwwk's HTTP client is `KWWKCapturingHTTPClient`.
@Suite(.serialized, .globalAppState)
struct KWWKBridgeTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias Configuration = ConversationRequestParityTests.Configuration

    /// The 9 parity configurations, plus a model that takes its reasoning back and one that takes the developer role.
    static let configurations: [Configuration] = Configuration.all + [
        Configuration(capabilities: [.preservedThinking], placement: .finalUserMessage, dynamicInfo: true),
        Configuration(capabilities: [.developerRole], placement: .finalUserMessage, dynamicInfo: true),
    ]

    // MARK: Seed

    struct Seed {
        /// Every conversation that is not removed, by title.
        let snapshots: [LegacyConversationSnapshot]
        let models: LegacyConversationConverter.ModelLookup

        func snapshot(_ scenario: String) throws -> LegacyConversationSnapshot {
            try #require(snapshots.first { $0.conversation.title == "Seed \(scenario)" }, "the seed has no Seed \(scenario)")
        }
    }

    /// The seed is generated in-process when no copy is around (about 50 s), so it is read once for the suite.
    @MainActor static var cachedSeed: Seed?

    @MainActor
    static func seed() async throws -> Seed {
        if let cachedSeed { return cachedSeed }
        let fixture = try await ConversationFixtureTests.openSeed()
        defer {
            fixture.reader.close()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        var snapshots: [LegacyConversationSnapshot] = []
        for id in try fixture.reader.legacyConversationIdentifiers() {
            guard let snapshot = try fixture.reader.legacyConversationSnapshot(identifier: id), !snapshot.conversation.removed else { continue }
            snapshots.append(snapshot)
        }
        let seed = Seed(snapshots: snapshots.sorted { $0.conversation.title < $1.conversation.title }, models: try fixture.reader.legacyModelLookup())
        cachedSeed = seed
        return seed
    }

    /// The model the conversation last answered with (`deepseek-chat` or `deepseek-reasoner` in the seed).
    static func modelIdentifier(of snapshot: LegacyConversationSnapshot, models: LegacyConversationConverter.ModelLookup) -> String {
        for row in snapshot.messages.reversed() where row.role == "assistant" && !row.removed {
            let metadata = row.metadata.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if let id = metadata?["model_id"] as? String, let model = models(id)?.model, !model.isEmpty { return model }
        }
        return "deepseek-chat"
    }

    /// Conversations with tool calls are sent with FlowDown's tools on, the others with none.
    static func tools(for snapshot: LegacyConversationSnapshot) -> [ChatRequestBody.Tool]? {
        snapshot.messages.contains { !$0.removed && ($0.role == "toolHint" || $0.role == "webSearch") } ? KWWKParity.flowDownTools() : nil
    }

    static func object(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    static func messages(_ data: Data) -> [[String: Any]] {
        object(data)["messages"] as? [[String: Any]] ?? []
    }

    /// The `type` of every content part of every message, in order (`image_url`, `input_audio`, `text`).
    static func partTypes(_ data: Data) -> [String] {
        messages(data).flatMap { message in (message["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String } }
    }

    static func images(_ data: Data) -> Int {
        partTypes(data).filter { $0 == "image_url" }.count
    }

    /// Every tool call of the body: id, and the `extra_content` it carries, canonical.
    static func toolCalls(_ data: Data) -> [(id: String, extraContent: String?)] {
        var calls: [(id: String, extraContent: String?)] = []
        for message in messages(data) {
            for call in message["tool_calls"] as? [[String: Any]] ?? [] {
                let extra: String? = call["extra_content"].map { KWWKWireComparison.canonical($0) }
                calls.append((id: call["id"] as? String ?? "", extraContent: extra))
            }
        }
        return calls
    }

    static func reasoning(_ data: Data) -> [String] {
        messages(data).compactMap { $0["reasoning_content"] as? String }.filter { $0 != " " }
    }

    // MARK: Content Equality

    @Test @MainActor
    func `seed conversations: kwwk sends today's content for every capability and context option, the allow-list apart`() async throws {
        let seed = try await Self.seed()
        for scenario in ["parallel-tools", "tool-failures", "tool-cancel", "attachments-vision", "reasoning", "errors", "cancel-stream"] {
            _ = try seed.snapshot(scenario)
        }
        var all: [KWWKParity.Pair] = []
        var byTitle: [String: [KWWKParity.Pair]] = [:]
        // Only these two seed conversations carry legacy ungrouped attachment holders whose fake text messages
        // ("Received an image", "Collected 1 attachments from tool ...") are intentionally removed in 6.0; all other
        // 27/29 seed conversations (including "Seed parallel-tools") pass KWWKWireComparison untouched.
        let refactoredHolderSeeds: Set<String> = ["Seed generated-image", "Seed legacy-tool-rows"]
        for snapshot in seed.snapshots {
            let title = snapshot.conversation.title
            let pairs = try await KWWKParity.pairs(
                title, snapshot, model: Self.modelIdentifier(of: snapshot, models: seed.models), tools: Self.tools(for: snapshot),
                configurations: Self.configurations, models: seed.models,
            )
            if refactoredHolderSeeds.contains(title) {
                for pair in pairs {
                    let strippedToday = Self.strippingLegacyHolderPlaceholders(fromBody: pair.today.body, itemsKey: "messages")
                    let deepSeek = Self.modelIdentifier(of: snapshot, models: seed.models).lowercased().contains("deepseek")
                    let comparison = KWWKWireComparison.compare(
                        today: strippedToday, kwwk: pair.kwwk.body, deepSeek: deepSeek,
                        developerRole: pair.configuration.capabilities.contains(.developerRole),
                    )
                    for difference in comparison.differences {
                        Issue.record("\(title) \(pair.configuration): \(difference)")
                    }
                    for loss in pair.output.losses {
                        Issue.record("\(title) \(pair.configuration): bridge loss \(loss)")
                    }
                    #expect(Self.images(pair.kwwk.body) == Self.images(pair.today.body), "\(title) \(pair.configuration): image count matches")
                    #expect(!String(decoding: pair.kwwk.body, as: UTF8.self).contains("Received an image"), "\(title): no placeholder text")
                }
            } else {
                KWWKParity.expectNoOtherDifferences(title, pairs)
            }
            byTitle[title] = pairs
            all += pairs
            FDConv.report("kwwk bridge \(title): \(pairs.count) requests, allowed [\(KWWKParity.describe(KWWKParity.allowedTotals(pairs)))], \(pairs.map(\.comparison.differences.count).reduce(0, +)) other differences, \(pairs.map(\.output.losses.count).reduce(0, +)) losses")
        }
        #expect(seed.snapshots.count >= 7)
        #expect(all.count == seed.snapshots.count * Self.configurations.count)
        FDConv.report("kwwk bridge seed: \(seed.snapshots.count) conversations, \(all.count) requests, allowed [\(KWWKParity.describe(KWWKParity.allowedTotals(all)))], \(all.filter { !$0.comparison.differences.isEmpty }.count) with other differences")

        // PM decision 1: the two images parallel-tools' script returned go in kwwk's one carrier after the results for a
        // vision model (today: one user message per image), and nowhere for the others, as today.
        for pair in try #require(byTitle["Seed parallel-tools"]) {
            let carriers = pair.comparison.allowed[.toolMediaCarrier] ?? 0
            #expect(carriers == (pair.configuration.capabilities.contains(.visual) ? 1 : 0), "\(pair.configuration): \(pair.comparison)")
            let images = Self.images(pair.kwwk.body)
            #expect(images == Self.images(pair.today.body), "\(pair.configuration): every tool image is sent")
        }
        // Gemini's thought signature in tool-failures goes back as today's `extra_content`.
        for pair in try #require(byTitle["Seed tool-failures"]) {
            let today = Self.toolCalls(pair.today.body).compactMap { $0.extraContent }
            #expect(!today.isEmpty && Self.toolCalls(pair.kwwk.body).compactMap { $0.extraContent } == today, "\(pair.configuration)")
        }
    }

    /// PM decision 1: a reply that failed or was cancelled is sent as today sends its row, byte for byte (kwwk leaves `/`
    /// as it is since yellowplushq/kwwk#391, as today's encoder does).
    @Test @MainActor
    func `errors and cancelled replies: kwwk sends today's bytes`() async throws {
        let seed = try await Self.seed()
        for scenario in ["errors", "cancel-stream"] {
            let snapshot = try seed.snapshot(scenario)
            let pairs = try await KWWKParity.pairs(scenario, snapshot, model: Self.modelIdentifier(of: snapshot, models: seed.models), tools: nil, configurations: Self.configurations, models: seed.models)
            KWWKParity.expectNoOtherDifferences(scenario, pairs)
            #expect(pairs.count == Self.configurations.count)
            for pair in pairs {
                #expect(pair.kwwk.body == pair.today.body, "\(scenario) \(pair.configuration): \(pair.comparison)")
            }
            // The failed replies are there, with today's error document.
            let sent = Self.messages(try #require(pairs.first).kwwk.body).compactMap { $0["content"] as? String }
            if scenario == "errors" { #expect(sent.contains { $0.hasPrefix(ReplyErrorDocument.prefix) }) }
        }

        // Rows the converter stores as failed turns (`stopReason` error), next to a reasoning-only reply and a legacy error.
        var factory = LegacyFactory(title: "Failed Replies")
        factory.add("user", "First question.", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        factory.add("assistant", ReplyErrorDocument.document(for: "The server returned 503."), metadata: ["model_id": "cloud-model"])
        factory.add("user", "Second question.", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        factory.add("assistant", LegacyScenarios.placeholder + "\n\n" + ReplyErrorDocument.document(for: "Stream interrupted."), reasoning: "Half a thought.", metadata: ["model_id": "cloud-model"])
        factory.add("user", "Third question.")
        factory.add("assistant", "```\nLegacy failure text.")
        factory.add("assistant", "", reasoning: "Only thinking, no text.", thinking: 2)
        factory.add("user", "Thanks.")
        let pairs = try await KWWKParity.pairs("failed-replies", factory.snapshot, model: "gpt-4.1", tools: nil, configurations: Self.configurations, models: FDConv.models)
        KWWKParity.expectNoOtherDifferences("failed-replies", pairs)
        for pair in pairs {
            #expect(pair.kwwk.body == pair.today.body, "failed-replies \(pair.configuration): \(pair.comparison)")
        }
    }

    /// Ato 5309: a conversation that moved from Gemini (thought signatures in `extra_content`) to DeepSeek, with a reasoning
    /// reply. Every replayed turn is stamped as the target model, so kwwk neither turns thinking into text nor drops the
    /// signatures or re-encodes the ids; the content is today's, for a DeepSeek and for a Gemini target.
    @Test @MainActor
    func `a conversation that switched from Gemini to DeepSeek: kwwk sends today's content and drops nothing`() async throws {
        var factory = LegacyFactory(title: "Model Switch")
        factory.add("system", "You are FlowDown.")
        factory.add("user", "What is the weather in Paris and Rome?", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        factory.add("assistant", LegacyScenarios.placeholder, reasoning: "Two cities, two calls.", metadata: [
            "model_id": "gemini", "tool_call_group": "GROUP-G", "placeholder_document": LegacyScenarios.placeholder,
        ])
        factory.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "function-call-1", name: "web_scraper", args: #"{"url": "https://weather.example/paris"}"#),
            "tool_call_group": "GROUP-G", "tool_call_index": 0, "model_output": "Paris: sunny, 21 °C",
            "tool_extra_fields": ["extra_content": ["google": ["thought_signature": "c2lnLXBhcmlz"]]],
        ], toolStatus: .init(name: "web_scraper", state: 1, message: "Read weather.example"))
        factory.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "function-call-2", name: "web_scraper", args: #"{"url": "https://weather.example/rome"}"#),
            "tool_call_group": "GROUP-G", "tool_call_index": 1, "model_output": "Rome: rain, 17 °C",
            "tool_extra_fields": ["extra_content": ["google": ["thought_signature": "c2lnLXJvbWU="]]],
        ], toolStatus: .init(name: "web_scraper", state: 1, message: "Read weather.example"))
        factory.add("assistant", "Paris is sunny; Rome is rainy.", metadata: ["model_id": "gemini"])
        factory.add("hint", "Model switched to DeepSeek.")
        factory.add("user", "And Berlin?", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        factory.add("assistant", "Checking Berlin.", reasoning: "One more city.", metadata: ["model_id": "deepseek-reasoner", "tool_call_group": "GROUP-D"])
        factory.add("toolHint", metadata: [
            "tool_request": FDConv.toolRequest(id: "call_00_berlin", name: "web_scraper", args: #"{"url":"https://weather.example/berlin"}"#),
            "tool_call_group": "GROUP-D", "tool_call_index": 0, "model_output": "Berlin: cloudy, 12 °C",
        ], toolStatus: .init(name: "web_scraper", state: 1, message: "Read weather.example"))
        factory.add("assistant", "Berlin is cloudy.", reasoning: "Sum it up.", metadata: ["model_id": "deepseek-reasoner"])
        factory.add("assistant", "Anything else?", metadata: ["model_id": "deepseek-chat"])
        factory.add("user", "Thanks!", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        let models: LegacyConversationConverter.ModelLookup = { id in
            switch id {
            case "gemini": LegacyModelInfo(model: "gemini-2.5-pro", provider: "generativelanguage.googleapis.com", api: "openai-completions")
            case "deepseek-reasoner": LegacyModelInfo(model: "deepseek-reasoner", provider: "api.deepseek.com", api: "openai-completions")
            case "deepseek-chat": LegacyModelInfo(model: "deepseek-chat", provider: "api.deepseek.com", api: "openai-completions")
            default: nil
            }
        }
        let targets = [
            ("deepseek-chat", KWWKParity.endpoint),
            ("gemini-2.5-pro", "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"),
        ]
        for (identifier, endpoint) in targets {
            let name = "model-switch-\(identifier)"
            let pairs = try await KWWKParity.pairs(name, factory.snapshot, model: identifier, tools: KWWKParity.flowDownTools(), configurations: Self.configurations, models: models, endpoint: endpoint)
            KWWKParity.expectNoOtherDifferences(name, pairs)
            #expect(pairs.count == Self.configurations.count)
            for pair in pairs {
                let calls = Self.toolCalls(pair.kwwk.body)
                #expect(calls.map { $0.id } == ["function-call-1", "function-call-2", "call_00_berlin"], "\(name) \(pair.configuration): the ids are not re-encoded")
                #expect(calls.map { $0.extraContent } == [
                    #"{"google":{"thought_signature":"c2lnLXBhcmlz"}}"#, #"{"google":{"thought_signature":"c2lnLXJvbWU="}}"#, nil,
                ], "\(name) \(pair.configuration): the signatures go back")
                let expected = pair.configuration.capabilities.contains(.preservedThinking) ? ["Two cities, two calls.", "One more city.", "Sum it up."] : []
                #expect(Self.reasoning(pair.kwwk.body) == expected && Self.reasoning(pair.today.body) == expected, "\(name) \(pair.configuration): reasoning goes back as today")
                let texts = Self.messages(pair.kwwk.body).compactMap { $0["content"] as? String }
                #expect(!texts.contains { $0.contains("Two cities") || $0.contains("Sum it up") }, "\(name) \(pair.configuration): no thinking turned into text")
            }
        }
    }

    // MARK: Pins

    /// The spike's pin list: whatever the host, kwwk adds nothing FlowDown does not send today, a session id and long cache
    /// retention included. (xAI is left out: kwwk names a Grok conversation in `x-grok-conv-id` when given a session id,
    /// which no setting turns off; FlowDown gives none.)
    @Test @MainActor
    func `pins: no output limit, store, stream options, thinking fields or cache key, whatever the host`() async throws {
        let seed = try await Self.seed()
        let reasoning = try seed.snapshot("reasoning")
        let file = try LegacyConversationConverter.convert(reasoning, models: seed.models)
        let projection = ConversationTree(data: file.jsonl).projection()
        let endpoints = [
            KWWKParity.endpoint, "https://api.deepseek.com/v1/chat/completions", "https://api.openai.com/v1/chat/completions",
            "https://openrouter.ai/api/v1/chat/completions",
        ]
        let forbidden = [
            "max_completion_tokens", "max_tokens", "store", "stream_options", "thinking", "reasoning_effort", "reasoning", "enable_thinking",
            "chat_template_kwargs", "prompt_cache_key", "prompt_cache_retention", "metadata", "tool_choice", "parallel_tool_calls", "tool_stream",
        ]
        var requests = 0
        for endpoint in endpoints {
            for capabilities in [Set<ModelCapabilities>(), [.preservedThinking, .developerRole, .visual]] {
                let configuration = KWWKModelFactory.Configuration(identifier: "deepseek-reasoner", endpoint: endpoint, token: KWWKParity.token, capabilities: capabilities, contextWindow: 100_000)
                let options = StreamOptions(cacheRetention: .long, sessionId: "fd-conversation-1")
                let sent = try await KWWKSend.capture(projection, files: file.attachments, configuration: configuration, tools: KWWKParity.flowDownTools(), options: options)
                requests += 1
                let body = Self.object(sent.captured.body)
                #expect(Set(body.keys) == ["messages", "model", "stream", "tools"], "\(endpoint) \(capabilities): \(body.keys.sorted())")
                for key in forbidden {
                    #expect(body[key] == nil, "\(endpoint) \(capabilities): \(key) is sent")
                }
                #expect(sent.output.losses.isEmpty)
                let headers = Set(sent.captured.headers.keys.map { $0.lowercased() })
                // No `accept`: today's client sends none (`KWWKRequestRewrite.apply(toHeaders:)`).
                #expect(headers == ["content-type", "authorization"], "\(endpoint) \(capabilities): headers \(headers.sorted())")
                #expect(sent.captured.url.absoluteString == endpoint)
                let roles = Self.messages(sent.captured.body).compactMap { $0["role"] as? String }
                #expect(roles.first == (capabilities.contains(.developerRole) ? "developer" : "system"))
                let strict = (body["tools"] as? [[String: Any]] ?? []).map { ($0["function"] as? [String: Any])?["strict"] as? Bool }
                #expect(!strict.isEmpty && strict.allSatisfy { $0 == false }, "built-in tools go as today, strict false")
            }
        }
        #expect(requests == endpoints.count * 2)
    }

    /// kwwk marks the end of the prompt for OpenRouter's cache for these models unless told not to; today's client does not.
    @Test(arguments: ["anthropic/claude-sonnet-4.5", "~anthropic/claude-sonnet-latest", "google/gemini-3-pro", "~google/gemini-pro-latest"])
    func `Claude and Gemini on OpenRouter: no cache marks in the request`(identifier: String) async throws {
        let configuration = KWWKModelFactory.Configuration(
            identifier: identifier, endpoint: "https://openrouter.ai/api/v1/chat/completions", token: KWWKParity.token, capabilities: [.tool], contextWindow: 100_000,
        )
        let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(content: [.text(.init(text: "Hello."))], timestamp: 0))])
        let sent = try await KWWKSend.capture(configuration, context: context, tools: nil)
        #expect(!String(decoding: sent.body, as: UTF8.self).contains("cache_control"), "\(String(decoding: sent.body, as: UTF8.self))")
        #expect(Self.messages(sent.body).map { $0["content"] as? String } == ["You are FlowDown.", "Hello."])
    }

    /// kwwk keeps 5 images for a provider it does not know; FlowDown sends every image, as today.
    @Test @MainActor
    func `twelve images in one message: kwwk sends all twelve, as today`() async throws {
        var factory = LegacyFactory(title: "Twelve Images")
        let turn = factory.add("user", "Compare these pictures.", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        for index in 1 ... 12 {
            factory.attach(to: turn, type: "image", name: "picture-\(index).png", image: ConversationRequestParityTests.realPNG, preview: ConversationRequestParityTests.realPNG)
        }
        factory.add("assistant", "They look the same.", metadata: ["model_id": "cloud-model"])
        let more = factory.add("user", "And these two?")
        for index in 13 ... 14 {
            factory.attach(to: more, type: "image", name: "picture-\(index).jpg", image: ConversationRequestParityTests.realJPEG, preview: ConversationRequestParityTests.realJPEG)
        }
        let configurations = Self.configurations.filter { $0.capabilities.contains(.visual) }
        let pairs = try await KWWKParity.pairs("twelve-images", factory.snapshot, model: "gpt-4.1", tools: nil, configurations: configurations)
        KWWKParity.expectNoOtherDifferences("twelve-images", pairs)
        #expect(pairs.count == configurations.count)
        for pair in pairs {
            #expect(Self.images(pair.kwwk.body) == 14, "\(pair.configuration)")
            #expect(Self.images(pair.today.body) == 14, "\(pair.configuration)")
            #expect(pair.kwwk.body == pair.today.body, "\(pair.configuration): \(pair.comparison)")
        }
    }

    /// kwwk sends `"tools": []` when the history has calls and no tools are on; today sends no `tools` then.
    @Test @MainActor
    func `tool history with tools off: no tools key, as today`() async throws {
        let (factory, _) = LegacyScenarios.toolGroup()
        let pairs = try await KWWKParity.pairs("tools-off", factory.snapshot, model: "gpt-4.1", tools: nil, configurations: [Configuration.all[0]], models: FDConv.models)
        KWWKParity.expectNoOtherDifferences("tools-off", pairs)
        for pair in pairs {
            #expect(Self.object(pair.kwwk.body)["tools"] == nil && Self.object(pair.today.body)["tools"] == nil)
            #expect(Self.toolCalls(pair.kwwk.body).map { $0.id } == ["call_1", "call_2"])
        }
    }

    // MARK: Tools, Body Fields, Headers

    static let mcpTool = ChatRequestBody.Tool.function(
        name: "mcp_lookup", description: "Looks a thing up on an MCP server.",
        parameters: ["type": .string("object"), "properties": .object(["q": .object(["type": .string("string")])]), "required": .array([.string("q")])],
        strict: true,
    )

    static func strictFlags(_ data: Data) -> [Bool?] {
        (object(data)["tools"] as? [[String: Any]] ?? []).map { tool in
            ((tool["function"] as? [String: Any])?["strict"] ?? tool["strict"]) as? Bool
        }
    }

    /// Removes only the `strict` key from every tool definition in a request body so wire-comparison tests can verify
    /// every other field against legacy `TodayWire` (whose `RequestSanitizer` still promotes every tool to `strict: true`).
    static func strippingToolStrict(_ data: Data) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var tools = root["tools"] as? [[String: Any]]
        else { return data }
        for index in tools.indices {
            if var function = tools[index]["function"] as? [String: Any] {
                function.removeValue(forKey: "strict")
                tools[index]["function"] = function
            } else {
                tools[index].removeValue(forKey: "strict")
            }
        }
        root["tools"] = tools
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])) ?? data
    }

    /// Only tools declared strict (MCP tools, `strict: true`) are sent with `"strict": true`; built-in tools stay
    /// `"strict": false` even when an MCP tool is enabled alongside them, on chat completions and the Responses API.
    @Test @MainActor
    func `MCP tools: only declared strict tools are sent strict while built-in tools stay strict false on chat completions and the Responses API`() async throws {
        let builtIn = try #require(KWWKParity.flowDownTools())
        let (factory, _) = LegacyScenarios.toolGroup()
        let builtInPairs = try await KWWKParity.pairs("mcp-strict-false", factory.snapshot, model: "gpt-4.1", tools: builtIn, configurations: [Configuration.all[0]], models: FDConv.models)
        KWWKParity.expectNoOtherDifferences("mcp-strict-false", builtInPairs)
        for pair in builtInPairs {
            #expect(Self.strictFlags(pair.kwwk.body) == Array(repeating: Optional(false), count: builtIn.count))
            #expect(Self.strictFlags(pair.today.body) == Self.strictFlags(pair.kwwk.body))
        }

        let mixed = builtIn + [Self.mcpTool]
        let expectedMixed = Array(repeating: Optional(false), count: builtIn.count) + [Optional(true)]
        let mixedPairs = try await KWWKParity.pairs("mcp-strict-mixed", factory.snapshot, model: "gpt-4.1", tools: mixed, configurations: [Configuration.all[0]], models: FDConv.models)
        for pair in mixedPairs {
            #expect(pair.output.losses.isEmpty)
            #expect(Self.strictFlags(pair.kwwk.body) == expectedMixed)
            // Legacy ChatClientKit `RequestSanitizer` still promoted every tool to strict; everything else stays identical.
            let comparison = KWWKWireComparison.compare(
                today: Self.strippingToolStrict(pair.today.body),
                kwwk: Self.strippingToolStrict(pair.kwwk.body),
                deepSeek: false,
                developerRole: pair.configuration.capabilities.contains(.developerRole),
            )
            #expect(comparison.differences.isEmpty, "mixed strict: \(comparison.differences)")
        }

        let configuration = KWWKModelFactory.Configuration(
            identifier: "gpt-4.1", endpoint: "http://127.0.0.1:8080/v1/responses", token: KWWKParity.token, headers: ["X-Title": "FlowDown"],
            bodyFields: #"{"service_tier":"flex","temperature":0.2}"#, responseFormat: .responses,
        )
        let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Hi"))], tools: KWWKToolConversion.tools(from: mixed))
        let captured = try await KWWKSend.capture(configuration, context: context, tools: mixed)
        #expect(captured.url.absoluteString == "http://127.0.0.1:8080/v1/responses")
        #expect(Self.strictFlags(captured.body) == expectedMixed)
        let body = Self.object(captured.body)
        #expect(body["service_tier"] as? String == "flex" && body["temperature"] as? Double == 0.2)
        #expect(captured.headers["X-Title"] == "FlowDown")
        // Built-in tools alone are not made strict.
        let plain = try await KWWKSend.capture(
            KWWKModelFactory.Configuration(identifier: "gpt-4.1", endpoint: "http://127.0.0.1:8080/v1/responses", token: KWWKParity.token, responseFormat: .responses),
            context: KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Hi"))], tools: KWWKToolConversion.tools(from: builtIn)),
            tools: builtIn,
        )
        #expect(Self.strictFlags(plain.body) == Array(repeating: Optional(false), count: builtIn.count))
    }

    /// A model's body fields are merged into the body as today (`modelBodyFields`): today's client then re-serializes
    /// the body with `JSONSerialization`, which writes `/` as `\/`, and so does `KWWKRewritingHTTPClient` for kwwk's body
    /// (kwwk leaves `/` as it is since yellowplushq/kwwk#391), so the bytes are the same. An empty object adds nothing:
    /// neither writes the body again.
    @Test @MainActor
    func `body fields: merged as today, and the same bytes as today`() async throws {
        var factory = LegacyFactory(title: "Body Fields")
        factory.add("system", "You are FlowDown. See https://flowdown.ai/docs for help.")
        factory.add("user", "Hello / bonjour", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        factory.add("assistant", "Hi! 你好 👋", reasoning: "Greet back.", metadata: ["model_id": "cloud-model"])
        factory.add("user", "Bye.", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        let fields = #"{"enable_search":true,"temperature":0.3,"stream":true,"web":{"url":"https://example.org/a"}}"#
        let pairs = try await KWWKParity.pairs("body-fields", factory.snapshot, model: "qwen-plus", tools: nil, configurations: Self.configurations, models: FDConv.models, bodyFields: fields)
        KWWKParity.expectNoOtherDifferences("body-fields", pairs)
        for pair in pairs {
            let body = Self.object(pair.kwwk.body)
            #expect(body["enable_search"] as? Bool == true && body["temperature"] as? Double == 0.3 && (body["web"] as? [String: Any])?["url"] as? String == "https://example.org/a")
            #expect(pair.kwwk.body == pair.today.body, "\(pair.configuration): \(pair.comparison)")
            #expect(KWWKWireComparison.writerEscapedSlashes(pair.kwwk.body) > 0, "\(pair.configuration): `/` written as `\\/`, as today")
        }

        // What is not a JSON object, or an empty one, adds nothing, as today.
        for ignored in ["[1,2]", "not json", "  ", "{}"] {
            let pairs = try await KWWKParity.pairs("body-fields-ignored", factory.snapshot, model: "qwen-plus", tools: nil, configurations: [Configuration.all[0]], models: FDConv.models, bodyFields: ignored)
            KWWKParity.expectNoOtherDifferences("body-fields-ignored \(ignored)", pairs)
            for pair in pairs {
                #expect(Set(Self.object(pair.kwwk.body).keys) == ["messages", "model", "stream"])
                #expect(pair.kwwk.body == pair.today.body && KWWKWireComparison.writerEscapedSlashes(pair.kwwk.body) == 0, "\(ignored)")
            }
        }
    }

    /// The URL is today's (the endpoint as typed, not kwwk's `/v1/chat/completions` suffix), an empty token sends no
    /// `Authorization`, and the model's headers replace kwwk's whatever their case, as `URLRequest.setValue` does.
    @Test @MainActor
    func `URL, token and headers: kwwk sends to today's URL with today's authorization and headers`() async throws {
        let endpoints = [
            KWWKParity.endpoint, "https://example.invalid/openai/v1/chat/completions?api-version=2025-01-01", "https://example.invalid",
            "https://example.invalid/", "http://localhost:11434/v1/chat/completions", "example.invalid/v1/chat/completions",
        ]
        for endpoint in endpoints {
            let configuration = KWWKModelFactory.Configuration(identifier: "m", endpoint: endpoint, token: KWWKParity.token)
            let today = try? TodayWire.request(TodayWire.body([.user(content: .text("Hi"))], capabilities: [], tools: nil), configuration)
            #expect(KWWKModelFactory.requestURL(endpoint: endpoint) == today?.url, "\(endpoint)")
        }
        #expect(KWWKModelFactory.requestURL(endpoint: "") == nil)
        #expect(throws: RemoteCompletionsChatClient.Error.self) { try KWWKModelFactory.provider(.init(identifier: "m", endpoint: ""), tools: nil) }
        #expect(throws: RemoteResponsesChatClient.Error.self) { try KWWKModelFactory.provider(.init(identifier: "m", endpoint: "", responseFormat: .responses), tools: nil) }

        let context = KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: [.user(KWWKAI.UserMessage(text: "Hi"))])
        let todayMessages: [ChatRequestBody.Message] = [.system(content: .text("You are FlowDown.")), .user(content: .text("Hi"))]
        let cases: [(token: String, headers: [String: String], authorization: String?)] = [
            (KWWKParity.token, [:], "Bearer \(KWWKParity.token)"),
            ("  \(KWWKParity.token)\n", [:], "Bearer \(KWWKParity.token)"),
            ("", [:], nil),
            ("   ", ["X-Title": "FlowDown"], nil),
            (KWWKParity.token, ["authorization": "Bearer from-headers", "X-Title": "FlowDown"], "Bearer from-headers"),
            ("", ["Content-Type": "application/json; charset=utf-8"], nil),
        ]
        for item in cases {
            let configuration = KWWKModelFactory.Configuration(identifier: "m", endpoint: KWWKParity.endpoint, token: item.token, headers: item.headers)
            let captured = try await KWWKSend.capture(configuration, context: context, tools: nil)
            let today = try TodayWire.request(TodayWire.body(todayMessages, capabilities: [], tools: nil), configuration)
            func value(_ headers: [String: String], _ name: String) -> [String] {
                headers.filter { $0.key.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
            }
            #expect(value(captured.headers, "Authorization") == (item.authorization.map { [$0] } ?? []), "\(item.token.debugDescription) \(item.headers)")
            #expect(value(captured.headers, "Authorization") == value(today.headers, "Authorization"))
            for (key, header) in item.headers {
                #expect(value(captured.headers, key) == [header] && value(today.headers, key) == [header], "\(key)")
            }
            #expect(captured.body == today.body)
        }
    }

    // MARK: Passes And Options

    /// `convertToLlm` on a live-like transcript: a failed turn goes out as today's error reply instead of being dropped, a
    /// call with no result gets today's ".", adjacent replies merge, and thinking goes only to a model that takes it back.
    @Test
    func `convertToLlm: failed turns as today's replies, "." for a missing result, merged replies, thinking by capability`() {
        let model = KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint))
        func assistant(_ content: [KWWKAI.AssistantBlock], _ stopReason: KWWKAI.StopReason, error: String? = nil) -> KWWKAI.Message {
            .assistant(KWWKAI.AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id, stopReason: stopReason, errorMessage: error, timestamp: 1))
        }
        let thinking = KWWKAI.AssistantBlock.thinking(KWWKAI.ThinkingContent(thinking: "Half a thought.", thinkingSignature: KWWKProjectionBridge.reasoningSignature))
        let call = KWWKAI.ToolCall(id: "call_1", name: "lookup", arguments: .object(["q": .string("x")]))
        let transcript: [KWWKAI.Message] = [
            .user(KWWKAI.UserMessage(text: "One", timestamp: 1)),
            assistant([thinking], .error, error: "The server returned 503."),
            .user(KWWKAI.UserMessage(text: "Two", timestamp: 2)),
            assistant([thinking], .stop),
            assistant([.text(KWWKAI.TextContent(text: "Calling.")), .toolCall(call)], .aborted, error: "User cancelled the operation."),
            .user(KWWKAI.UserMessage(text: "Three", timestamp: 3)),
        ]
        for preservesThinking in [false, true] {
            let sent = KWWKRequestPasses.apply(transcript, preservesThinking: preservesThinking)
            #expect(sent.map(\.role) == [.user, .assistant, .user, .assistant, .toolResult, .user])
            guard sent.count == 6, case let .assistant(failed) = sent[1], case let .assistant(merged) = sent[3], case let .toolResult(result) = sent[4] else {
                Issue.record("unexpected transcript \(sent)")
                continue
            }
            let errorText = KWWKAI.AssistantBlock.text(KWWKAI.TextContent(text: ReplyErrorDocument.document(for: "The server returned 503.")))
            #expect(failed.content == (preservesThinking ? [thinking, errorText] : [errorText]))
            #expect(failed.stopReason == .stop && failed.errorMessage == nil && failed.failure == nil)
            let mergedThinking = KWWKAI.AssistantBlock.thinking(KWWKAI.ThinkingContent(thinking: "Half a thought.", thinkingSignature: KWWKProjectionBridge.reasoningSignature))
            #expect(merged.content == (preservesThinking ? [mergedThinking] : []) + [.text(KWWKAI.TextContent(text: "Calling.")), .toolCall(call)])
            #expect(merged.stopReason == .toolUse && merged.errorMessage == nil)
            #expect(result.toolCallId == "call_1" && result.content == [.text(KWWKAI.TextContent(text: KWWKRequestPasses.missingResultText))])
        }
    }

    /// Strips only the intentionally removed 5.x placeholder text messages ("Received an image" / "Received N images." /
    /// "Collected 1 attachments from tool ...") from `today`'s request body (`messages` or Responses `input`).
    static func strippingLegacyHolderPlaceholders(fromBody data: Data, itemsKey: String) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root[itemsKey] as? [[String: Any]]
        else { return data }
        func singleText(of item: [String: Any]) -> String? {
            if let text = item["content"] as? String { return text }
            guard let parts = item["content"] as? [[String: Any]], parts.count == 1,
                  let type = parts[0]["type"] as? String, ["text", "input_text", "output_text"].contains(type)
            else { return nil }
            return parts[0]["text"] as? String
        }
        root[itemsKey] = items.filter { item in
            guard let text = singleText(of: item) else { return true }
            let role = item["role"] as? String
            if role == "assistant" || role == "user", LegacyConversationConverter.isGeneratedImagePlaceholder(text) { return false }
            if role == "user", text.hasPrefix("Collected "), text.contains("attachments from tool ") { return false }
            return true
        }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])) ?? data
    }

    /// A reply with images the model generated (`AssistantBlock.image`, yellowplushq/kwwk#392) in a live transcript:
    /// `convertToLlm` strips images from the assistant turn, injects zero placeholder text, omits an assistant turn
    /// whose content becomes empty (including thinking-only+image when `!preservesThinking`), and appends transient
    /// `user([image_url])` carriers after the reply (or after its tool results) for `.visual` models only.
    @Test @MainActor
    func `generated images: out of the reply, transient visual carriers only, zero placeholder text`() async throws {
        let png = FDSeedScriptedServer.makePNG(width: 24, height: 16, seed: 3)
        let stored = try #require(ImageAttachmentProcessor.sendablePayload(for: png)?.data)
        let image = KWWKAI.ImageContent(data: png.base64EncodedString(), mimeType: "image/png")
        let broken = KWWKAI.ImageContent(data: Data("not an image".utf8).base64EncodedString(), mimeType: "image/png")
        let call = KWWKAI.ToolCall(id: "call_1", name: "lookup", arguments: .object(["q": .string("cat")]))
        func resultMessage(_ id: String) -> KWWKAI.Message {
            .toolResult(KWWKAI.ToolResultMessage(toolCallId: id, toolName: "lookup", content: [.text(KWWKAI.TextContent(text: "A cat."))], timestamp: 3))
        }
        for capabilities: Set<ModelCapabilities> in [[.visual, .tool], [.tool], [.visual, .tool, .preservedThinking]] {
            let configuration = KWWKModelFactory.Configuration(
                identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token, capabilities: capabilities,
            )
            let model = KWWKModelFactory.model(configuration)
            func assistant(_ content: [KWWKAI.AssistantBlock], _ stopReason: KWWKAI.StopReason) -> KWWKAI.Message {
                .assistant(KWWKAI.AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id, stopReason: stopReason, timestamp: 2))
            }
            let result = resultMessage("call_1")
            let preservesThinking = capabilities.contains(.preservedThinking)
            let carrier: [KWWKAI.Message] = capabilities.contains(.visual)
                ? [.user(KWWKAI.UserMessage(content: [.image(KWWKAI.ImageContent(data: stored.base64EncodedString(), mimeType: "image/png"))], timestamp: 2))]
                : []
            let signedThinking = KWWKAI.AssistantBlock.thinking(
                KWWKAI.ThinkingContent(thinking: "Hm.", thinkingSignature: KWWKProjectionBridge.reasoningSignature),
            )
            let painted: [KWWKAI.Message] = [
                .user(KWWKAI.UserMessage(text: "Draw a cat, then look it up.", timestamp: 1)),
                assistant([.text(KWWKAI.TextContent(text: "Here it is.")), .image(image), .image(broken), .image(image), .toolCall(call)], .toolUse),
                result,
                assistant([signedThinking, .image(image), .image(image)], .stop),
                .user(KWWKAI.UserMessage(text: "Thanks.", timestamp: 4)),
                assistant([.text(KWWKAI.TextContent(text: "Half")), .image(image)], .aborted),
            ]
            var written: [KWWKAI.Message] = [
                .user(KWWKAI.UserMessage(text: "Draw a cat, then look it up.", timestamp: 1)),
                assistant([.text(KWWKAI.TextContent(text: "Here it is.")), .toolCall(call)], .toolUse),
                result,
            ] + carrier + carrier
            if preservesThinking {
                written.append(assistant([signedThinking], .stop))
            }
            written += carrier + carrier + [
                .user(KWWKAI.UserMessage(text: "Thanks.", timestamp: 4)),
                assistant([.text(KWWKAI.TextContent(text: "Half"))], .aborted),
            ] + carrier
            let sent = await KWWKRequestPasses.convertToLlm(capabilities: capabilities)(painted)
            #expect(sent == KWWKRequestPasses.apply(written, preservesThinking: preservesThinking), "\(capabilities)")
            // kwwk alone would send a note in the images' place.
            #expect(KWWKAI.TransformMessages.downgradeAssistantImages(painted, model: model) != painted)

            let body = try await KWWKSend.capture(configuration, context: KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: sent), tools: nil).body
            let expected = try await KWWKSend.capture(
                configuration, context: KWWKAI.Context(systemPrompt: "You are FlowDown.", messages: KWWKRequestPasses.apply(written, preservesThinking: preservesThinking)), tools: nil,
            ).body
            #expect(body == expected)
            let bodyText = String(decoding: body, as: UTF8.self)
            #expect(!bodyText.contains("image omitted") && !bodyText.contains("Received an image") && !bodyText.contains("Received 2 images"))
            let messages = Self.messages(body)
            // KWWKAI's openai-completions encoder omits an assistant message that has neither text nor tool_calls
            // (even if it carries preserved thinking), so the thinking+image turn produces only its transient carriers on wire.
            let expectedRoles = ["system", "user", "assistant", "tool"]
                + Array(repeating: "user", count: carrier.count * 2)
                + Array(repeating: "user", count: carrier.count * 2)
                + ["user", "assistant"]
                + Array(repeating: "user", count: carrier.count)
            #expect(messages.map { $0["role"] as? String ?? "" } == expectedRoles, "\(capabilities)")
            #expect(try WireJSON.imageURLs(in: body).count == (capabilities.contains(.visual) ? 5 : 0))
        }
        // A reply with only an image and a call keeps only the call (no "Received an image" text injected),
        // followed by the tool result, then a transient carrier for `.visual` models only.
        let onlyImage = KWWKAI.AssistantMessage(content: [.image(image), .toolCall(call)], api: "x", provider: "x", model: "x", stopReason: .toolUse, timestamp: 2)
        let blindReplaced = await KWWKRequestPasses.replacingGeneratedImages([.assistant(onlyImage), resultMessage("call_1")], capabilities: [])
        guard case let .assistant(blindReply)? = blindReplaced.first else {
            Issue.record("\(blindReplaced)")
            return
        }
        #expect(blindReply.content == [.toolCall(call)])
        #expect(blindReplaced.count == 2 && blindReplaced[1] == resultMessage("call_1"), "\(blindReplaced)")
        let visualReplaced = await KWWKRequestPasses.replacingGeneratedImages([.assistant(onlyImage), resultMessage("call_1")], capabilities: [.visual])
        #expect(visualReplaced.count == 3 && visualReplaced[1] == resultMessage("call_1"), "\(visualReplaced)")
        // An image-only reply without calls is omitted completely on non-visual, and becomes only the carrier on visual.
        let imageOnly = KWWKAI.AssistantMessage(content: [.image(image)], api: "x", provider: "x", model: "x", stopReason: .stop, timestamp: 2)
        #expect(await KWWKRequestPasses.replacingGeneratedImages([.assistant(imageOnly)], capabilities: []).isEmpty)
        let visualOnly = await KWWKRequestPasses.replacingGeneratedImages([.assistant(imageOnly)], capabilities: [.visual])
        #expect(visualOnly.count == 1 && visualOnly[0].role == .user)
        // A transcript without generated images goes through untouched.
        let plain: [KWWKAI.Message] = [.user(KWWKAI.UserMessage(text: "Hi.", timestamp: 1))]
        #expect(await KWWKRequestPasses.replacingGeneratedImages(plain, capabilities: [.visual]) == plain)
    }

    @Test
    func `agent options: the pinned model, no compaction, thinking off, one attempt, FlowDown's convertToLlm`() async throws {
        let configuration = KWWKModelFactory.Configuration(
            identifier: "deepseek-chat", endpoint: KWWKParity.endpoint, token: KWWKParity.token, capabilities: [.developerRole, .visual, .tool], contextWindow: 100_000,
        )
        let registry = try await KWWKModelFactory.registry(configuration, tools: nil, client: KWWKCapturingHTTPClient())
        let options = KWWKModelFactory.agentOptions(configuration, registry: registry, systemPrompt: "You are FlowDown.", messages: [], tools: [])
        #expect(options.compaction == nil && options.maxProviderAttempts == 1)
        #expect(options.convertToLlm != nil && options.streamFn != nil)
        #expect(options.toolChoice == nil && options.parallelToolCalls == nil)
        #expect(options.initialState.thinkingLevel == .off && options.initialState.systemPrompt == "You are FlowDown.")
        let model = options.initialState.model
        #expect(model.provider == KWWKModelFactory.providerName && model.api == KWWKModelFactory.completionsAPI && model.id == "deepseek-chat")
        #expect(model.reasoning && model.input == [.text, .image] && model.contextWindow == 100_000)
        let compat = try #require(model.compat)
        #expect(compat.supportsStore == false && compat.supportsUsageInStreaming == false && compat.omitsAutomaticOutputLimit == true)
        #expect(compat.thinkingFormat == "openai" && compat.supportsReasoningEffort == false && compat.requiresReasoningContentOnAssistantMessages == false)
        #expect(compat.requiresThinkingAsText == false && compat.supportsStrictMode == true && compat.supportsDeveloperRole == true)
        #expect(compat.sendsPromptCacheKey == false && compat.sendSessionAffinityHeaders == false && compat.supportsLongCacheRetention == false)
        #expect(compat.cacheControlFormat == "none" && compat.maxImagesPerRequest == Int.max && compat.maxToolCallIdLength == 64)
        let plain = KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint, capabilities: [.auditory]))
        #expect(!plain.reasoning && plain.input == [.text, .audio] && plain.compat?.supportsDeveloperRole == false)
        #expect(KWWKModelFactory.model(.init(identifier: "m", endpoint: KWWKParity.endpoint, responseFormat: .responses)).api == KWWKModelFactory.responsesAPI)
    }
}
