import ChatClientKit
import Combine
import Foundation
import FoundationModels
import KWWKAI
@preconcurrency import Storage

#if compiler(>=6.4)
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Generable(description: "Structured translation output containing ordered source and translated segments.")
    private struct GeneratedTranslationBatch {
        @Guide(description: "Ordered list of {input, translated} segments corresponding to the source text.")
        var segments: [GeneratedTranslationSegment]
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Generable(description: "A single translated segment pairing source text with its translation.")
    private struct GeneratedTranslationSegment {
        @Guide(description: "The source segment text.") var input: String
        @Guide(description: "The translated segment text.") var translated: String
    }
#endif

@MainActor
final class TranslationProviderModel: ObservableObject {
    @MainActor
    final class ErrorState: ObservableObject {
        @Published private(set) var message: String?
        fileprivate func update(_ error: Error?) {
            let next = error?.localizedDescription
            if message != next { message = next }
        }
    }

    typealias ServiceFactory = (TranslationModelOption) throws -> any ChatService
    typealias AdditionalPromptProvider = () -> String
    typealias StructuredTranslationProvider = () -> Bool

    static let outputTranslationToolName = "output_translation"
    static let outputTranslationTool: ChatRequestBody.Tool = .function(
        name: outputTranslationToolName,
        description: "Outputs translated chunks as structured segments.\nYou must deliver every translation chunk through this tool as ordered {input, translated} pairs.",
        parameters: [
            "type": "object", "additionalProperties": false, "required": ["segments"],
            "properties": ["segments": [
                "type": "array", "description": "Ordered list of {input, translated} segments corresponding to the source text.",
                "items": [
                    "type": "object", "additionalProperties": false, "required": ["input", "translated"],
                    "properties": [
                        "input": ["type": "string", "description": "The source segment text."],
                        "translated": ["type": "string", "description": "The translated segment text."],
                    ],
                ],
            ]],
        ],
        strict: true
    )

    let errorState = ErrorState()
    let stateDidChange = PassthroughSubject<Void, Never>()
    @Published private(set) var translationPlainResult = ""
    @Published private(set) var translationSegmentedResult: [TranslationSegment] = []
    @Published private(set) var translationError: Error? { didSet { errorState.update(translationError) } }
    @Published private(set) var isTranslating = false
    @Published private(set) var activeModeIsStructured = false
    @Published private(set) var translationRevision = 0

    var copyableResult: String {
        activeModeIsStructured || !translationSegmentedResult.isEmpty
            ? translationSegmentedResult.map(\.translated).joined(separator: "\n")
            : translationPlainResult
    }

    private let serviceFactory: ServiceFactory?
    private let eventSourceFactory: (any EventSourceProducing)?
    private let subscriptionTokens: (any SubscriptionTokenProviding)?
    private let httpClient: (any HTTPClient)?
    private let additionalPromptProvider: AdditionalPromptProvider
    private let structuredTranslationProvider: StructuredTranslationProvider
    private var translationTask: Task<Void, Never>?
    private var segmentAccumulator = TranslationSegmentStreamAccumulator()

    init(
        serviceFactory: ServiceFactory? = nil,
        eventSourceFactory: (any EventSourceProducing)? = nil,
        subscriptionTokens: (any SubscriptionTokenProviding)? = nil,
        httpClient: (any HTTPClient)? = nil,
        additionalPromptProvider: AdditionalPromptProvider? = nil,
        structuredTranslationProvider: StructuredTranslationProvider? = nil,
    ) {
        self.serviceFactory = serviceFactory
        self.eventSourceFactory = eventSourceFactory
        self.subscriptionTokens = subscriptionTokens
        self.httpClient = httpClient
        self.additionalPromptProvider = additionalPromptProvider ?? { AppGroup.readText(from: AppGroup.sharedAdditionalPromptURL) }
        self.structuredTranslationProvider = structuredTranslationProvider ?? { readSharedStructuredTranslationEnabled() }
    }

    deinit { translationTask?.cancel() }

    func translate(inputText: String, model: TranslationModelOption, language: String, structured: Bool? = nil) {
        translationTask?.cancel()
        let useStructured = (structured ?? structuredTranslationProvider()) && model.supportsTools
        activeModeIsStructured = useStructured
        translationRevision += 1
        let revision = translationRevision
        (isTranslating, translationError, translationPlainResult, translationSegmentedResult, segmentAccumulator) = (true, nil, "", [], .init())
        stateDidChange.send()

        translationTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await runTranslation(inputText: inputText, model: model, language: language, useStructured: useStructured, revision: revision)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { translationError = Self.mappedError(for: error, model: model) }
            }
            if !Task.isCancelled, revision == translationRevision {
                (isTranslating, translationTask) = (false, nil)
                stateDidChange.send()
            }
        }
    }

    func waitForCurrentTranslation() async { await translationTask?.value }

    private func runTranslation(inputText: String, model: TranslationModelOption, language: String, useStructured: Bool, revision: Int) async throws {
        if serviceFactory == nil, model == .privateCloudCompute, useStructured {
            #if compiler(>=6.4)
                if #available(iOS 27.0, macCatalyst 27.0, *) {
                    try await runPrivateCloudComputeStructuredTranslation(inputText: inputText, language: language, revision: revision)
                    return
                }
            #endif
            throw PrivateCloudComputeUnavailableError(reason: .operatingSystemTooOld)
        }

        let service = try makeChatService(for: model, useStructured: useStructured, revision: revision)
        let request = makeRequestBody(inputText: inputText, model: model, language: language, useStructured: useStructured)
        var receivedReasoning = false
        for try await chunk in try await service.streamingChat(body: request) {
            if Task.isCancelled || revision != translationRevision { return }
            switch chunk {
            case let .reasoning(value):
                if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { receivedReasoning = true }
            case let .text(value) where !useStructured && !value.isEmpty:
                translationPlainResult += value
                stateDidChange.send()
            case let .tool(call) where useStructured && Self.matchesOutputTranslationTool(call.name):
                if segmentAccumulator.reconcile(callID: call.id, arguments: call.args) {
                    translationSegmentedResult = segmentAccumulator.segments
                    stateDidChange.send()
                }
            default: break
            }
        }
        if Task.isCancelled || revision != translationRevision { return }
        if useStructured {
            guard !translationSegmentedResult.isEmpty else {
                throw Self.makeTranslationError(code: -2, service: service, fallback: String(localized: "The model did not return structured translation chunks."))
            }
            return
        }
        var normalized = translationPlainResult.trimmingCharacters(in: .whitespacesAndNewlines)
        for terminator in ChatClientConstants.additionalTerminatingTokens {
            while normalized.hasSuffix(terminator) { normalized.removeLast(terminator.count) }
        }
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        if translationPlainResult != normalized {
            translationPlainResult = normalized
            stateDidChange.send()
        }
        let collectedError = service.collectedErrors?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if normalized.isEmpty, !collectedError.isEmpty || !receivedReasoning {
            throw Self.makeTranslationError(code: -1, service: service, fallback: String(localized: "Failed to generate text."))
        }
    }

    #if compiler(>=6.4)
        @available(iOS 27.0, macCatalyst 27.0, *)
        private func runPrivateCloudComputeStructuredTranslation(inputText: String, language: String, revision: Int) async throws {
            let pccModel = PrivateCloudComputeModel.shared
            if case let .unavailable(reason) = pccModel.availabilityState { throw PrivateCloudComputeUnavailableError(reason: reason) }
            let instructions = makeBaseInstruction(language: language, bodyRules: "Preserve any Markdown formatting in the source text. The text to translate will be provided as the user message.")
                + "\n\nIMPORTANT: Provide ordered `{input, translated}` pairs in `segments` corresponding to the source chunks or lines, preserving any Markdown formatting inside both fields."
            let session = LanguageModelSession(model: pccModel.languageModel, instructions: instructions)
            let stream = session.streamResponse(
                to: inputText, generating: GeneratedTranslationBatch.self, options: GenerationOptions(),
                contextOptions: ContextOptions(includeSchemaInPrompt: true, reasoningLevel: .deep)
            )
            var segmentIDs: [UUID] = []
            for try await snapshot in stream {
                if Task.isCancelled || revision != translationRevision { return }
                let partials = snapshot.content.segments ?? []
                while segmentIDs.count < partials.count { segmentIDs.append(UUID()) }
                let updated: [TranslationSegment] = partials.enumerated().compactMap { i, p in
                    let (input, translated) = (p.input ?? "", p.translated ?? "")
                    return input.isEmpty && translated.isEmpty ? nil : TranslationSegment(id: segmentIDs[i], input: input, translated: translated)
                }
                if updated != translationSegmentedResult {
                    translationSegmentedResult = updated
                    stateDidChange.send()
                }
            }
            if Task.isCancelled || revision != translationRevision { return }
            guard !translationSegmentedResult.isEmpty else {
                throw NSError(domain: "Translation", code: -2, userInfo: [NSLocalizedDescriptionKey: String(localized: "The model did not return structured translation chunks.")])
            }
        }
    #endif

    private func applyStreamedToolEvents(_ events: [ToolCallStreamEvent], forRevision revision: Int) {
        guard revision == translationRevision, isTranslating else { return }
        if events.reduce(false, { segmentAccumulator.consume($1) || $0 }) {
            translationSegmentedResult = segmentAccumulator.segments
            stateDidChange.send()
        }
    }

    private static func makeTranslationError(code: Int, service: any ChatService, fallback: String) -> NSError {
        let collected = service.collectedErrors?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return NSError(domain: "Translation", code: code, userInfo: [NSLocalizedDescriptionKey: collected.isEmpty ? fallback : collected])
    }

    private func makeBaseInstruction(language: String, bodyRules: String) -> String {
        var instruction = "You are a professional translator. Your task is to translate the input text into \(language).\n\n\(bodyRules)"
        let additional = additionalPromptProvider()
        if !additional.isEmpty { instruction += "\n\n" + additional }
        return instruction
    }

    func makeRequestBody(inputText: String, model: TranslationModelOption, language: String, useStructured: Bool) -> ChatRequestBody {
        let bodyRules = useStructured
            ? "Preserve any Markdown formatting in the source text. The text to translate will be provided as the user message."
            : "Strict Rules:\n1. **Pure Output**: Output ONLY the translated result. Do not include explanations, preambles, quotes, or the original source text.\n2. **Preserve Structure & Formatting**: Preserve the line structure, empty lines, and any Markdown formatting from the source text.\n\nThe text to translate will be provided as the user message."
        var instruction = makeBaseInstruction(language: language, bodyRules: bodyRules)
        if useStructured {
            instruction += "\n\nIMPORTANT: Structured translation mode is enabled.\n- Do NOT output normal assistant text before or after tool calls.\n- You MUST output EVERY translation chunk strictly by calling the tool `\(Self.outputTranslationToolName)`.\n- Provide ordered `{input, translated}` pairs in `segments` corresponding to the source chunks or lines, preserving any Markdown formatting inside both fields."
        }
        let leading: ChatRequestBody.Message = model.usesDeveloperRole ? .developer(content: .text(instruction)) : .system(content: .text(instruction))
        let toolChoice: ChatRequestBody.ToolChoice? = (useStructured && !model.omitsForcedToolChoice)
            ? .function(name: Self.outputTranslationToolName)
            : nil
        return ChatRequestBody(
            model: model.requestModelIdentifier, messages: [leading, .user(content: .parts([.text(inputText)]))],
            stream: true, tools: useStructured ? [Self.outputTranslationTool] : nil,
            toolChoice: toolChoice
        )
    }

    private static func matchesOutputTranslationTool(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == Self.outputTranslationToolName || lower.hasSuffix(".\(Self.outputTranslationToolName)")
    }

    nonisolated static func decodeTranslationSegments(from arguments: String) -> [TranslationSegment] {
        struct SegmentPayload: Decodable { let input, translated: String }
        struct BatchPayload: Decodable { let segments: [SegmentPayload] }
        let (data, decoder) = (Data(arguments.utf8), JSONDecoder())
        if let batch = try? decoder.decode(BatchPayload.self, from: data) {
            return batch.segments.map { TranslationSegment(input: $0.input, translated: $0.translated) }
        }
        if let single = try? decoder.decode(SegmentPayload.self, from: data) {
            return [TranslationSegment(input: single.input, translated: single.translated)]
        }
        return []
    }

    static func mappedError(
        for error: Error, model: TranslationModelOption, appleIntelligenceDisabled: Bool? = nil,
        formatTime: (Date) -> String = { PrivateCloudComputePresentation.formatResetTime($0) }
    ) -> Error {
        guard model.isPrivateCloudCompute, let failure = privateCloudComputeFailure(from: error) else { return error }
        let disabled = appleIntelligenceDisabled ?? isAppleIntelligenceDisabled()
        return NSError(domain: "Translation.PrivateCloudCompute", code: -1, userInfo: [NSLocalizedDescriptionKey: PrivateCloudComputePresentation.failureText(for: failure, appleIntelligenceDisabled: disabled, formatTime: formatTime)])
    }

    static func privateCloudComputeFailure(from error: Error) -> PrivateCloudComputeFailure? {
        if let error = error as? PrivateCloudComputeUnavailableError { return .unavailable(error.reason) }
        #if compiler(>=6.4)
            if #available(iOS 27.0, macCatalyst 27.0, *) { return PrivateCloudComputeModel.failure(from: error) }
        #endif
        return nil
    }

    private static func isAppleIntelligenceDisabled() -> Bool {
        if #available(iOS 26.0, macCatalyst 26.0, *) { return SystemLanguageModel.default.availability == .unavailable(.appleIntelligenceNotEnabled) }
        return false
    }

    private func makeChatService(for model: TranslationModelOption, useStructured: Bool, revision: Int) throws -> any ChatService {
        if let serviceFactory { return try serviceFactory(model) }
        switch model {
        case .privateCloudCompute:
            #if compiler(>=6.4)
                if #available(iOS 27.0, macCatalyst 27.0, *) { return PrivateCloudComputeChatClient(configuration: .init(reasoningDepth: .deep)) }
            #endif
            throw PrivateCloudComputeUnavailableError(reason: .operatingSystemTooOld)
        case let .subscription(sub):
            let sessionID = UUID().uuidString.lowercased()
            let tokens = subscriptionTokens ?? SubscriptionSessions.shared
            let client = httpClient ?? SubscriptionRequestClient.httpClient
            let usesKWWKNative = sub.provider.isKWWKNative
                && !(sub.provider == .kimiCode && !tokens.hasKWWKCredentials(for: sub.accountID))
            if usesKWWKNative {
                let kwwkModel = KWWKSubscriptionCatalog.kwwkModel(
                    identifier: sub.modelIdentifier,
                    provider: sub.provider,
                    region: sub.region,
                    providerScope: SubscriptionHTTPDefaults.providerScope(for: sub.id),
                )
                let apiProvider = KWWKSubscriptionAPIProvider(
                    api: kwwkModel.api,
                    accountID: sub.accountID,
                    provider: sub.provider,
                    region: sub.region,
                    sessionID: sessionID,
                    tokens: tokens,
                    httpClient: client,
                )
                var toolCallHandler: KWWKChatServiceAdapter.ToolCallEventHandler?
                if useStructured {
                    toolCallHandler = { @Sendable [weak self] events in
                        await self?.applyStreamedToolEvents(events, forRevision: revision)
                    }
                }
                return KWWKChatServiceAdapter(
                    model: kwwkModel,
                    provider: apiProvider,
                    sessionID: sessionID,
                    targetToolName: useStructured ? Self.outputTranslationToolName : nil,
                    onToolCallEvents: toolCallHandler,
                )
            }
            let requestClient = SubscriptionRequestClient(
                accountID: sub.accountID,
                provider: sub.provider,
                responseFormat: sub.responseFormat,
                sessionID: sessionID,
                tokens: tokens,
                inner: client,
            )
            let endpoint = resolveEndpointComponents(from: sub.endpoint)
            var dependencies = RemoteClientDependencies.live
            dependencies.requestSanitizer = EmptyRequestSanitizer()
            let base: any EventSourceProducing = eventSourceFactory ?? SubscriptionEventSourceFactory(client: requestClient)
            dependencies.eventSourceFactory = useStructured
                ? ToolCallArgumentTapEventSourceFactory(base: base, targetToolName: Self.outputTranslationToolName) { [weak self] events in
                    await self?.applyStreamedToolEvents(events, forRevision: revision)
                }
                : base
            return switch sub.responseFormat {
            case .chatCompletions:
                RemoteCompletionsChatClient(model: sub.modelIdentifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: "", additionalHeaders: [:], additionalBodyField: [:], dependencies: dependencies)
            case .responses:
                RemoteResponsesChatClient(model: sub.modelIdentifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: "", additionalHeaders: [:], additionalBodyField: [:], dependencies: dependencies)
            }
        case let .cloud(cloudModel):
            let endpoint = resolveEndpointComponents(from: cloudModel.endpoint)
            let body = try resolveBodyFields(cloudModel.bodyFields)
            var dependencies = RemoteClientDependencies.live
            dependencies.requestSanitizer = EmptyRequestSanitizer()
            let base = eventSourceFactory ?? dependencies.eventSourceFactory
            dependencies.eventSourceFactory = useStructured
                ? ToolCallArgumentTapEventSourceFactory(base: base, targetToolName: Self.outputTranslationToolName) { [weak self] events in
                    await self?.applyStreamedToolEvents(events, forRevision: revision)
                }
                : base
            return switch cloudModel.response_format {
            case .chatCompletions:
                RemoteCompletionsChatClient(model: cloudModel.model_identifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: cloudModel.token, additionalHeaders: cloudModel.headers, additionalBodyField: body, dependencies: dependencies)
            case .responses:
                RemoteResponsesChatClient(model: cloudModel.model_identifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: cloudModel.token, additionalHeaders: cloudModel.headers, additionalBodyField: body, dependencies: dependencies)
            }
        }
    }

    private func resolveBodyFields(_ input: String) throws -> [String: Any] {
        if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
        guard let dictionary = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any] else { throw URLError(.unknown) }
        return dictionary
    }

    private func resolveEndpointComponents(from endpoint: String) -> (baseURL: String?, path: String?) {
        guard !endpoint.isEmpty, let components = URLComponents(string: endpoint), components.host != nil else {
            return (endpoint.isEmpty ? nil : endpoint, endpoint.isEmpty ? nil : "/")
        }
        var (base, path) = (URLComponents(), URLComponents())
        (base.scheme, base.user, base.password, base.host, base.port) = (components.scheme, components.user, components.password, components.host, components.port)
        let pathValue = components.path.isEmpty ? "/" : components.path
        (path.path, path.queryItems, path.fragment) = (pathValue, components.queryItems, components.fragment)
        return (base.string, path.string ?? pathValue)
    }
}
