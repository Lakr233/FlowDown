import ChatClientKit
import Foundation
import KWWKAgent
import KWWKAI
import Storage

/// How a FlowDown cloud model runs on kwwk: the `Model` with a compat that keeps the request what FlowDown sends today
/// (the pin list of the step-2 request spike, `spike-req-report.md`), the provider that sends it, and the agent
/// options around them. Nothing uses it until the kwwk path is switched on.
enum KWWKModelFactory {
    /// `Model.provider` of a cloud model built from loose values (the tests). It names no vendor, so none of kwwk's vendor
    /// defaults apply (image limit, tool-call id length, developer role, cache keys); the compat below sets each of them
    /// anyway. A model of the settings gets `providerScope(for:)` instead.
    static let providerName = "flowdown"
    static let completionsAPI = "openai-completions"
    static let responsesAPI = "openai-responses"

    /// `Model.provider` of a cloud model of the settings, and the scope its provider is registered under, so that every
    /// model in one registry answers for itself. kwwk matches no vendor by a prefix or a part of the name.
    static func providerScope(for id: CloudModel.ID) -> String { "fd.\(id)" }

    /// What a request needs from a FlowDown cloud model.
    struct Configuration {
        var identifier: String
        var endpoint: String
        var token: String
        var headers: [String: String]
        /// `CloudModel.bodyFields`: a JSON object merged into every request body; anything else adds nothing.
        var bodyFields: String
        var capabilities: Set<ModelCapabilities>
        var contextWindow: Int
        var responseFormat: CloudModel.ResponseFormat
        /// `Model.provider` and the registry scope of the model's provider.
        var providerScope: String

        init(
            identifier: String, endpoint: String, token: String = "", headers: [String: String] = [:], bodyFields: String = "",
            capabilities: Set<ModelCapabilities> = [], contextWindow: Int = ModelContextLength.medium_64k.rawValue,
            responseFormat: CloudModel.ResponseFormat = .chatCompletions, providerScope: String = KWWKModelFactory.providerName,
        ) {
            self.identifier = identifier
            self.endpoint = endpoint
            self.token = token
            self.headers = headers
            self.bodyFields = bodyFields
            self.capabilities = capabilities
            self.contextWindow = contextWindow
            self.responseFormat = responseFormat
            self.providerScope = providerScope
        }

        init(_ model: CloudModel) {
            self.init(
                identifier: model.model_identifier, endpoint: model.endpoint, token: model.token, headers: model.headers,
                bodyFields: model.bodyFields, capabilities: model.capabilities, contextWindow: model.context.rawValue,
                responseFormat: model.response_format, providerScope: KWWKModelFactory.providerScope(for: model.id),
            )
        }

        var api: String { responseFormat == .responses ? KWWKModelFactory.responsesAPI : KWWKModelFactory.completionsAPI }

        /// Why the kwwk path cannot run this model yet; nil when it can.
        var unsupported: KWWKModelFactory.Unsupported? { KWWKModelFactory.generatesImages(bodyFields: bodyFields) ? .generatesImages : nil }
    }

    /// A model the kwwk path does not run in step 2 (PM decision 3). Commit 6 shows a notice for it.
    enum Unsupported: Equatable, Sendable {
        /// kwwk carries the images a model generates since yellowplushq/kwwk#392 (`AssistantBlock.image`), but FlowDown
        /// does not keep them yet: the path ignores them (`FDConvSession`, `KWWKRequestPasses`), so a generated image
        /// would be lost. FlowDown wires them into its storage and rows in step 3.
        case generatesImages
    }

