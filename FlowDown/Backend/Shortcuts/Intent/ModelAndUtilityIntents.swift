import AppIntents
import Foundation

struct ListModelsIntent: AppIntent {
    static let title: LocalizedStringResource = "List Models"
    static let description = IntentDescription(LocalizedStringResource("Return available models in FlowDown, optionally filtered by source."), categoryName: LocalizedStringResource("Models"))

    @Parameter(title: "Source", default: .all) var source: ModelSourceFilter

    static var parameterSummary: some ParameterSummary { Summary("List \(\.$source) models") }

    func perform() async throws -> some IntentResult & ReturnsValue<[ShortcutsEntities.ModelEntity]> & ProvidesDialog {
        try await ShortcutEnvironmentGuard.modelsLoaded()
        let models = await ShortcutsModelCatalog.availableModels(source: source)
        if models.isEmpty { return .result(value: [], dialog: .verbatim(String(localized: "No models available."))) }
        return .result(value: models, dialog: .verbatim(String(format: String(localized: "Found %d model(s)."), models.count)))
    }
}

struct GetDefaultModelIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Default Model"
    static let description = IntentDescription(LocalizedStringResource("Return the current default conversation model in FlowDown."), categoryName: LocalizedStringResource("Models"))

    static var parameterSummary: some ParameterSummary { Summary("Get the default conversation model") }

    static func dialogText(for entity: ShortcutsEntities.ModelEntity) -> String {
        if entity.source == .subscription, let providerLabel = entity.providerLabel?.nilIfEmpty {
            return "\(entity.displayName) (\(providerLabel))"
        }
        return entity.displayName
    }

    func perform() async throws -> some IntentResult & ReturnsValue<ShortcutsEntities.ModelEntity> & ProvidesDialog {
        try await ShortcutEnvironmentGuard.modelsLoaded()
        let entity = try await ShortcutsModelCatalog.defaultModelEntity()
        return .result(value: entity, dialog: .verbatim(Self.dialogText(for: entity)))
    }
}

struct SetConversationModelIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Conversation Model"
    static let description = IntentDescription(LocalizedStringResource("Choose the default model for new conversations."), categoryName: LocalizedStringResource("Models"))

    @Parameter(title: "Model", requestValueDialog: "Which model should be the default?") var model: ShortcutsEntities.ModelEntity

    static var parameterSummary: some ParameterSummary { Summary("Set the default conversation model to \(\.$model)") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await ShortcutEnvironmentGuard.modelsLoaded()
        let requestedID = model.id
        let displayName = try await MainActor.run { () throws -> String in
            let canonicalID = try ShortcutsModelCatalog.validateSelectableModelIdentifier(requestedID)
            ModelManager.ModelIdentifier.defaultModelForConversation = canonicalID
            if let entity = ShortcutsModelCatalog.entity(forIdentifier: canonicalID), entity.source == .subscription {
                if let providerLabel = entity.providerLabel?.nilIfEmpty {
                    return "\(entity.displayName) (\(providerLabel))"
                }
                return entity.displayName
            }
            return ModelManager.shared.modelName(identifier: canonicalID)
        }
        let message = String(localized: "Default conversation model set to \(displayName).")
        return .result(value: message, dialog: .verbatim(message))
    }
}

struct GenerateNewConversationLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Create Conversation Link"
    static let description = IntentDescription(LocalizedStringResource("Create a deep link that starts a new conversation in the app."), categoryName: LocalizedStringResource("Utilities"))

    @Parameter(title: "Initial Message", default: "", requestValueDialog: "What message should we pre-fill?") var message: String

    static var parameterSummary: some ParameterSummary {
        Summary("Create a link to present \(\.$message) in app") { \.$message }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let link = try ShortcutUtilities.newConversationURL(initialMessage: message.nilIfEmpty).absoluteString
        let dialog = String(localized: "Use the Open URL action with \(link) to launch the app and start a conversation")
        return .result(value: link, dialog: .verbatim(dialog))
    }
}

struct OpenAppIntent: AppIntent {
    static let title: LocalizedStringResource = "Open FlowDown"
    static let description = IntentDescription(LocalizedStringResource("Launch FlowDown without performing any additional actions."), categoryName: LocalizedStringResource("Utilities"))
    static let openAppWhenRun = true

    static var parameterSummary: some ParameterSummary { Summary("Open FlowDown") }

    func perform() async throws -> some IntentResult { .result() }
}
