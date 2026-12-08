import AppIntents
import ChatClientKit
import Foundation
import Storage

enum ModelSourceFilter: String, AppEnum, CaseIterable {
    case all
    case local
    case cloud
    case appleIntelligence

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: LocalizedStringResource("Model Source"))
    }

    static var caseDisplayRepresentations: [ModelSourceFilter: DisplayRepresentation] {
        [
            .all: DisplayRepresentation(title: LocalizedStringResource("All")),
            .local: DisplayRepresentation(title: LocalizedStringResource("Local")),
            .cloud: DisplayRepresentation(title: LocalizedStringResource("Cloud")),
            .appleIntelligence: DisplayRepresentation(title: LocalizedStringResource("Apple Intelligence")),
        ]
    }
}

enum ShortcutsEntities {
    struct ConversationEntity: AppEntity, Identifiable {
        static var typeDisplayRepresentation: TypeDisplayRepresentation {
            .init(name: LocalizedStringResource("Conversation"))
        }

        static var defaultQuery: ConversationQuery {
            .init()
        }

        let id: Conversation.ID
        let title: String

        var displayRepresentation: DisplayRepresentation {
            let sanitizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let titleValue = sanitizedTitle.isEmpty ? String(localized: "Untitled") : sanitizedTitle
            return DisplayRepresentation(
                title: LocalizedStringResource(stringLiteral: titleValue),
                subtitle: LocalizedStringResource(stringLiteral: id),
            )
        }

        init(id: Conversation.ID, title: String) {
            self.id = id
            self.title = title
        }

        init(conversation: Conversation) {
            self.init(id: conversation.id, title: conversation.title)
        }

        func matches(_ term: String) -> Bool {
            let lowercasedTerm = term.lowercased()
            if title.lowercased().contains(lowercasedTerm) { return true }
            if id.lowercased().contains(lowercasedTerm) { return true }
            return false
        }
    }

    struct ConversationQuery: EntityStringQuery {
        static var findIntentDescription: IntentDescription? {
            IntentDescription(
                LocalizedStringResource("Browse and select any FlowDown conversation."),
                categoryName: LocalizedStringResource("Conversations"),
            )
        }

        func entities(for identifiers: [ConversationEntity.ID]) async throws -> [ConversationEntity] {
            let available = await loadEntities()
            let identifierSet = Set(identifiers)
            return available.filter { identifierSet.contains($0.id) }
        }

        func suggestedEntities() async throws -> [ConversationEntity] {
            let available = await loadEntities()
            return Array(available.prefix(10))
        }

        func entities(matching string: String) async throws -> [ConversationEntity] {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return try await allEntities() }

            return await loadEntities().filter { entity in
                entity.matches(trimmed)
            }
        }

        func allEntities() async throws -> [ConversationEntity] {
            await loadEntities()
        }

