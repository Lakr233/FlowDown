import AppIntents
import Foundation

struct SetConversationModelIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Set Conversation Model"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Choose the default model for new conversations."),
            categoryName: LocalizedStringResource("Models"),
        )
    }

    @Parameter(title: "Model", requestValueDialog: "Which model should be the default?")
    var model: ShortcutsEntities.ModelEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Set the default conversation model to \(\.$model)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let modelID = model.id

        let displayName = try await MainActor.run { () -> String in
            guard ShortcutsModelCatalog.isModelAvailable(modelID) else {
                throw ShortcutError.modelUnavailable
            }
            ModelManager.ModelIdentifier.defaultModelForConversation = modelID
            return ModelManager.shared.modelName(identifier: modelID)
        }

        let message = String(localized: "Default conversation model set to \(displayName).")
        let dialog = IntentDialog(.init(stringLiteral: message))
        return .result(value: message, dialog: dialog)
    }
}
