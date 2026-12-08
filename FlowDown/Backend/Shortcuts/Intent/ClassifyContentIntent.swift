import AppIntents
import ChatClientKit
import Foundation

struct ClassifyContentIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Classify Content"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Use the model to classify content into one of the provided candidates. If the model cannot decide, the first candidate is returned. Shortcuts time out after about 30 seconds, so choose a fast model that supports tool calling."),
            categoryName: LocalizedStringResource("Classification"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", requestValueDialog: "What content should be classified?")
    var content: String

    @Parameter(title: "Candidate A", default: "")
    var candidateA: String

    @Parameter(title: "Candidate B", default: "")
    var candidateB: String

    @Parameter(title: "Candidate C", default: "")
    var candidateC: String

    @Parameter(title: "Candidate D", default: "")
    var candidateD: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Use the selected model to classify your \(\.$content)") {
                \.$model
                \.$candidateA
                \.$candidateB
                \.$candidateC
                \.$candidateD
            }
        } otherwise: {
            Summary("Use the default model to classify your \(\.$content)") {
                \.$model
                \.$candidateA
                \.$candidateB
                \.$candidateC
                \.$candidateD
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty else {
            throw ShortcutError.emptyMessage
        }

        let resolvedCandidates = try CandidateInputResolver.resolveCandidates(
            manualCandidates: [candidateA, candidateB, candidateC, candidateD],
        )

        let request = try ClassificationPromptBuilder.make(
            content: trimmedContent,
            candidates: resolvedCandidates,
            includeImageInstruction: false,
        )

        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: request.userMessage,
            image: nil,
            audio: nil,
            options: .init(
                allowsImages: false,
                forcedTool: request.tool,
                systemPromptMode: .isolated(request.systemPrompt),
            ),
        )

        let resolved = request.resolveCandidate(from: response)
        let dialog = IntentDialog(.init(stringLiteral: resolved))
        return .result(value: resolved, dialog: dialog)
    }
}

@available(iOS 18.0, macCatalyst 18.0, *)
struct ClassifyContentWithImageIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Classify Image"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Use the model to classify an image into one of the provided candidates. If the model cannot decide, the first candidate is returned. Shortcuts time out after about 30 seconds, so choose a fast vision model that supports tool calling."),
            categoryName: LocalizedStringResource("Classification"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(
        title: "Image",
        supportedContentTypes: [.image],
        requestValueDialog: "Select an image to accompany the request."
    )
    var image: IntentFile

    @Parameter(title: "Candidate A", default: "")
    var candidateA: String

    @Parameter(title: "Candidate B", default: "")
    var candidateB: String

    @Parameter(title: "Candidate C", default: "")
    var candidateC: String

    @Parameter(title: "Candidate D", default: "")
    var candidateD: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Use the selected model to classify the image") {
                \.$model
                \.$image
                \.$candidateA
                \.$candidateB
                \.$candidateC
                \.$candidateD
            }
        } otherwise: {
            Summary("Use the default model to classify the image") {
                \.$model
                \.$image
                \.$candidateA
                \.$candidateB
                \.$candidateC
                \.$candidateD
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let resolvedCandidates = try CandidateInputResolver.resolveCandidates(
            manualCandidates: [candidateA, candidateB, candidateC, candidateD],
        )

        let request = try ClassificationPromptBuilder.make(
            content: nil,
            candidates: resolvedCandidates,
            includeImageInstruction: true,
        )

        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: request.userMessage,
            image: image,
            audio: nil,
            options: .init(
                allowsImages: true,
                forcedTool: request.tool,
                systemPromptMode: .isolated(request.systemPrompt),
            ),
        )

        let resolved = request.resolveCandidate(from: response)
        let dialog = IntentDialog(.init(stringLiteral: resolved))
        return .result(value: resolved, dialog: dialog)
    }
}