        private func loadEntities() async -> [ConversationEntity] {
            guard AppEnvironment.isBootstrapped else { return [] }
            return await MainActor.run {
                sdb.conversationList().map { conv in
                    ConversationEntity(
                        id: conv.id,
                        title: conv.title,
                    )
                }
            }
        }
    }

    struct ModelEntity: AppEntity, Identifiable, Equatable {
        static var typeDisplayRepresentation: TypeDisplayRepresentation {
            .init(name: LocalizedStringResource("Model"))
        }

        static var defaultQuery: ShortcutsEntities.ModelQuery {
            .init()
        }

        enum Source: String, Hashable {
            case local
            case cloud
            case apple

            var localizedDescription: LocalizedStringResource {
                switch self {
                case .local:
                    LocalizedStringResource("Local")
                case .cloud:
                    LocalizedStringResource("Cloud")
                case .apple:
                    LocalizedStringResource("Apple Intelligence")
                }
            }
        }

        let id: ModelManager.ModelIdentifier
        let displayName: String
        let source: Source
        let searchKeywords: [String]

        var displayRepresentation: DisplayRepresentation {
            DisplayRepresentation(
                title: LocalizedStringResource(stringLiteral: displayName),
                subtitle: source.localizedDescription,
            )
        }

        init(
            id: ModelManager.ModelIdentifier,
            displayName: String,
            source: Source,
            searchKeywords: [String] = [],
        ) {
            self.id = id
            self.displayName = displayName
            self.source = source
            self.searchKeywords = searchKeywords
        }

        func matches(_ term: String) -> Bool {
            let lowercasedTerm = term.lowercased()
            if displayName.lowercased().contains(lowercasedTerm) { return true }
            if id.lowercased().contains(lowercasedTerm) { return true }
            if searchKeywords.contains(where: { $0.contains(lowercasedTerm) }) { return true }
            return false
        }
    }

    struct ModelQuery: EntityStringQuery, EnumerableEntityQuery {
        static var findIntentDescription: IntentDescription? {
            IntentDescription(
                LocalizedStringResource("Choose from the models available in FlowDown. Shortcuts time out after about 30 seconds, so pick a fast model without heavy reasoning."),
                categoryName: LocalizedStringResource("Models"),
            )
        }

        func entities(for identifiers: [ModelEntity.ID]) async throws -> [ModelEntity] {
            let available = await loadEntities()
            let identifierSet = Set(identifiers)
            return available.filter { identifierSet.contains($0.id) }
        }

        func suggestedEntities() async throws -> [ModelEntity] {
            await loadEntities()
        }

        func entities(matching string: String) async throws -> [ModelEntity] {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return try await allEntities() }

            return await loadEntities().filter { entity in
                entity.matches(trimmed)
            }
        }

        func allEntities() async throws -> [ModelEntity] {
            await loadEntities()
        }

        private func loadEntities() async -> [ModelEntity] {
            await ShortcutsModelCatalog.availableModels()
        }
    }

    struct ChatTemplateEntity: AppEntity, Identifiable, Equatable {
        static var typeDisplayRepresentation: TypeDisplayRepresentation {
            .init(name: LocalizedStringResource("Chat Template"))
        }

        static var defaultQuery: ChatTemplateQuery {
            .init()
        }

        let id: ChatTemplate.ID
        let name: String
        let promptPreview: String

        var displayRepresentation: DisplayRepresentation {
            let sanitizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let titleValue = sanitizedName.isEmpty ? String(localized: "Template") : sanitizedName
            let subtitleValue = promptPreview
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""

            if subtitleValue.isEmpty {
                return DisplayRepresentation(
                    title: LocalizedStringResource(stringLiteral: titleValue),
                )
            }
            return DisplayRepresentation(
                title: LocalizedStringResource(stringLiteral: titleValue),
                subtitle: LocalizedStringResource(stringLiteral: String(subtitleValue.prefix(80))),
            )
        }

        init(id: ChatTemplate.ID, name: String, promptPreview: String = "") {
            self.id = id
            self.name = name
            self.promptPreview = promptPreview
        }

        init(template: ChatTemplate) {
            self.init(
                id: template.id,
                name: template.name,
                promptPreview: template.prompt,
            )
        }

        func matches(_ term: String) -> Bool {
            let lowercasedTerm = term.lowercased()
            if name.lowercased().contains(lowercasedTerm) { return true }
            if promptPreview.lowercased().contains(lowercasedTerm) { return true }
            if id.uuidString.lowercased().contains(lowercasedTerm) { return true }
            return false
        }
    }

    struct ChatTemplateQuery: EntityStringQuery, EnumerableEntityQuery {
        static var findIntentDescription: IntentDescription? {
            IntentDescription(
                LocalizedStringResource("Browse and select a saved chat template in FlowDown."),
                categoryName: LocalizedStringResource("Conversations"),
            )
        }

        func entities(for identifiers: [ChatTemplateEntity.ID]) async throws -> [ChatTemplateEntity] {
            let available = await loadEntities()
            let identifierSet = Set(identifiers)
            return available.filter { identifierSet.contains($0.id) }
        }

        func suggestedEntities() async throws -> [ChatTemplateEntity] {
            await loadEntities()
        }

        func entities(matching string: String) async throws -> [ChatTemplateEntity] {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return try await allEntities() }

            return await loadEntities().filter { entity in
                entity.matches(trimmed)
            }
        }

        func allEntities() async throws -> [ChatTemplateEntity] {
            await loadEntities()
        }

        private func loadEntities() async -> [ChatTemplateEntity] {
            guard AppEnvironment.isBootstrapped else { return [] }
            return await MainActor.run {
                ChatTemplateManager.shared.templates.values.map { template in
                    ChatTemplateEntity(template: template)
                }
            }
        }
    }
}

