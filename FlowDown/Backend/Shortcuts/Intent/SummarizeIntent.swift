import AppIntents
import Foundation

struct SummarizeTextIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Summarize Text"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Summarize content into a short paragraph. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."),
            categoryName: LocalizedStringResource("Writing Assistance"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", requestValueDialog: "What text should be summarized?")
    var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Summarize the provided text") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Summarize the provided text with the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await TextTransformIntentHelper.perform(
            model: model,
            text: text,
            directive: "Summarize the user's text into a single concise paragraph that captures the main ideas. Respond directly in the same language as the input, with the summary only and no extra commentary.",
        )
    }
}

struct SummarizeTextUsingListIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Summarize Text as List"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Summarize content into a list of key points. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."),
            categoryName: LocalizedStringResource("Writing Assistance"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", requestValueDialog: "What text should be summarized?")
    var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("List the key points from the text") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("List the key points using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await TextTransformIntentHelper.perform(
            model: model,
            text: text,
            directive: "Summarize the user's text into a concise list of short bullet points highlighting the essential facts. Respond directly in the same language as the input, with the bullet list only and no extra commentary.",
        )
    }
}