struct ClassifyWithListIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Classify with Candidate List"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Classify text or an image into one of the labels from a list. If the model cannot decide, the first candidate is returned. Shortcuts time out after about 30 seconds, so choose a fast model that supports tool calling."),
            categoryName: LocalizedStringResource("Classification"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", default: nil, requestValueDialog: "What content should be classified?")
    var content: String?

    @Parameter(title: "Image", default: nil)
    var image: IntentFile?

    @Parameter(title: "Candidates", requestValueDialog: "Provide the candidate labels to choose from.")
    var candidates: [String]

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Classify with the selected model using \(\.$candidates)") {
                \.$model
                \.$content
                \.$image
                \.$candidates
            }
        } otherwise: {
            Summary("Classify with the default model using \(\.$candidates)") {
                \.$model
                \.$content
                \.$image
                \.$candidates
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmedContent = content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedContent.isEmpty || image != nil else {
            throw ShortcutError.emptyMessage
        }

        let resolvedCandidates = try CandidateInputResolver.resolveCandidates(
            manualCandidates: candidates,
        )

        let request = try ClassificationPromptBuilder.make(
            content: trimmedContent.isEmpty ? nil : trimmedContent,
            candidates: resolvedCandidates,
            includeImageInstruction: image != nil,
        )

        let response = try await InferenceIntentHandler.execute(
            model: model,
            message: request.userMessage,
            image: image,
            audio: nil,
            options: .init(
                allowsImages: image != nil,
                forcedTool: request.tool,
                systemPromptMode: .isolated(request.systemPrompt),
            ),
        )

        let resolved = request.resolveCandidate(from: response)
        let dialog = IntentDialog(.init(stringLiteral: resolved))
        return .result(value: resolved, dialog: dialog)
    }
}

private enum ClassificationToolCall {
    static let name = "submit_classification"

    static func definition(candidates: [String]) -> ChatRequestBody.Tool {
        .function(
            name: name,
            description: "Report the candidate label that best matches the provided content.",
            parameters: [
                "type": "object",
                "properties": [
                    "label": [
                        "type": "string",
                        "enum": .array(candidates.map { .string($0) }),
                        "description": "The chosen candidate, exactly as listed.",
                    ],
                ],
                "required": ["label"],
                "additionalProperties": false,
            ],
            strict: true,
        )
    }

    struct Arguments: Decodable {
        let label: String?
    }
}

private enum ClassificationPromptBuilder {
    struct Request {
        let systemPrompt: String
        let userMessage: String
        let tool: ChatRequestBody.Tool
        let sanitizedCandidates: [String]
        let primaryCandidate: String

        /// `arguments` is the raw JSON of the forced tool call.
        func resolveCandidate(from arguments: String) -> String {
            guard let data = arguments.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(ClassificationToolCall.Arguments.self, from: data),
                  let label = decoded.label?.trimmingCharacters(in: .whitespacesAndNewlines)
            else {
                return primaryCandidate
            }

            return sanitizedCandidates.first {
                $0.compare(label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            } ?? primaryCandidate
        }
    }

    static func make(
        content: String?,
        candidates: [String],
        includeImageInstruction: Bool,
    ) throws -> Request {
        let trimmedContent = content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard let primaryCandidate = candidates.first else {
            throw ShortcutError.invalidCandidates
        }

        var systemSegments = [
            "You are a fast, direct classification assistant. Choose the single best matching candidate label and report it immediately by calling \(ClassificationToolCall.name) without extra explanation or overthinking.",
        ]

        if includeImageInstruction {
            systemSegments.append(
                "An image is provided with this request. Consider the visual details when selecting the candidate.",
            )
        }

        systemSegments.append("Candidates:\n" + candidates.map { "- \($0)" }.joined(separator: "\n"))
        systemSegments.append("If you are unsure, choose \(primaryCandidate).")

        let userMessage = trimmedContent.isEmpty
            ? "Classify the provided image."
            : trimmedContent

        return Request(
            systemPrompt: systemSegments.joined(separator: "\n\n"),
            userMessage: userMessage,
            tool: ClassificationToolCall.definition(candidates: candidates),
            sanitizedCandidates: candidates,
            primaryCandidate: primaryCandidate,
        )
    }
}

private enum CandidateInputResolver {
    static func resolveCandidates(
        manualCandidates: [String],
    ) throws -> [String] {
        var ordered: [String] = []
        var seen: Set<String> = []

        func append(_ candidate: String) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalized = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard seen.insert(normalized).inserted else { return }
            ordered.append(trimmed)
        }

        manualCandidates.forEach(append)

        guard !ordered.isEmpty else {
            throw ShortcutError.invalidCandidates
        }

        return ordered
    }
}