/// Shared catalog of models available to App Intents / Shortcuts, including local,
/// cloud, on-device Apple Intelligence, and Apple Intelligence PCC when enabled
/// and available.
@MainActor
enum ShortcutsModelCatalog {
    struct Snapshot {
        var localModels: [LocalModel]
        var cloudModels: [CloudModel]
        var defaultModelForConversation: ModelManager.ModelIdentifier
        var appleIntelligenceEnabled: Bool
        var isOnDeviceAppleIntelligenceAvailable: Bool
        var onDeviceAppleIntelligenceIdentifier: ModelManager.ModelIdentifier?
        var onDeviceAppleIntelligenceDisplayName: String?
        var privateCloudComputeEnabled: Bool
        var isPrivateCloudComputeAvailable: Bool
        var modelNameResolver: (ModelManager.ModelIdentifier) -> String

        static func live() -> Snapshot {
            let manager = ModelManager.shared
            let onDeviceID: ModelManager.ModelIdentifier?
            let onDeviceName: String?
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                onDeviceID = AppleIntelligenceModel.shared.modelIdentifier
                onDeviceName = AppleIntelligenceModel.shared.modelDisplayName
            } else {
                onDeviceID = nil
                onDeviceName = nil
            }
            return Snapshot(
                localModels: manager.localModels.value,
                cloudModels: manager.cloudModels.value,
                defaultModelForConversation: ModelManager.ModelIdentifier.defaultModelForConversation,
                appleIntelligenceEnabled: manager.appleIntelligenceEnabled,
                isOnDeviceAppleIntelligenceAvailable: PrivateCloudComputeCenter.shared.isOnDeviceModelAvailable,
                onDeviceAppleIntelligenceIdentifier: onDeviceID,
                onDeviceAppleIntelligenceDisplayName: onDeviceName,
                privateCloudComputeEnabled: manager.privateCloudComputeEnabled,
                isPrivateCloudComputeAvailable: PrivateCloudComputeCenter.shared.isAvailable,
                modelNameResolver: { manager.modelName(identifier: $0) },
            )
        }
    }

    static var snapshotProvider: () -> Snapshot = { .live() }

    static func availableModels(source: ModelSourceFilter = .all) -> [ShortcutsEntities.ModelEntity] {
        guard AppEnvironment.isBootstrapped else { return [] }
        return availableModels(from: snapshotProvider(), source: source)
    }

    static func availableModels(
        from snapshot: Snapshot,
        source: ModelSourceFilter = .all,
    ) -> [ShortcutsEntities.ModelEntity] {
        var entities: [ModelManager.ModelIdentifier: ShortcutsEntities.ModelEntity] = [:]

        func normalizedKeywords(_ keywords: [String]) -> [String] {
            keywords
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        }

        if source == .all || source == .local {
            for model in snapshot.localModels {
                let identifier = model.id
                guard !identifier.isEmpty, !model.model_identifier.isEmpty else { continue }
                let name = snapshot.modelNameResolver(identifier)
                let keywords = normalizedKeywords([
                    model.model_identifier,
                    identifier,
                    name,
                ])
                entities[identifier] = ShortcutsEntities.ModelEntity(
                    id: identifier,
                    displayName: name,
                    source: .local,
                    searchKeywords: keywords,
                )
            }
        }

        if source == .all || source == .cloud {
            for model in snapshot.cloudModels {
                let identifier = model.id
                guard !identifier.isEmpty, !model.model_identifier.isEmpty else { continue }
                if entities[identifier] != nil { continue }
                let name = snapshot.modelNameResolver(identifier)
                var keywords = [
                    model.model_identifier,
                    identifier,
                    name,
                    model.endpoint,
                ]
                if !model.name.isEmpty {
                    keywords.append(model.name)
                }
                entities[identifier] = ShortcutsEntities.ModelEntity(
                    id: identifier,
                    displayName: name,
                    source: .cloud,
                    searchKeywords: normalizedKeywords(keywords),
                )
            }
        }

        if source == .all || source == .appleIntelligence {
            if snapshot.appleIntelligenceEnabled,
               snapshot.isOnDeviceAppleIntelligenceAvailable,
               let identifier = snapshot.onDeviceAppleIntelligenceIdentifier,
               let displayName = snapshot.onDeviceAppleIntelligenceDisplayName,
               !identifier.isEmpty
            {
                entities[identifier] = ShortcutsEntities.ModelEntity(
                    id: identifier,
                    displayName: displayName,
                    source: .apple,
                    searchKeywords: normalizedKeywords([
                        displayName,
                        identifier,
                        "apple intelligence",
                    ]),
                )
            }

            if snapshot.privateCloudComputeEnabled,
               snapshot.isPrivateCloudComputeAvailable
            {
                let identifier = PrivateCloudComputeCenter.modelIdentifier
                let displayName = AppleIntelligenceModelNames.privateCloudComputeModel
                entities[identifier] = ShortcutsEntities.ModelEntity(
                    id: identifier,
                    displayName: displayName,
                    source: .apple,
                    searchKeywords: normalizedKeywords([
                        displayName,
                        identifier,
                        "apple intelligence",
                        "private cloud compute",
                        "pcc",
                    ]),
                )
            }
        }

        return entities.values.sorted { lhs, rhs in
            lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    static func isModelAvailable(_ identifier: ModelManager.ModelIdentifier) -> Bool {
        guard AppEnvironment.isBootstrapped, !identifier.isEmpty else { return false }
        return isModelAvailable(identifier, in: snapshotProvider())
    }

    static func isModelAvailable(
        _ identifier: ModelManager.ModelIdentifier,
        in snapshot: Snapshot,
    ) -> Bool {
        guard !identifier.isEmpty else { return false }
        return availableModels(from: snapshot, source: .all).contains { $0.id == identifier }
    }

    static func defaultModelEntity() throws -> ShortcutsEntities.ModelEntity {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        return try defaultModelEntity(from: snapshotProvider())
    }

    static func defaultModelEntity(from snapshot: Snapshot) throws -> ShortcutsEntities.ModelEntity {
        let defaultID = snapshot.defaultModelForConversation
        guard !defaultID.isEmpty,
              let match = availableModels(from: snapshot, source: .all).first(where: { $0.id == defaultID })
        else {
            throw ShortcutError.modelUnavailable
        }
        return match
    }

    static func resolveModelIdentifier(
        explicit: ShortcutsEntities.ModelEntity?,
        preferredFallback: ModelManager.ModelIdentifier? = nil,
    ) throws -> ModelManager.ModelIdentifier {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        return try resolveModelIdentifier(
            explicit: explicit,
            preferredFallback: preferredFallback,
            in: snapshotProvider(),
        )
    }

    static func resolveModelIdentifier(
        explicit: ShortcutsEntities.ModelEntity?,
        preferredFallback: ModelManager.ModelIdentifier? = nil,
        in snapshot: Snapshot,
    ) throws -> ModelManager.ModelIdentifier {
        if let explicit {
            guard isModelAvailable(explicit.id, in: snapshot) else {
                throw ShortcutError.modelUnavailable
            }
            return explicit.id
        }

        if let preferredFallback,
           !preferredFallback.isEmpty,
           isModelAvailable(preferredFallback, in: snapshot)
        {
            return preferredFallback
        }

        let defaultConversationModel = snapshot.defaultModelForConversation
        if !defaultConversationModel.isEmpty,
           isModelAvailable(defaultConversationModel, in: snapshot)
        {
            return defaultConversationModel
        }

        if let firstCloud = snapshot.cloudModels.first(where: { !$0.id.isEmpty && !$0.model_identifier.isEmpty })?.id {
            return firstCloud
        }

        if let firstLocal = snapshot.localModels.first(where: { !$0.id.isEmpty && !$0.model_identifier.isEmpty })?.id {
            return firstLocal
        }

        if snapshot.appleIntelligenceEnabled,
           snapshot.isOnDeviceAppleIntelligenceAvailable,
           let onDeviceID = snapshot.onDeviceAppleIntelligenceIdentifier,
           !onDeviceID.isEmpty
        {
            return onDeviceID
        }

        if snapshot.privateCloudComputeEnabled,
           snapshot.isPrivateCloudComputeAvailable
        {
            return PrivateCloudComputeCenter.modelIdentifier
        }

        throw ShortcutError.modelUnavailable
    }
}