    /// Whether the model is set up to answer with images. ModelCapabilities has no such capability; the only flag today
    /// is in the body fields the model editor's Modalities menu writes (`BodyFieldsPreset.ModalityDirection`): "image" in
    /// `output_modalities` (the menu's Output), or in `modalities` (the menu's Input, but the key OpenRouter and OpenAI
    /// read as the output modalities: OpenRouter generates images for `"modalities": ["image", "text"]`). A model that
    /// returns images without either field is not detected here; on-device models report theirs at run time
    /// (`ChatServiceBridgeProvider.Signal.generatedImage`).
    static func generatesImages(bodyFields: String) -> Bool {
        guard let data = bodyFields.nilIfEmpty?.data(using: .utf8),
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        return ["output_modalities", "modalities"].contains { key in
            let value = fields[key]
            let values = (value as? [Any])?.compactMap { $0 as? String } ?? (value as? String).map { [$0] } ?? []
            return values.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "image" }
        }
    }

    // MARK: Model

    /// Every request field FlowDown does not send today switched off, and every behaviour kwwk would guess from the
    /// provider name or the endpoint set to what FlowDown does.
    static func compat(capabilities: Set<ModelCapabilities>) -> ModelCompat {
        var compat = ModelCompat()
        // Not sent today: no `store`, no `stream_options`, no output limit (`maxCompletionTokens: nil`).
        compat.supportsStore = false
        compat.supportsUsageInStreaming = false
        compat.omitsAutomaticOutputLimit = true
        compat.maxTokensField = "max_completion_tokens"
        // `"strict": false` on every tool, as `ModelTool.definition` sends it; MCP tools are made strict by the provider.
        compat.supportsStrictMode = true
        // The developer role by FlowDown's own capability (kwwk also needs `Model.reasoning`, see `model(_:)`).
        compat.supportsDeveloperRole = capabilities.contains(.developerRole)
        // No thinking controls: FlowDown sends no `thinking`, no `reasoning_effort` and no placeholder `reasoning_content`.
        compat.thinkingFormat = "openai"
        compat.supportsReasoningEffort = false
        compat.requiresReasoningContentOnAssistantMessages = false
        compat.requiresThinkingAsText = false
        compat.requiresToolResultName = false
        compat.requiresAssistantAfterToolResult = false
        compat.zaiToolStream = false
        // Nothing cache-related: no `prompt_cache_key`, no session-affinity headers, no 24h retention, no `cache_control`.
        compat.sendsPromptCacheKey = false
        compat.sendSessionAffinityHeaders = false
        compat.supportsLongCacheRetention = false
        compat.cacheControlFormat = nil
        // Every image is sent today; kwwk keeps 5 for a provider it does not know.
        compat.maxImagesPerRequest = Int.max
        compat.maxToolCallIdLength = 64
        return compat
    }

    static func model(_ configuration: Configuration) -> KWWKAI.Model {
        var input: [KWWKAI.InputModality] = [.text]
        if configuration.capabilities.contains(.visual) { input.append(.image) }
        if configuration.capabilities.contains(.auditory) { input.append(.audio) }
        // kwwk sends the developer role only when `reasoning` and `supportsDeveloperRole` are both true; with this compat
        // `reasoning` adds nothing else to a chat-completions request. For the Responses API, `thinkingLevelMap["off"]`
        // set to null keeps it from sending `reasoning: {effort: "none"}` when no level is asked for.
        return KWWKAI.Model(
            id: configuration.identifier, name: configuration.identifier, api: configuration.api, provider: configuration.providerScope,
            baseURL: configuration.endpoint, reasoning: configuration.capabilities.contains(.developerRole), input: input,
            contextWindow: configuration.contextWindow, compat: compat(capabilities: configuration.capabilities),
            thinkingLevelMap: ["off": String?.none],
        )
    }

    // MARK: Provider

    /// The URL today's client sends to: the endpoint split by `resolveEndpointComponents` and joined again as
    /// `RemoteRequestBuilder.makeRequest` joins it (kwwk's own builder would append `/v1/chat/completions`).
    static func requestURL(endpoint: String) -> URL? {
        let parts = ModelManager.resolveEndpointComponents(from: endpoint)
        let path = parts.path.map { $0.isEmpty || $0.hasPrefix("/") ? $0 : "/\($0)" } ?? ""
        guard let baseURL = parts.baseURL, var components = URLComponents(string: baseURL), let pathComponents = URLComponents(string: path) else { return nil }
        components.path += pathComponents.path
        components.queryItems = pathComponents.queryItems
        return components.url
    }

    /// Where a cloud model's requests go: each on a session of its own, as today's (`KWWKPerRequestHTTPClient`), never
    /// kwwk's `URLSessionHTTPClient.shared`, whose pool reuses connections left idle.
    static let httpClient: any HTTPClient = KWWKPerRequestHTTPClient()

    /// The provider for one model and one tool set. `tools` are the request's definitions: those FlowDown sends strict
    /// (MCP tools) make every tool strict, as `RequestSanitizer` does.
    static func provider(_ configuration: Configuration, tools: [ChatRequestBody.Tool]?, client: any HTTPClient = KWWKModelFactory.httpClient) throws -> any APIProvider {
        // The error today's client throws for the same endpoint.
        guard let url = requestURL(endpoint: configuration.endpoint) else {
            if configuration.responseFormat == .responses { throw RemoteResponsesChatClient.Error.invalidURL }
            throw RemoteCompletionsChatClient.Error.invalidURL
        }
        let rewrite = KWWKRequestRewrite(configuration, tools: tools)
        // An empty token sends no `Authorization` (kwwk would send "Bearer ").
        let token = configuration.token.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        switch configuration.responseFormat {
        case .chatCompletions:
            // kwwk writes the body with `/` left as it is (yellowplushq/kwwk#391), as today's client does, except that with
            // body fields today's client writes it again with `JSONSerialization` and `/` becomes `\/`: that body goes through
            // the rewriting client, which writes it as today's (the rewrite gives the same result run twice).
            return OpenAICompletionsProvider(
                api: completionsAPI, client: rewrite.bodyFields == nil ? client : KWWKRewritingHTTPClient(inner: client, rewrite: rewrite),
                defaultAPIKey: token,
                urlBuilder: { _, _, _ in url },
                bodyDecorator: { root, _, context, _ in
                    KWWKRequestRewrite.restoringUnparsedArguments(in: &root, context: context)
                    rewrite.apply(toBody: &root)
                },
                headersDecorator: { headers, _, _, _ in rewrite.apply(toHeaders: &headers) },
            )
        case .responses:
            // The Responses provider has neither decorator: the same rewrite runs on what it hands to the client.
            return OpenAIResponsesProvider(
                api: responsesAPI, client: KWWKRewritingHTTPClient(inner: client, rewrite: rewrite), webSocketClient: nil,
                defaultAPIKey: token, urlBuilder: { _, _, _ in url },
            )
        }
    }

    /// A registry of its own holding only this model's provider, so nothing registered elsewhere answers for it.
    static func registry(_ configuration: Configuration, tools: [ChatRequestBody.Tool]?, client: any HTTPClient = KWWKModelFactory.httpClient) async throws -> APIRegistry {
        let registry = APIRegistry()
        let made = try provider(configuration, tools: tools, client: client)
        await registry.register(made, scope: configuration.providerScope)
        return registry
    }

    /// `StreamFn` on a private registry. No `sessionId` is ever passed (`StreamOptions.sessionId` stays nil): with the
    /// pinned compat it would add nothing for most hosts, but kwwk names the conversation in `x-grok-conv-id` for xAI
    /// (api.x.ai, both APIs) and sends `x-opencode-session` to the OpenCode gateway whatever it is given, with no compat
    /// switch for either; FlowDown sends neither today. kwwk uses it for nothing else FlowDown needs (no WebSocket, no
    /// account routing).
    static func streamFn(registry: APIRegistry) -> StreamFn {
        { model, context, options in try await KWWKAI.stream(model: model, context: context, options: options, registry: registry) }
    }

    // MARK: Agent

    /// Provider attempts per assistant turn, the first included, passed as `AgentOptions.maxProviderAttempts`
    /// (yellowplushq/kwwk#390). One, as today's client sends a request once (PM decision 3): a retryable cloud failure
    /// (timeout, transport, rate limit, server) ends the turn with its error at once, with no `streamRetry`, where kwwk's
    /// default would ask up to 8 times (5 for a timeout) over about a minute and a half. Bridge failures are never retried
    /// either (`ChatServiceBridgeProvider`, `shouldRetry: false`).
    static let providerAttempts = 1

    /// The agent around one cloud model, see `agentOptions(model:capabilities:registry:systemPrompt:messages:tools:)`.
    static func agentOptions(
        _ configuration: Configuration, registry: APIRegistry, systemPrompt: String, messages: [KWWKAI.Message], tools: [AgentTool],
    ) -> AgentOptions {
        agentOptions(
            model: model(configuration), capabilities: configuration.capabilities, registry: registry, systemPrompt: systemPrompt,
            messages: messages, tools: tools,
        )
    }

    /// The agent around one model (a cloud model, or one the bridge runs): no compaction (it rewrites history), no tool
    /// catalog (it changes the tools and the system prompt as tools load; `AgentState.toolCatalog` stays nil), no thinking
    /// level, no session id (see `streamFn`), FlowDown's `convertToLlm`, one attempt per turn (`providerAttempts`).
    static func agentOptions(
        model: KWWKAI.Model, capabilities: Set<ModelCapabilities>, registry: APIRegistry, systemPrompt: String,
        messages: [KWWKAI.Message], tools: [AgentTool],
    ) -> AgentOptions {
        AgentOptions(
            initialState: AgentInitialState(systemPrompt: systemPrompt, model: model, thinkingLevel: .off, tools: tools, messages: messages),
            streamFn: streamFn(registry: registry),
            maxProviderAttempts: providerAttempts,
            convertToLlm: KWWKRequestPasses.convertToLlm(preservesThinking: capabilities.contains(.preservedThinking)),
            compaction: nil,
        )
    }
}

