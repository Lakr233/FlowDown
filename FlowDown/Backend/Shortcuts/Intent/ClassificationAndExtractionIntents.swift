import AppIntents
import ChatClientKit
import Foundation

struct ClassifyContentIntent: AppIntent {
    static let title: LocalizedStringResource = "Classify Content"
    static let description = IntentDescription(LocalizedStringResource("Use the model to classify content into one of the provided candidates. If the model cannot decide, the first candidate is returned. Shortcuts time out after about 30 seconds, so choose a fast model that supports tool calling."), categoryName: LocalizedStringResource("Classification"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", requestValueDialog: "What content should be classified?") var content: String
    @Parameter(title: "Candidate A", default: "") var candidateA: String
    @Parameter(title: "Candidate B", default: "") var candidateB: String
    @Parameter(title: "Candidate C", default: "") var candidateC: String
    @Parameter(title: "Candidate D", default: "") var candidateD: String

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
        try await performClassification(model: model, content: content, image: nil, candidates: [candidateA, candidateB, candidateC, candidateD])
    }
}

@available(iOS 18.0, macCatalyst 18.0, *)
struct ClassifyContentWithImageIntent: AppIntent {
    static let title: LocalizedStringResource = "Classify Image"
    static let description = IntentDescription(LocalizedStringResource("Use the model to classify an image into one of the provided candidates. If the model cannot decide, the first candidate is returned. Shortcuts time out after about 30 seconds, so choose a fast vision model that supports tool calling."), categoryName: LocalizedStringResource("Classification"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Image", supportedContentTypes: [.image], requestValueDialog: "Select an image to accompany the request.") var image: IntentFile
    @Parameter(title: "Candidate A", default: "") var candidateA: String
    @Parameter(title: "Candidate B", default: "") var candidateB: String
    @Parameter(title: "Candidate C", default: "") var candidateC: String
    @Parameter(title: "Candidate D", default: "") var candidateD: String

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
        try await performClassification(model: model, content: nil, image: image, candidates: [candidateA, candidateB, candidateC, candidateD])
    }
}

struct ClassifyWithListIntent: AppIntent {
    static let title: LocalizedStringResource = "Classify with Candidate List"
    static let description = IntentDescription(LocalizedStringResource("Classify text or an image into one of the labels from a list. If the model cannot decide, the first candidate is returned. Shortcuts time out after about 30 seconds, so choose a fast model that supports tool calling."), categoryName: LocalizedStringResource("Classification"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", default: nil, requestValueDialog: "What content should be classified?") var content: String?
    @Parameter(title: "Image", default: nil) var image: IntentFile?
    @Parameter(title: "Candidates", requestValueDialog: "Provide the candidate labels to choose from.") var candidates: [String]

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
        try await performClassification(model: model, content: content, image: image, candidates: candidates)
    }
}

struct ExtractStructuredInfoIntent: AppIntent {
    static let title: LocalizedStringResource = "Extract Structured Info"
    static let description = IntentDescription(LocalizedStringResource("Extract requested fields from text or an image as JSON using a model that supports tool calling. Shortcuts time out after about 30 seconds, so choose a fast, direct model."), categoryName: LocalizedStringResource("Utilities"))

