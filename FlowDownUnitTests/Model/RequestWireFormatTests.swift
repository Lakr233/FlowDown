import AppIntents
@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

/// Builds request bodies the way FlowDown sends them: `ModelManager` prepares the body, the real remote
/// client sanitizes and encodes it, and a tapped event source records the HTTP request instead of sending it.
enum WireTest {
    enum API: String, CaseIterable {
        case completions
        case responses
    }

    final class Tap: EventSourceProducing, @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        let replies: [String]

        init(replies: [String] = []) { self.replies = replies }

        var bodies: [Data] { lock.withLock { requests.compactMap(\.httpBody) } }

        func makeDataTask(for request: URLRequest) -> EventStreamTask {
            lock.withLock { requests.append(request) }
            return Replay(payloads: replies)
        }
    }

    struct Replay: EventStreamTask {
        let payloads: [String]

        func events() -> AsyncStream<EventSource.EventType> {
            AsyncStream { continuation in
                continuation.yield(.open)
                for payload in payloads {
                    if let event = ServerSentEvent.parse(from: Data("data: \(payload)".utf8)) { continuation.yield(.event(event)) }
                }
                continuation.yield(.closed)
                continuation.finish()
            }
        }
    }

    struct Case {
        let name: String
        var capabilities: Set<ModelCapabilities> = []
        var bodyFields = ""
        let messages: [ChatRequestBody.Message]
        var tools: [ChatRequestBody.Tool]? = nil
    }

    /// Runs `body` with a cloud model registered in `ModelManager.shared` whose requests land in the returned tap.
    @MainActor
    static func withCloudModel<T>(
        _ api: API,
        capabilities: Set<ModelCapabilities> = [],
        bodyFields: String = "",
        replies: [String] = [],
        _ body: @MainActor (CloudModel, Tap) async throws -> T,
    ) async throws -> T {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "unit/wire-model", endpoint: "https://example.invalid/v1", token: "sk-unit-test",
            bodyFields: bodyFields, capabilities: capabilities, response_format: api == .completions ? .chatCompletions : .responses,
        )
        manager.insertCloudModel(model)
        let tap = Tap(replies: replies)
        let originalFactory = manager.chatServiceFactory
        manager.chatServiceFactory = { _, additionalBodyField in
            var dependencies = ModelManager.remoteChatClientDependencies
            dependencies.eventSourceFactory = tap
            return switch api {
            case .completions:
                RemoteCompletionsChatClient(model: model.model_identifier, baseURL: "https://example.invalid", path: "/v1/chat/completions", apiKey: model.token, additionalHeaders: model.headers, additionalBodyField: additionalBodyField, dependencies: dependencies)
            case .responses:
                RemoteResponsesChatClient(model: model.model_identifier, baseURL: "https://example.invalid", path: "/v1/responses", apiKey: model.token, additionalHeaders: model.headers, additionalBodyField: additionalBodyField, dependencies: dependencies)
            }
        }
        defer {
            manager.chatServiceFactory = originalFactory
            manager.removeCloudModel(identifier: model.id)
        }
        return try await body(model, tap)
    }

    static func stream(_ model: CloudModel, _ messages: [ChatRequestBody.Message], tools: [ChatRequestBody.Tool]? = nil) async throws -> [ChatResponseChunk] {
        var chunks: [ChatResponseChunk] = []
        for try await chunk in try await ModelManager.shared.streamingInfer(with: model.id, input: messages, tools: tools, throttleForUI: false) {
            chunks.append(chunk)
        }
        return chunks
    }

    @MainActor
    static func body(of wireCase: Case, _ api: API) async throws -> String {
        try await withCloudModel(api, capabilities: wireCase.capabilities, bodyFields: wireCase.bodyFields, replies: [api == .completions ? #"{"choices":[{"index":0,"delta":{"content":"OK"}}]}"# : #"{"type":"response.output_text.delta","item_id":"msg_1","delta":"OK"}"#]) { model, tap in
            _ = try await stream(model, wireCase.messages, tools: wireCase.tools)
            let data = try #require(tap.bodies.first)
            return try #require(String(data: data, encoding: .utf8))
        }
    }

    static func json(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func key(_ wireCase: Case, _ api: API) -> String { "\(api.rawValue).\(wireCase.name)" }

    static let goldenURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/RequestWireBodies.json")

    // MARK: Representative requests

    static let pngDataURL = URL(string: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==")!
    static let wavBase64 = "UklGRiQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQAAAAA="

    static let webScraper = ChatRequestBody.Tool.function(
        name: "web_scraper", description: "Fetch a web page and return its readable text.",
        parameters: ["type": "object", "properties": ["url": ["type": "string", "description": "Page URL, e.g. https://example.com/a/b"]], "required": ["url"], "additionalProperties": false],
        strict: nil,
    )
    static let calendar = ChatRequestBody.Tool.function(
        name: "query_calendar", description: "List calendar events between two dates.",
        parameters: ["type": "object", "properties": ["from": ["type": "string"], "to": ["type": "string"], "limit": ["type": "integer", "minimum": 1]], "required": ["from", "to"]],
        strict: nil,
    )
    static let strictScraper = ChatRequestBody.Tool.function(
        name: "web_scraper", description: "Fetch a web page and return its readable text.",
        parameters: ["type": "object", "properties": ["url": ["type": "string"]], "required": ["url"], "additionalProperties": false],
        strict: true,
    )
    static let metadataTool = ChatRequestBody.Tool.function(
        name: "save_conversation_metadata", description: "Save a title and an icon for the conversation.",
        parameters: ["type": "object", "properties": ["title": ["type": "string"], "icon": ["type": "string"]], "required": ["title", "icon"]],
        strict: nil,
    )

    static func call(_ id: String, _ name: String, _ arguments: String?, extraFields: [String: AnyCodingValue]? = nil) -> ChatRequestBody.Message.ToolCall {
        .init(id: id, function: .init(name: name, arguments: arguments), extraFields: extraFields)
    }

    static var cases: [Case] { [
        Case(name: "plain-text", messages: [.user(content: .text("Hello there"))]),
        Case(name: "system-prompt", messages: [
            .system(content: .text("You are FlowDown, a helpful assistant.")),
            .system(content: .text("Current Time: 2026-12-14 09:00 Monday")),
            .user(content: .text("Earlier question")),
            .assistant(content: .text("Earlier answer")),
            .system(content: .text("  ")),
            .user(content: .text("Next question")),
        ]),
        Case(name: "developer-role", capabilities: [.developerRole], messages: [
            .system(content: .text("You are FlowDown.")),
            .user(content: .text("Hi")),
        ]),
        Case(name: "image-attachment", capabilities: [.visual], messages: [
            .system(content: .text("You are FlowDown.")),
            .user(content: .parts([.imageURL(pngDataURL), .text("A red square")])),
            .user(content: .text("What is in the image?")),
        ]),
        Case(name: "audio-attachment", capabilities: [.auditory], messages: [
            .user(content: .parts([.audioBase64(wavBase64, format: "wav"), .text("[memo.m4a]")])),
            .user(content: .text("Transcribe this.")),
        ]),
        Case(name: "tool-call-and-result", capabilities: [.tool], messages: [
            .system(content: .text("You are FlowDown.")),
            .user(content: .text("Weather in Kyoto?")),
            .assistant(content: nil, toolCalls: [call("call_1", "web_scraper", #"{"url":"https://example.com/kyoto"}"#)]),
            .tool(content: .text("Sunny, 18°C"), toolCallID: "call_1"),
            .assistant(content: .text("It is sunny.")),
            .user(content: .text("And tomorrow?")),
        ], tools: [webScraper, calendar]),
        Case(name: "tool-call-extra-fields", capabilities: [.tool], messages: [
            .user(content: .text("Weather in Kyoto?")),
            .assistant(content: nil, toolCalls: [call("call_g1", "web_scraper", #"{"url":"https://example.com/kyoto"}"#, extraFields: ["extra_content": ["google": ["thought_signature": "c2lnbmF0dXJlLzE="]]])]),
            .tool(content: .text("Sunny"), toolCallID: "call_g1"),
        ], tools: [webScraper]),
        Case(name: "parallel-tool-calls", capabilities: [.tool], messages: [
            .user(content: .text("Plan my day")),
            .assistant(content: .text("Checking two sources."), toolCalls: [
                call("call_a", "web_scraper", #"{"url":"https://example.com/a"}"#),
                call("call_b", "query_calendar", #"{"from":"2026-12-14","to":"2026-12-15"}"#),
                call("call_c", "web_scraper", #"{"url":"https://example.com/c"}"#),
                call("call_d", "query_calendar", ""),
            ]),
            .tool(content: .text("Page A"), toolCallID: "call_a"),
            .tool(content: .text("No events"), toolCallID: "call_b"),
            .user(content: .text("Continue")),
        ], tools: [webScraper, calendar]),
        Case(name: "strict-tools", capabilities: [.tool], messages: [.user(content: .text("Read example.com"))], tools: [strictScraper, calendar]),
        Case(name: "adjacent-assistant-turns", capabilities: [.tool], messages: [
            .user(content: .text("Hi")),
            .assistant(content: nil, reasoning: "Thinking about a greeting."),
            .assistant(content: nil, toolCalls: [call("call_m", "web_scraper", #"{"url":"https://example.com"}"#)]),
            .tool(content: .text("Example Domain"), toolCallID: "call_m"),
            .assistant(content: .text("Hello!"), reasoning: "Done."),
            .assistant(content: .text("Anything else?")),
            .user(content: .text("Thanks")),
        ], tools: [webScraper]),
        Case(name: "reasoning-without-preserve", messages: [
            .user(content: .text("Q1")),
            .assistant(content: .text("A1"), reasoning: "R1"),
            .user(content: .text("Q2")),
        ]),
        Case(name: "reasoning-with-preserve", capabilities: [.preservedThinking], messages: [
            .user(content: .text("Q1")),
            .assistant(content: .text("A1"), reasoning: "R1"),
            .user(content: .text("Q2")),
        ]),
        Case(name: "metadata-tool", capabilities: [.tool], messages: [
            .system(content: .text("Generate metadata for the conversation.")),
            .user(content: .text("[last user message]\nHi\n\n[last assistant message]\nHello")),
        ], tools: [metadataTool]),
        Case(name: "extra-body-fields", bodyFields: #"{"temperature":0.6,"top_p":0.95,"reasoning":{"effort":"low"},"stream_options":{"include_usage":true},"metadata":{"b":1,"a":"x/y"}}"#, messages: [
            .user(content: .text("Hello")),
        ]),
        Case(name: "unicode-and-escapes", messages: [
            .user(content: .text("浮望 😀 \"quoted\" path/to/file\n<tag> & tab\tend \\ backslash")),
        ]),
    ] }
}

@Suite(.serialized, .globalAppState)
struct RequestWireFormatTests {
    @Test @MainActor
    func `preserved thinking sends earlier reasoning as reasoning_content in chat completions`() async throws {
        var history: [ChatRequestBody.Message] = []
        try await ConvTest.withSession { _, session in
            ConvTest.append(session, .user, "Which is larger, 9.11 or 9.9?")
            ConvTest.append(session, .assistant, "9.9 is larger.", reasoning: "Compare the tenths: 9 > 1.")
            ConvTest.append(session, .user, "And 3.2 or 3.15?")
            ConvTest.append(session, .assistant, "3.2 is larger.", reasoning: "Compare 3.20 with 3.15.")
            ConvTest.append(session, .user, "Thanks")
            history = await ConvTest.replay(session)
        }
        let stored = ["Compare the tenths: 9 > 1.", "Compare 3.20 with 3.15."]

        for preserves in [true, false] {
            let body = try await WireTest.withCloudModel(.completions, capabilities: preserves ? [.preservedThinking] : []) { model, tap in
                _ = try await WireTest.stream(model, history)
                return try WireTest.json(#require(tap.bodies.first))
            }
            let messages = try #require(body["messages"] as? [[String: Any]])
            let assistants = messages.filter { $0["role"] as? String == "assistant" }
            #expect(assistants.map { $0["content"] as? String } == ["9.9 is larger.", "3.2 is larger."])
            if preserves {
                #expect(assistants.map { $0["reasoning_content"] as? String } == stored)
            } else {
                #expect(messages.allSatisfy { $0["reasoning_content"] == nil })
            }
        }
    }

    @Test(arguments: WireTest.API.allCases) @MainActor
    func `forced tool call sites send their tool without tool_choice while translation keeps it`(api: WireTest.API) async throws {
        func toolNames(_ body: [String: Any]) -> [String] {
            (body["tools"] as? [[String: Any]] ?? []).compactMap { api == .completions ? ($0["function"] as? [String: Any])?["name"] as? String : $0["name"] as? String }
        }
        func expectToolWithoutChoice(_ data: Data?, _ name: String, _ site: String) throws {
            let body = try WireTest.json(#require(data, "\(site) sent no request"))
            #expect(body["tool_choice"] == nil, "\(site) sent tool_choice")
            #expect(toolNames(body) == [name], "\(site)")
        }

        try await WireTest.withCloudModel(api, capabilities: [.tool]) { model, tap in
            try await ConvTest.withSession(modelID: model.id, setChatModel: true) { _, session in
                ConvTest.append(session, .user, "Plan a weekend in Kyoto")
                ConvTest.append(session, .assistant, "Day one: Fushimi Inari.")
                _ = await session.generateConversationMetadata()
            }
            try expectToolWithoutChoice(tap.bodies.first, ConversationMetadataToolCall.name, "conversation title")
        }

        try await WireTest.withCloudModel(api, capabilities: [.tool]) { model, tap in
            let template = ChatTemplate(name: "Translator", prompt: "Translate everything into French.")
            await withCheckedContinuation { continuation in
                ChatTemplateManager.shared.rewriteTemplate(template: template, request: "Use German instead", model: model.id) { _ in continuation.resume() }
            }
            try expectToolWithoutChoice(tap.bodies.first, "save_chat_template", "chat template")
        }

        try await WireTest.withCloudModel(api, capabilities: [.tool]) { model, tap in
            var dependencies = InferenceIntentHandler.Dependencies.live
            dependencies.resolveModelIdentifier = { _ in model.id }
            try await STTest.withDependencies(dependencies) {
                _ = try? await STTest.make(ClassifyContentIntent()) {
                    $0.content = "Quarterly earnings report"
                    $0.candidateA = "Work"
                    $0.candidateB = "Personal"
                }.perform()
                _ = try? await STTest.make(ExtractStructuredInfoIntent()) {
                    $0.content = "Invoice #42 for $19.99"
                    $0.fields = ["invoice", "amount"]
                }.perform()
            }
            #expect(tap.bodies.count == 2)
            try expectToolWithoutChoice(tap.bodies.first, "submit_classification", "shortcut classification")
            try expectToolWithoutChoice(tap.bodies.dropFirst().first, "extract_structured_info", "shortcut extraction")
        }

        let tap = WireTest.Tap()
        let translator = TranslationProviderModel(eventSourceFactory: tap, additionalPromptProvider: { "" }, structuredTranslationProvider: { true })
        let translationModel = CloudModel(
            deviceId: "unit-test", model_identifier: "unit/wire-model", endpoint: "https://example.invalid/v1/\(api == .completions ? "chat/completions" : "responses")", token: "sk-unit-test",
            capabilities: [.tool], response_format: api == .completions ? .chatCompletions : .responses,
        )
        translator.translate(inputText: "Hello", model: .cloud(translationModel), language: "French", structured: true)
        await translator.waitForCurrentTranslation()
        let body = try WireTest.json(#require(tap.bodies.first, "translation sent no request"))
        let choice = try #require(body["tool_choice"] as? [String: Any], "structured translation sent no tool_choice")
        let chosen = api == .completions ? (choice["function"] as? [String: Any])?["name"] as? String : choice["name"] as? String
        #expect(choice["type"] as? String == "function" && chosen == TranslationProviderModel.outputTranslationToolName)
        #expect(toolNames(body) == [TranslationProviderModel.outputTranslationToolName])
    }

    @Test @MainActor
    func `representative request bodies keep their wire bytes`() async throws {
        let goldens = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: WireTest.goldenURL)) as? [String: String])
        var seen: Set<String> = []
        for api in WireTest.API.allCases {
            for wireCase in WireTest.cases {
                let key = WireTest.key(wireCase, api)
                seen.insert(key)
                let actual = try await WireTest.body(of: wireCase, api)
                #expect(actual == goldens[key], "\(key) wire body changed:\n\(actual)")
            }
        }
        #expect(Set(goldens.keys) == seen)
    }
}