/// What FlowDown changes in kwwk's request, as today's `RequestSanitizer`, `RemoteRequestBuilder` and (for the Responses
/// API) `ResponsesRequestTransformer` do it.
struct KWWKRequestRewrite: Sendable {
    /// Tools FlowDown sends with `strict: true` (MCP tools).
    var strictToolNames: Set<String> = []
    /// `CloudModel.bodyFields` as JSON object bytes, merged over the body's top-level keys.
    var bodyFields: Data?
    /// `CloudModel.headers`, set after kwwk's own headers (they can replace `Authorization`, as today).
    var headers: [String: String] = [:]
    /// The body is a Responses API body, written as today's `ResponsesRequestTransformer` writes it (see
    /// `writingResponsesAsToday`).
    var responses = false

    init(strictToolNames: Set<String> = [], bodyFields: Data? = nil, headers: [String: String] = [:], responses: Bool = false) {
        self.strictToolNames = strictToolNames
        self.bodyFields = bodyFields
        self.headers = headers
        self.responses = responses
    }

    init(_ configuration: KWWKModelFactory.Configuration, tools: [ChatRequestBody.Tool]?) {
        let fields = configuration.bodyFields.nilIfEmpty.flatMap { $0.data(using: .utf8) }
        // `ModelManager.modelBodyFields(for:)`: only a JSON object counts, and an empty one adds nothing (today's client then
        // does not write the body again).
        let isObject = (fields.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?.isEmpty == false
        self.init(
            strictToolNames: KWWKToolConversion.strictToolNames(in: tools ?? []),
            bodyFields: isObject ? fields : nil,
            headers: configuration.headers,
            responses: configuration.responseFormat == .responses,
        )
    }

    var changesBody: Bool { responses || !strictToolNames.isEmpty || bodyFields != nil }

    func apply(toBody root: inout [String: Any]) {
        // First, so that body fields still win over what it writes (`store`, `instructions`), as they do today.
        if responses { Self.writingResponsesAsToday(&root) }
        // kwwk sends `"tools": []` when no tools are on but the history has calls; today sends no `tools` then.
        if let tools = root["tools"] as? [Any], tools.isEmpty { root.removeValue(forKey: "tools") }
        if var tools = root["tools"] as? [[String: Any]], tools.contains(where: { strictToolNames.contains(Self.name(of: $0) ?? "") }) {
            for index in tools.indices {
                if var function = tools[index]["function"] as? [String: Any] {
                    function["strict"] = true
                    tools[index]["function"] = function
                } else {
                    // The Responses API's flat tool.
                    tools[index]["strict"] = true
                }
            }
            root["tools"] = tools
        }
        if let bodyFields, let fields = (try? JSONSerialization.jsonObject(with: bodyFields)) as? [String: Any] {
            root.merge(fields) { _, new in new }
        }
    }

    func apply(toHeaders target: inout [String: String]) {
        // kwwk asks for `accept: text/event-stream`; today's request has no Accept, its session adds `text/event-stream`
        // (`EventSource`), as `KWWKPerRequestHTTPClient`'s does. A model's own Accept header is set again below.
        for key in Array(target.keys) where key.caseInsensitiveCompare("accept") == .orderedSame {
            target.removeValue(forKey: key)
        }
        // `URLRequest.setValue` replaces a header whatever its case.
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            let replaced = target.keys.filter { $0.caseInsensitiveCompare(key) == .orderedSame }
            for existing in replaced {
                target.removeValue(forKey: existing)
            }
            target[key] = value
        }
    }