    @Parameter(title: "Model", description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model that supports tool calling.", default: nil) var model: ShortcutsEntities.ModelEntity?
    @Parameter(title: "Content", default: nil, requestValueDialog: "What content should information be extracted from?") var content: String?
    @Parameter(title: "Image", default: nil) var image: IntentFile?
    @Parameter(title: "Fields", requestValueDialog: "Which fields should be extracted?") var fields: [String]
    @Parameter(title: "Notes", description: "Optional extra instructions such as formatting rules or units.", default: nil) var notes: String?

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Extract \(\.$fields) with the selected model") {
                \.$model
                \.$content
                \.$image
                \.$fields
                \.$notes
            }
        } otherwise: {
            Summary("Extract \(\.$fields) with the default model") {
                \.$model
                \.$content
                \.$image
                \.$fields
                \.$notes
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmedContent = content?.nilIfEmpty
        guard trimmedContent != nil || image != nil else { throw ShortcutError.emptyMessage }

        let resolvedFields = try ShortcutUtilities.uniqueNonEmpty(fields, orThrow: .invalidFields)
        let toolName = "extract_structured_info"
        let properties = Dictionary(uniqueKeysWithValues: resolvedFields.map {
            ($0, AnyCodingValue.object(["type": .string("string"), "description": .string("Extracted value for \($0), or an empty string if not present.")]))
        })
        let tool = ChatRequestBody.Tool.function(
            name: toolName,
            description: "Submit the extracted structured values for the requested fields.",
            parameters: ["type": "object", "properties": .object(properties), "required": .array(resolvedFields.map { .string($0) }), "additionalProperties": false],
            strict: true,
        )

        var systemSegments = [
            "You are a fast, precise structured information extraction assistant. Extract the requested fields from the provided input and submit them immediately by calling \(toolName). Do not add commentary or overthink.",
            "If a requested field is missing from the input, set its value to an empty string.",
        ]
        if image != nil { systemSegments.append("An image is provided with this request. Read visible text and details from the image.") }
        systemSegments.append("Requested fields:\n" + resolvedFields.map { "- \($0)" }.joined(separator: "\n"))
        if let trimmedNotes = notes?.nilIfEmpty { systemSegments.append("Additional instructions:\n\(trimmedNotes)") }

        let rawArguments = try await InferenceIntentHandler.execute(
            model: model,
            message: trimmedContent ?? "Extract the requested fields from the provided image.",
            image: image,
            audio: nil,
            options: .init(allowsImages: image != nil, forcedTool: tool, systemPromptMode: .isolated(systemSegments.joined(separator: "\n\n"))),
        )
        let normalizedJSON = try normalizeStructuredJSON(from: rawArguments, fields: resolvedFields)
        return .result(value: normalizedJSON, dialog: .verbatim(normalizedJSON))
    }
}

private struct ClassificationArguments: Decodable { let label: String? }

private func performClassification(
    model: ShortcutsEntities.ModelEntity?,
    content: String?,
    image: IntentFile?,
    candidates: [String],
) async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
    let trimmedContent = content?.nilIfEmpty
    guard trimmedContent != nil || image != nil else { throw ShortcutError.emptyMessage }

    let resolvedCandidates = try ShortcutUtilities.uniqueNonEmpty(candidates, orThrow: .invalidCandidates)
    let primaryCandidate = resolvedCandidates[0]
    let toolName = "submit_classification"
    let tool = ChatRequestBody.Tool.function(
        name: toolName,
        description: "Report the candidate label that best matches the provided content.",
        parameters: [
            "type": "object",
            "properties": ["label": ["type": "string", "enum": .array(resolvedCandidates.map { .string($0) }), "description": "The chosen candidate, exactly as listed."]],
            "required": ["label"],
            "additionalProperties": false,
        ],
        strict: true,
    )

    var systemSegments = ["You are a fast, direct classification assistant. Choose the single best matching candidate label and report it immediately by calling \(toolName) without extra explanation or overthinking."]
    if image != nil { systemSegments.append("An image is provided with this request. Consider the visual details when selecting the candidate.") }
    systemSegments.append("Candidates:\n" + resolvedCandidates.map { "- \($0)" }.joined(separator: "\n"))
    systemSegments.append("If you are unsure, choose \(primaryCandidate).")

    let rawArguments = try await InferenceIntentHandler.execute(
        model: model,
        message: trimmedContent ?? "Classify the provided image.",
        image: image,
        audio: nil,
        options: .init(allowsImages: image != nil, forcedTool: tool, systemPromptMode: .isolated(systemSegments.joined(separator: "\n\n"))),
    )

    let resolved: String = if let data = rawArguments.data(using: .utf8),
                              let label = (try? JSONDecoder().decode(ClassificationArguments.self, from: data))?.label?.nilIfEmpty
    {
        resolvedCandidates.first { $0.compare(label, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame } ?? primaryCandidate
    } else {
        primaryCandidate
    }
    return .result(value: resolved, dialog: .verbatim(resolved))
}

private func normalizeStructuredJSON(from rawArguments: String, fields: [String]) throws -> String {
    guard let data = rawArguments.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw ShortcutError.emptyResponse }

    var normalized: [String: Any] = [:]
    for field in fields {
        let exact = object[field].flatMap { $0 is NSNull ? nil : $0 }
        let matched = exact ?? object.keys
            .first { $0.compare(field, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            .flatMap { object[$0] }
            .flatMap { $0 is NSNull ? nil : $0 }
        normalized[field] = matched ?? ""
    }

    guard let encoded = try? JSONSerialization.data(withJSONObject: normalized, options: [.sortedKeys, .withoutEscapingSlashes]),
          let jsonString = String(data: encoded, encoding: .utf8)
    else { throw ShortcutError.emptyResponse }
    return jsonString
}
