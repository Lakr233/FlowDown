import ChatClientKit
import Foundation
import KWWKAgent
import KWWKAI
import Storage

/// How a FlowDown cloud model runs on kwwk: the `Model` with a compat that keeps the request what FlowDown sends today
/// (the pin list of the step-2 request spike, `spike-req-report.md`), the provider that sends it, and the agent
/// options around them. Nothing uses it until the kwwk path is switched on.
enum KWWKModelFactory {
    /// `Model.provider` of every FlowDown cloud model. It names no vendor, so none of kwwk's vendor defaults apply (image
    /// limit, tool-call id length, developer role, cache keys); the compat below sets each of them anyway.
    static let providerName = "flowdown"
    static let completionsAPI = "openai-completions"
    static let responsesAPI = "openai-responses"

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

        init(
            identifier: String, endpoint: String, token: String = "", headers: [String: String] = [:], bodyFields: String = "",
            capabilities: Set<ModelCapabilities> = [], contextWindow: Int = ModelContextLength.medium_64k.rawValue,
            responseFormat: CloudModel.ResponseFormat = .chatCompletions,
        ) {
            self.identifier = identifier
            self.endpoint = endpoint
            self.token = token
            self.headers = headers
            self.bodyFields = bodyFields
            self.capabilities = capabilities
            self.contextWindow = contextWindow
            self.responseFormat = responseFormat
        }

        init(_ model: CloudModel) {
            self.init(
                identifier: model.model_identifier, endpoint: model.endpoint, token: model.token, headers: model.headers,
                bodyFields: model.bodyFields, capabilities: model.capabilities, contextWindow: model.context.rawValue,
                responseFormat: model.response_format,
            )
        }

        var api: String { responseFormat == .responses ? KWWKModelFactory.responsesAPI : KWWKModelFactory.completionsAPI }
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
            id: configuration.identifier, name: configuration.identifier, api: configuration.api, provider: providerName,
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

    /// The provider for one model and one tool set. `tools` are the request's definitions: those FlowDown sends strict
    /// (MCP tools) make every tool strict, as `RequestSanitizer` does.
    static func provider(_ configuration: Configuration, tools: [ChatRequestBody.Tool]?, client: any HTTPClient = URLSessionHTTPClient.shared) throws -> any APIProvider {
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
            return OpenAICompletionsProvider(
                api: completionsAPI, client: client, defaultAPIKey: token,
                urlBuilder: { _, _, _ in url },
                bodyDecorator: { root, _, _, _ in rewrite.apply(toBody: &root) },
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
    static func registry(_ configuration: Configuration, tools: [ChatRequestBody.Tool]?, client: any HTTPClient = URLSessionHTTPClient.shared) async throws -> APIRegistry {
        let registry = APIRegistry()
        let made = try provider(configuration, tools: tools, client: client)
        await registry.register(made, scope: providerName)
        return registry
    }

    static func streamFn(registry: APIRegistry) -> StreamFn {
        { model, context, options in try await KWWKAI.stream(model: model, context: context, options: options, registry: registry) }
    }

    // MARK: Agent

    /// The agent around one model: no compaction (it rewrites history), no tool catalog (it changes the tools and the
    /// system prompt as tools load; `AgentState.toolCatalog` stays nil), no thinking level, FlowDown's `convertToLlm`.
    static func agentOptions(
        _ configuration: Configuration, registry: APIRegistry, systemPrompt: String, messages: [KWWKAI.Message], tools: [AgentTool],
    ) -> AgentOptions {
        AgentOptions(
            initialState: AgentInitialState(systemPrompt: systemPrompt, model: model(configuration), thinkingLevel: .off, tools: tools, messages: messages),
            streamFn: streamFn(registry: registry),
            convertToLlm: KWWKRequestPasses.convertToLlm(preservesThinking: configuration.capabilities.contains(.preservedThinking)),
            compaction: nil,
        )
    }
}

/// What FlowDown changes in kwwk's request, as today's `RequestSanitizer` and `RemoteRequestBuilder` do it.
struct KWWKRequestRewrite: Sendable {
    /// Tools FlowDown sends with `strict: true` (MCP tools).
    var strictToolNames: Set<String> = []
    /// `CloudModel.bodyFields` as JSON object bytes, merged over the body's top-level keys.
    var bodyFields: Data?
    /// `CloudModel.headers`, set after kwwk's own headers (they can replace `Authorization`, as today).
    var headers: [String: String] = [:]

    init(strictToolNames: Set<String> = [], bodyFields: Data? = nil, headers: [String: String] = [:]) {
        self.strictToolNames = strictToolNames
        self.bodyFields = bodyFields
        self.headers = headers
    }

    init(_ configuration: KWWKModelFactory.Configuration, tools: [ChatRequestBody.Tool]?) {
        let fields = configuration.bodyFields.nilIfEmpty.flatMap { $0.data(using: .utf8) }
        // `ModelManager.modelBodyFields(for:)`: only a JSON object counts.
        let isObject = (fields.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) != nil
        self.init(
            strictToolNames: KWWKToolConversion.strictToolNames(in: tools ?? []),
            bodyFields: isObject ? fields : nil,
            headers: configuration.headers,
        )
    }

    var changesBody: Bool { !strictToolNames.isEmpty || bodyFields != nil }

    func apply(toBody root: inout [String: Any]) {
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
        return (headers, (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? body)
    }
}
