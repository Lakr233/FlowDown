//
//  TranslationProviderModel.swift
//  FlowDown
//
//  Created by qaq on 13/12/2025.
//

import ChatClientKit
import Combine
import FoundationModels
@preconcurrency import Storage
import SwiftUI

@MainActor
final class TranslationProviderModel: ObservableObject {
    @MainActor
    final class ErrorState: ObservableObject {
        @Published private(set) var message: String?

        fileprivate func update(_ error: Error?) {
            let nextMessage = error?.localizedDescription
            guard message != nextMessage else { return }
            message = nextMessage
        }
    }

    typealias ServiceFactory = (TranslationModelOption) throws -> any ChatService
    typealias AdditionalPromptProvider = () -> String
    typealias StructuredTranslationProvider = () -> Bool

    static let outputTranslationToolName = "output_translation"

    static let outputTranslationTool: ChatRequestBody.Tool = .function(
        name: outputTranslationToolName,
        description: """
        Outputs translated chunks as structured segments.
        You must deliver every translation chunk through this tool as ordered {input, translated} pairs.
        """,
        parameters: [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "segments": [
                    "type": "array",
                    "description": "Ordered list of {input, translated} segments corresponding to the source text.",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "properties": [
                            "input": [
                                "type": "string",
                                "description": "The source segment text.",
                            ],
                            "translated": [
                                "type": "string",
                                "description": "The translated segment text.",
                            ],
                        ],
                        "required": ["input", "translated"],
                    ],
                ],
            ],
            "required": ["segments"],
        ],
        strict: true,
    )

    let errorState = ErrorState()

    @Published private(set) var translationPlainResult: String = ""
    @Published private(set) var translationSegmentedResult: [TranslationSegment] = []
    @Published private(set) var translationError: Error? {
        didSet {
            errorState.update(translationError)
        }
    }
    @Published private(set) var isTranslating: Bool = false
    @Published private(set) var activeModeIsStructured: Bool = false
    @Published private(set) var translationRevision: Int = 0

    /// The translation to copy.
    /// Structured mode joins translated segments; plain mode returns the plain translation text.
    var copyableResult: String {
        if activeModeIsStructured || !translationSegmentedResult.isEmpty {
            return translationSegmentedResult.map(\.translated).joined(separator: "\n")
        }
        return translationPlainResult
    }

    private let serviceFactory: ServiceFactory?
    private let additionalPromptProvider: AdditionalPromptProvider
    private let structuredTranslationProvider: StructuredTranslationProvider
    private var translationTask: Task<Void, Never>?

    init(
        serviceFactory: ServiceFactory? = nil,
        additionalPromptProvider: AdditionalPromptProvider? = nil,
        structuredTranslationProvider: StructuredTranslationProvider? = nil,
    ) {
        self.serviceFactory = serviceFactory
        self.additionalPromptProvider = additionalPromptProvider ?? Self.defaultAdditionalPrompt
        self.structuredTranslationProvider = structuredTranslationProvider ?? { readSharedStructuredTranslationEnabled() }
    }

    deinit {
        translationTask?.cancel()
    }

    func translate(
        inputText: String,
        model: TranslationModelOption,
        language: String,
        structured: Bool? = nil,
    ) {
        translationTask?.cancel()
        let requestedStructured = structured ?? structuredTranslationProvider()
        let useStructured = requestedStructured && model.supportsTools
        activeModeIsStructured = useStructured
        translationRevision += 1
        isTranslating = true
        translationError = nil
        translationPlainResult = ""
        translationSegmentedResult = []

        translationTask = Task { [weak self] in
            guard let self else { return }

            do {
                try await runTranslation(
                    inputText: inputText,
                    model: model,
                    language: language,
                    useStructured: useStructured,
                )
            } catch {
                if !Task.isCancelled {
                    translationError = Self.mappedError(for: error, model: model)
                }
            }

            // A cancelled task has already been replaced, so it must not touch the successor's handle.
            if !Task.isCancelled {
                isTranslating = false
                translationTask = nil
            }
        }
    }

    /// Awaits completion of the current translation task, primarily for deterministic testing.
    func waitForCurrentTranslation() async {
        await translationTask?.value
    }

    private func runTranslation(
        inputText: String,
        model: TranslationModelOption,
        language: String,
        useStructured: Bool,
    ) async throws {
        let service = try makeChatService(for: model)
        let request = makeRequestBody(
            inputText: inputText,
            model: model,
            language: language,
            useStructured: useStructured,
        )

        translationPlainResult = ""
        translationSegmentedResult = []

        let stream = try await service.streamingChat(body: request)
        var receivedReasoning = false

        for try await chunk in stream {
            if Task.isCancelled { return }

            switch chunk {
            case let .reasoning(value):
                if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    receivedReasoning = true
                }
            case let .text(value):
                // Structured mode displays chunks strictly from tool calls.
                guard !useStructured else { break }
                translationPlainResult += value
            case let .tool(call):
                guard useStructured,
                      call.name.lowercased() == Self.outputTranslationToolName
                else { break }
                let decoded = Self.decodeTranslationSegments(from: call.args)
                if !decoded.isEmpty {
                    translationSegmentedResult.append(contentsOf: decoded)
                }
            default:
                break
            }
        }
        if Task.isCancelled { return }

        if useStructured {
            if translationSegmentedResult.isEmpty {
                let collected = service.collectedErrors?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let message = collected.isEmpty
                    ? String(localized: "The model did not return structured translation chunks.")
                    : collected
                throw NSError(
                    domain: "Translation",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: message],
                )
            }
            return
        }

        var normalizedPlain = translationPlainResult.trimmingCharacters(in: .whitespacesAndNewlines)
        for terminator in ChatClientConstants.additionalTerminatingTokens {
            while normalizedPlain.hasSuffix(terminator) {
                normalizedPlain.removeLast(terminator.count)
            }
        }
        normalizedPlain = normalizedPlain.trimmingCharacters(in: .whitespacesAndNewlines)
        translationPlainResult = normalizedPlain

        if normalizedPlain.isEmpty, !receivedReasoning {
            let collected = service.collectedErrors?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let message = collected.isEmpty ? String(localized: "Failed to generate text.") : collected
            throw NSError(
                domain: "Translation",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: message],
            )
        }
    }

    func makeRequestBody(
        inputText: String,
        model: TranslationModelOption,
        language: String,
        useStructured: Bool,
    ) -> ChatRequestBody {
        var messages: [ChatRequestBody.Message] = []

        // Keep every instruction in one leading message: remote requests skip the system-message
        // merging sanitizer, and some chat templates accept a system message only at the start.
        var instruction: String = if useStructured {
            """
            You are a professional translator. Your task is to translate the input text into \(language).

            Preserve any Markdown formatting in the source text. The text to translate will be provided as the user message.
            """
        } else {
            """
            You are a professional translator. Your task is to translate the input text into \(language).

            Strict Rules:
            1. **Pure Output**: Output ONLY the translated result. Do not include explanations, preambles, quotes, or the original source text.
            2. **Preserve Structure & Formatting**: Preserve the line structure, empty lines, and any Markdown formatting from the source text.

            The text to translate will be provided as the user message.
            """
        }

        // Read on every request so an edit made in the app applies without relaunching the extension.
        // It goes before the tool instruction so the tool protocol stays the last instruction.
        let additional = additionalPromptProvider()
        if !additional.isEmpty {
            instruction += "\n\n" + additional
        }

        let tools: [ChatRequestBody.Tool]?
        let toolChoice: ChatRequestBody.ToolChoice?
        if useStructured {
            tools = [Self.outputTranslationTool]
            toolChoice = .function(name: Self.outputTranslationToolName)

            let toolInstruction =
                """
                IMPORTANT: Structured translation mode is enabled.
                - Do NOT output normal assistant text before or after tool calls.
                - You MUST output EVERY translation chunk strictly by calling the tool `\(Self.outputTranslationToolName)`.
                - Provide ordered `{input, translated}` pairs in `segments` corresponding to the source chunks or lines, preserving any Markdown formatting inside both fields.
                """
            instruction += "\n\n" + toolInstruction
        } else {
            tools = nil
            toolChoice = nil
        }

        let usesDeveloperRole: Bool = switch model {
        case .privateCloudCompute:
            false
        case let .cloud(cloudModel):
            cloudModel.capabilities.contains(.developerRole)
        }

        if usesDeveloperRole {
            messages.append(.developer(content: .text(instruction)))
        } else {
            messages.append(.system(content: .text(instruction)))
        }

        messages.append(.user(content: .parts([.text(inputText)])))

        let requestModelIdentifier: String = switch model {
        case .privateCloudCompute:
            PrivateCloudComputeIdentity.modelIdentifier
        case let .cloud(cloudModel):
            cloudModel.model_identifier
        }

        return ChatRequestBody(
            model: requestModelIdentifier,
            messages: messages,
            stream: true,
            tools: tools,
            toolChoice: toolChoice,
        )
    }

    static func decodeTranslationSegments(from arguments: String) -> [TranslationSegment] {
        struct SegmentPayload: Decodable {
            let input: String
            let translated: String
        }
        struct BatchPayload: Decodable {
            let segments: [SegmentPayload]
        }

        let data = Data(arguments.utf8)
        let decoder = JSONDecoder()

        if let batch = try? decoder.decode(BatchPayload.self, from: data) {
            return batch.segments.map {
                TranslationSegment(input: $0.input, translated: $0.translated)
            }
        }
        if let single = try? decoder.decode(SegmentPayload.self, from: data) {
            return [TranslationSegment(input: single.input, translated: single.translated)]
        }
        return []
    }

    static func mappedError(
        for error: Error,
        model: TranslationModelOption,
        appleIntelligenceDisabled: Bool? = nil,
        formatTime: (Date) -> String = { PrivateCloudComputePresentation.formatResetTime($0) },
    ) -> Error {
        guard model.isPrivateCloudCompute else { return error }
        guard let failure = privateCloudComputeFailure(from: error) else { return error }
        let disabled = appleIntelligenceDisabled ?? isAppleIntelligenceDisabled()
        let message = PrivateCloudComputePresentation.failureText(
            for: failure,
            appleIntelligenceDisabled: disabled,
            formatTime: formatTime,
        )
        return NSError(
            domain: "Translation.PrivateCloudCompute",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message],
        )
    }

    static func privateCloudComputeFailure(from error: Error) -> PrivateCloudComputeFailure? {
        if let error = error as? PrivateCloudComputeUnavailableError {
            return .unavailable(error.reason)
        }
        #if compiler(>=6.4)
            if #available(iOS 27.0, macCatalyst 27.0, *) {
                return PrivateCloudComputeModel.failure(from: error)
            }
        #endif
        return nil
    }

    private static func isAppleIntelligenceDisabled() -> Bool {
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            return SystemLanguageModel.default.availability == .unavailable(.appleIntelligenceNotEnabled)
        }
        return false
    }

    private func makeChatService(for model: TranslationModelOption) throws -> any ChatService {
        if let serviceFactory {
            return try serviceFactory(model)
        }

        switch model {
        case .privateCloudCompute:
            #if compiler(>=6.4)
                if #available(iOS 27.0, macCatalyst 27.0, *) {
                    return PrivateCloudComputeChatClient(configuration: .init(reasoningDepth: .deep))
                }
            #endif
            throw PrivateCloudComputeUnavailableError(reason: .operatingSystemTooOld)

        case let .cloud(cloudModel):
            let endpoint = resolveEndpointComponents(from: cloudModel.endpoint)
            let body = try resolveBodyFields(cloudModel.bodyFields)
            return makeRemoteChatService(model: cloudModel, endpoint: endpoint, body: body)
        }
    }

    private func makeRemoteChatService(
        model: CloudModel,
        endpoint: (baseURL: String?, path: String?),
        body: [String: Any],
    ) -> any ChatService {
        var dependencies = RemoteClientDependencies.live
        dependencies.requestSanitizer = EmptyRequestSanitizer()

        return switch model.response_format {
        case .chatCompletions:
            RemoteCompletionsChatClient(
                model: model.model_identifier,
                baseURL: endpoint.baseURL,
                path: endpoint.path,
                apiKey: model.token,
                additionalHeaders: model.headers,
                additionalBodyField: body,
                dependencies: dependencies,
            )
        case .responses:
            RemoteResponsesChatClient(
                model: model.model_identifier,
                baseURL: endpoint.baseURL,
                path: endpoint.path,
                apiKey: model.token,
                additionalHeaders: model.headers,
                additionalBodyField: body,
                dependencies: dependencies,
            )
        }
    }

    /// The Additional Prompt the app shares through the app group, or an empty string when none is set.
    private static func defaultAdditionalPrompt() -> String {
        guard let url = AppGroup.sharedAdditionalPromptURL,
              let data = try? Data(contentsOf: url)
        else { return "" }
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func resolveBodyFields(_ input: String) throws -> [String: Any] {
        if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
        let object = try JSONSerialization.jsonObject(with: Data(input.utf8))
        guard let dictionary = object as? [String: Any] else {
            throw URLError(.unknown)
        }
        return dictionary
    }

    private func resolveEndpointComponents(from endpoint: String) -> (baseURL: String?, path: String?) {
        guard !endpoint.isEmpty,
              let components = URLComponents(string: endpoint),
              components.host != nil
        else {
            return (endpoint.isEmpty ? nil : endpoint, endpoint.isEmpty ? nil : "/")
        }

        var baseComponents = URLComponents()
        baseComponents.scheme = components.scheme
        baseComponents.user = components.user
        baseComponents.password = components.password
        baseComponents.host = components.host
        baseComponents.port = components.port
        let baseURL = baseComponents.string

        var pathComponents = URLComponents()
        let pathValue = components.path.isEmpty ? "/" : components.path
        pathComponents.path = pathValue
        pathComponents.queryItems = components.queryItems
        pathComponents.fragment = components.fragment
        let normalizedPath = pathComponents.string ?? pathValue

        return (baseURL, normalizedPath)
    }
}
