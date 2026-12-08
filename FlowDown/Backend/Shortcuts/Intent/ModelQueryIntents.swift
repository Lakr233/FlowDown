import AppIntents
import Foundation

struct ListModelsIntent: AppIntent {
    static var title: LocalizedStringResource {
        "List Models"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Return available models in FlowDown, optionally filtered by source."),
            categoryName: LocalizedStringResource("Models"),
        )
    }

    @Parameter(title: "Source", default: .all)
    var source: ModelSourceFilter

    static var parameterSummary: some ParameterSummary {
        Summary("List \(\.$source) models")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[ShortcutsEntities.ModelEntity]> & ProvidesDialog {
        try ShortcutEnvironmentGuard.ensureBootstrapped()

        let models = await ShortcutsModelCatalog.availableModels(source: source)
        if models.isEmpty {
            let emptyDialog = String(localized: "No models available.")
            return .result(value: [], dialog: IntentDialog(.init(stringLiteral: emptyDialog)))
        }

        let summaryFormat = String(localized: "Found %d model(s).")
        let dialogMessage = String(format: summaryFormat, models.count)
        return .result(value: models, dialog: IntentDialog(.init(stringLiteral: dialogMessage)))
    }
}

struct GetDefaultModelIntent: AppIntent {
    static var title: LocalizedStringResource {
        "Get Default Model"
    }

    static var description: IntentDescription {
        IntentDescription(
            LocalizedStringResource("Return the current default conversation model in FlowDown."),
            categoryName: LocalizedStringResource("Models"),
        )
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Get the default conversation model")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<ShortcutsEntities.ModelEntity> & ProvidesDialog {
        let entity = try await ShortcutsModelCatalog.defaultModelEntity()
        let dialog = IntentDialog(.init(stringLiteral: entity.displayName))
        return .result(value: entity, dialog: dialog)
    }
}
