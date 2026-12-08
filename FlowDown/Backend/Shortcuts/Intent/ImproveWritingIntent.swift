import AppIntents
import Foundation

struct ImproveWritingMoreProfessionalIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Improve Writing - Professional"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Rewrite text in a more professional tone while preserving meaning. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."),
            categoryName: LocalizedStringResource("Writing Assistance"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", requestValueDialog: "What text should be rewritten?")
    var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Rewrite the text with a professional tone") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Rewrite the text professionally using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await TextTransformIntentHelper.perform(
            model: model,
            text: text,
            directive: "Rewrite the user's text so it reads professional, confident, and concise while preserving the original meaning and language. Reply directly with the revised text only and no extra commentary.",
        )
    }
}

struct ImproveWritingMoreFriendlyIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Improve Writing - Friendly"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Rewrite text with a warmer and more approachable tone. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."),
            categoryName: LocalizedStringResource("Writing Assistance"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", requestValueDialog: "What text should be rewritten?")
    var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Rewrite the text with a friendly tone") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Rewrite the text in a friendly tone using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await TextTransformIntentHelper.perform(
            model: model,
            text: text,
            directive: "Rewrite the user's text to sound warm, friendly, and easy to understand while preserving the original meaning and language. Reply directly with the revised text only and no extra commentary.",
        )
    }
}

struct ImproveWritingMoreConciseIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Improve Writing - Concise"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Trim text to be more concise without losing the key message. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning."),
            categoryName: LocalizedStringResource("Writing Assistance"),
        )
    }

    @Parameter(
        title: "Model",
        description: "Optional model override. Shortcuts time out after about 30 seconds, so choose a fast model without heavy reasoning.",
        default: nil,
    )
    var model: ShortcutsEntities.ModelEntity?

    @Parameter(title: "Content", requestValueDialog: "What text should be rewritten?")
    var text: String

    static var parameterSummary: some ParameterSummary {
        When(\.$model, .hasAnyValue) {
            Summary("Make the text more concise") {
                \.$model
                \.$text
            }
        } otherwise: {
            Summary("Make the text concise using the default model") {
                \.$model
                \.$text
            }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await TextTransformIntentHelper.perform(
            model: model,
            text: text,
            directive: "Rewrite the user's text to be more concise and direct while keeping all essential details and the original language. Reply directly with the revised text only and no extra commentary.",
        )
    }
}