    private static func name(of tool: [String: Any]) -> String? {
        ((tool["function"] as? [String: Any])?["name"] ?? tool["name"]) as? String
    }

    // MARK: Responses

    /// kwwk's Responses body as `ResponsesRequestTransformer` writes today's:
    /// - the system prompt, which kwwk sends as the first input item (a `system` or `developer` message), goes in
    ///   `instructions`, trimmed, as today joins the system and developer messages;
    /// - no `store`: kwwk always sends `false`, today sends none (the server's default applies);
    /// - every `function_call` and `function_call_output` gets today's item id (`fc_`/`fco_` and the call id's hash);
    /// - reply text carries `annotations: []` and images `detail: "auto"`, as today encodes them.
    /// The rest is kwwk's and today's alike; the seed comparison lists what still differs (`KWWKModelsTests`, Responses
    /// API seed conversations).
    static func writingResponsesAsToday(_ root: inout [String: Any]) {
        root.removeValue(forKey: "store")
        guard var input = root["input"] as? [[String: Any]] else { return }
        if let first = input.first, first["type"] as? String == "message", ["system", "developer"].contains(first["role"] as? String ?? "") {
            input.removeFirst()
            let prompt = (first["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty { root["instructions"] = prompt }
        }
        for index in input.indices {
            switch input[index]["type"] as? String {
            case "function_call":
                if let callID = input[index]["call_id"] as? String { input[index]["id"] = responsesItemID(prefix: "fc", callID: callID) }
            case "function_call_output":
                if let callID = input[index]["call_id"] as? String { input[index]["id"] = responsesItemID(prefix: "fco", callID: callID) }
            case "message":
                guard var parts = input[index]["content"] as? [[String: Any]] else { continue }
                for part in parts.indices {
                    switch parts[part]["type"] as? String {
                    case "output_text" where parts[part]["annotations"] == nil: parts[part]["annotations"] = [Any]()
                    case "input_image" where parts[part]["detail"] == nil: parts[part]["detail"] = "auto"
                    default: break
                    }
                }
                input[index]["content"] = parts
            default:
                break
            }
        }
        root["input"] = input
    }

    /// `ResponsesRequestTransformer.makeResponsesItemID`: the prefix and the call id's FNV-1a 64-bit hash in hex.
    static func responsesItemID(prefix: String, callID: String) -> String {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in callID.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return "\(prefix)_\(String(hash, radix: 16))"
    }
}

/// The `HTTPClient` the Responses provider sends through: the request rewritten on the way out.
struct KWWKRewritingHTTPClient: HTTPClient {
    let inner: any HTTPClient
    let rewrite: KWWKRequestRewrite

    func stream(url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Swift.Error>) {
        let request = rewritten(headers: headers, body: body)
        return try await inner.stream(url: url, method: method, headers: request.headers, body: request.body, cancellation: cancellation)
    }

    func stream(url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?, timeoutSeconds: TimeInterval) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Swift.Error>) {
        let request = rewritten(headers: headers, body: body)
        return try await inner.stream(url: url, method: method, headers: request.headers, body: request.body, cancellation: cancellation, timeoutSeconds: timeoutSeconds)
    }

    func rewritten(headers: [String: String], body: Data?) -> (headers: [String: String], body: Data?) {
        var headers = headers
        rewrite.apply(toHeaders: &headers)
        guard rewrite.changesBody, let body, var root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return (headers, body) }
        rewrite.apply(toBody: &root)
        // Written as today's client writes it: `JSONEncoder.stableRequestEncoder` (sorted keys, `/` left as it is, as kwwk
        // writes it too), or, with body fields, `JSONSerialization` with sorted keys, which writes `/` as `\/`.
        let options: JSONSerialization.WritingOptions = rewrite.bodyFields == nil ? [.sortedKeys, .withoutEscapingSlashes] : [.sortedKeys]
        return (headers, (try? JSONSerialization.data(withJSONObject: root, options: options)) ?? body)
    }
}
