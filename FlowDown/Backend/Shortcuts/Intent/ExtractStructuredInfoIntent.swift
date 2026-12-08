import AppIntents
import ChatClientKit
import Foundation

struct ExtractStructuredInfoIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Extract Structured Info"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Extract requested fields from text or an image as JSON using a model that supports tool calling. Shortcuts time out after about 30 seconds, so choose a fast, direct model."),
            categoryName: LocalizedStringResource("Utilities"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model that supports tool calling.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", default: nil, requestValueDialog: "What content should information be extracted from?")
    var content: String?

    @Parameter(title: "Image", default: nil)
    var image: IntentFile?

    @Parameter(title: "Fields", requestValueDialog: "Which fields should be extracted?")
    var fields: [String]

    @Parameter(
        title: "Notes",
        description: "Optional extra instructions such as formatting rules or units.",
        default: nil,
    )
    var notes: String?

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
        let trimmedContent = content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedContent.isEmpty || image != nil else {
            throw ShortcutError.emptyMessage
        }

        let resolvedFields = try StructuredExtractionBuilder.resolveFields(fields)
        let request = StructuredExtractionBuilder.make(
            content: trimmedContent.isEmpty ? nil : trimmedContent,
            fields: resolvedFields,
            notes: notes,
            includeImageInstruction: image != nil,
        )

        let rawArguments = try await InferenceIntentHandler.execute(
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

        let normalizedJSON = try StructuredExtractionBuilder.normalizeJSON(
            from: rawArguments,
            fields: resolvedFields,
        )

        let dialog = IntentDialog(.init(stringLiteral: normalizedJSON))
        return .result(value: normalizedJSON, dialog: dialog)
    }
}

enum StructuredExtractionBuilder {
    static let toolName = "extract_structured_info"

    struct Request {
        let systemPrompt: String
        let userMessage: String
        let tool: ChatRequestBody.Tool
    }

    static func resolveFields(_ rawFields: [String]) throws -> [String] {
        var ordered: [String] = []
        var seen: Set<String> = []

        for field in rawFields {
            let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard seen.insert(normalized).inserted else { continue }
            ordered.append(trimmed)
        }

        guard !ordered.isEmpty else {
            throw ShortcutError.invalidFields
        }
        return ordered
    }

    static func toolDefinition(fields: [String]) -> ChatRequestBody.Tool {
        var properties: [String: AnyCodingValue] = [:]
        for field in fields {
            properties[field] = .object([
                "type": .string("string"),
                "description": .string("Extracted value for \(field), or an empty string if not present."),
            ])
        }

        return .function(
            name: toolName,
            description: "Submit the extracted structured values for the requested fields.",
            parameters: [
                "type": "object",
                "properties": .object(properties),
                "required": .array(fields.map { .string($0) }),
                "additionalProperties": false,
            ],
            strict: true,
        )
    }

    static func make(
        content: String?,
        fields: [String],
        notes: String?,
        includeImageInstruction: Bool,
    ) -> Request {
        var systemSegments = [
            "You are a fast, precise structured information extraction assistant. Extract the requested fields from the provided input and submit them immediately by calling \(toolName). Do not add commentary or overthink.",
            "If a requested field is missing from the input, set its value to an empty string.",
        ]

        if includeImageInstruction {
            systemSegments.append("An image is provided with this request. Read visible text and details from the image.")
        }

        systemSegments.append("Requested fields:\n" + fields.map { "- \($0)" }.joined(separator: "\n"))

        if let trimmedNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedNotes.isEmpty {
            systemSegments.append("Additional instructions:\n\(trimmedNotes)")
        }

        let userMessage = content?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "Extract the requested fields from the provided image."

        return Request(
            systemPrompt: systemSegments.joined(separator: "\n\n"),
            userMessage: userMessage,
            tool: toolDefinition(fields: fields),
        )
    }

    static func normalizeJSON(from rawArguments: String, fields: [String]) throws -> String {
        guard let data = rawArguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw ShortcutError.emptyResponse
        }

        var normalized: [String: Any] = [:]
        for field in fields {
            if let exact = object[field], !(exact is NSNull) {
                normalized[field] = exact
            } else if let matchedKey = object.keys.first(where: {
                $0.compare(field, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }), let matchedValue = object[matchedKey], !(matchedValue is NSNull) {
                normalized[field] = matchedValue
            } else {
                normalized[field] = ""
            }
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: normalized,
            options: [.sortedKeys, .withoutEscapingSlashes],
        ),
            let jsonString = String(data: encoded, encoding: .utf8)
        else {
            throw ShortcutError.emptyResponse
        }
        return jsonString
    }
}
