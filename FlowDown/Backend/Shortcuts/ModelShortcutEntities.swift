import AppIntents
import ChatClientKit
import Foundation
import Storage

enum ModelSourceFilter: String, AppEnum, CaseIterable {
    case all, local, cloud, appleIntelligence

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Model Source"))
    static let caseDisplayRepresentations: [ModelSourceFilter: DisplayRepresentation] = [
        .all: DisplayRepresentation(title: LocalizedStringResource("All")),
        .local: DisplayRepresentation(title: LocalizedStringResource("Local")),
        .cloud: DisplayRepresentation(title: LocalizedStringResource("Cloud")),
        .appleIntelligence: DisplayRepresentation(title: LocalizedStringResource("Apple Intelligence")),
    ]
}

protocol ShortcutSearchableEntity: AppEntity {
    func matches(_ term: String) -> Bool
}

protocol ShortcutEntityQuery: EntityStringQuery where Entity: ShortcutSearchableEntity, Result == [Entity] {
    func loadEntities() async -> [Entity]
}

extension ShortcutEntityQuery {
    func entities(for identifiers: [Entity.ID]) async throws -> [Entity] {
        let ids = Set(identifiers)
        return await loadEntities().filter { ids.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [Entity] {
        guard let term = string.nilIfEmpty else { return await loadEntities() }
        return await loadEntities().filter { $0.matches(term) }
    }

    func allEntities() async throws -> [Entity] { await loadEntities() }
}

enum ShortcutsEntities {
    struct ConversationEntity: AppEntity, ShortcutSearchableEntity, Identifiable {
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Conversation"))
        static let defaultQuery = ConversationQuery()

        let id: Conversation.ID
        let title: String

        var displayRepresentation: DisplayRepresentation {
            DisplayRepresentation(title: LocalizedStringResource(stringLiteral: title.nilIfEmpty ?? String(localized: "Untitled")), subtitle: LocalizedStringResource(stringLiteral: id))
        }

        func matches(_ term: String) -> Bool {
            let lower = term.lowercased()
            return title.lowercased().contains(lower) || id.lowercased().contains(lower)
        }
    }

    struct ConversationQuery: EntityStringQuery, ShortcutEntityQuery {
        typealias Entity = ConversationEntity
        static let findIntentDescription: IntentDescription? = IntentDescription(LocalizedStringResource("Browse and select any FlowDown conversation."), categoryName: LocalizedStringResource("Conversations"))

        func entities(for identifiers: [Conversation.ID]) async throws -> [ConversationEntity] {
            guard AppEnvironment.isBootstrapped, (try? await ShortcutEnvironmentGuard.conversationsListed()) != nil else { return [] }
            return await MainActor.run {
                identifiers.compactMap { id in
                    ConversationManager.shared.conversation(identifier: id).map { ConversationEntity(conversation: $0) }
                }
            }
        }

        func suggestedEntities() async throws -> [ConversationEntity] { Array(await loadEntities().prefix(10)) }

        func loadEntities() async -> [ConversationEntity] {
            guard AppEnvironment.isBootstrapped, (try? await ShortcutEnvironmentGuard.conversationsListed()) != nil else { return [] }
            return await MainActor.run {
                ConversationManager.shared.usableConversations.map { ConversationEntity(conversation: $0) }
            }
        }
    }

    struct ModelEntity: AppEntity, ShortcutSearchableEntity, Identifiable, Equatable {
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Model"))
        static let defaultQuery = ShortcutsEntities.ModelQuery()

        enum Source: String, Hashable {
            case local, cloud, apple

            var localizedDescription: LocalizedStringResource {
                switch self {
                case .local: LocalizedStringResource("Local")
                case .cloud: LocalizedStringResource("Cloud")
                case .apple: LocalizedStringResource("Apple Intelligence")
                }
            }
        }

        let id: ModelManager.ModelIdentifier
        let displayName: String
        let source: Source
        var searchKeywords: [String] = []

        var displayRepresentation: DisplayRepresentation {
            DisplayRepresentation(title: LocalizedStringResource(stringLiteral: displayName), subtitle: source.localizedDescription)
        }

        func matches(_ term: String) -> Bool {
            let lower = term.lowercased()
            return displayName.lowercased().contains(lower) || id.lowercased().contains(lower) || searchKeywords.contains { $0.contains(lower) }
        }
    }

    struct ModelQuery: EntityStringQuery, EnumerableEntityQuery, ShortcutEntityQuery {
        typealias Entity = ModelEntity
        static let findIntentDescription: IntentDescription? = IntentDescription(LocalizedStringResource("Choose from the models available in FlowDown. Shortcuts time out after about 30 seconds, so pick a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Models"))

        func loadEntities() async -> [ModelEntity] { await ShortcutsModelCatalog.availableModels() }
    }

    struct ChatTemplateEntity: AppEntity, ShortcutSearchableEntity, Identifiable, Equatable {
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Chat Template"))
        static let defaultQuery = ChatTemplateQuery()

        let id: ChatTemplate.ID
        let name: String
        var promptPreview: String = ""

        var displayRepresentation: DisplayRepresentation {
            let title = LocalizedStringResource(stringLiteral: name.nilIfEmpty ?? String(localized: "Template"))
            let firstLine = promptPreview.components(separatedBy: .newlines).compactMap(\.nilIfEmpty).first
            return firstLine.map { DisplayRepresentation(title: title, subtitle: LocalizedStringResource(stringLiteral: String($0.prefix(80)))) } ?? DisplayRepresentation(title: title)
        }

        func matches(_ term: String) -> Bool {
            let lower = term.lowercased()
            return name.lowercased().contains(lower) || promptPreview.lowercased().contains(lower) || id.uuidString.lowercased().contains(lower)
        }
    }

    struct ChatTemplateQuery: EntityStringQuery, EnumerableEntityQuery, ShortcutEntityQuery {
        typealias Entity = ChatTemplateEntity
        static let findIntentDescription: IntentDescription? = IntentDescription(LocalizedStringResource("Browse and select a saved chat template in FlowDown."), categoryName: LocalizedStringResource("Conversations"))

        func loadEntities() async -> [ChatTemplateEntity] {
            guard AppEnvironment.isBootstrapped else { return [] }
            return await MainActor.run { ChatTemplateManager.shared.templates.values.map { ChatTemplateEntity(template: $0) } }
        }
    }
}

extension ShortcutsEntities.ConversationEntity {
    init(conversation: Conversation) { self.init(id: conversation.id, title: conversation.title) }
}

extension ShortcutsEntities.ChatTemplateEntity {
    init(template: ChatTemplate) { self.init(id: template.id, name: template.name, promptPreview: template.prompt) }
}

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
        /// Models of a subscription people can choose. Never the one taken when nobody chose.
        var subscriptionModels: [CloudModel] = []

        var activeOnDeviceAppleIntelligenceID: ModelManager.ModelIdentifier? {
            guard appleIntelligenceEnabled, isOnDeviceAppleIntelligenceAvailable, let id = onDeviceAppleIntelligenceIdentifier, !id.isEmpty else { return nil }
            return id
        }

        var isPrivateCloudComputeReady: Bool { privateCloudComputeEnabled && isPrivateCloudComputeAvailable }

        static func live() -> Snapshot {
            let manager = ModelManager.shared
            let onDevice: (ModelManager.ModelIdentifier?, String?) = if #available(iOS 26.0, macCatalyst 26.0, *) {
                (AppleIntelligenceModel.shared.modelIdentifier, AppleIntelligenceModel.shared.modelDisplayName)
            } else {
                (nil, nil)
            }
            let defaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
            return Snapshot(
                localModels: manager.localModels.value,
                cloudModels: manager.cloudModels.value,
                defaultModelForConversation: defaultModel,
                appleIntelligenceEnabled: manager.appleIntelligenceEnabled,
                isOnDeviceAppleIntelligenceAvailable: PrivateCloudComputeCenter.shared.isOnDeviceModelAvailable,
                onDeviceAppleIntelligenceIdentifier: onDevice.0,
                onDeviceAppleIntelligenceDisplayName: onDevice.1,
                privateCloudComputeEnabled: manager.privateCloudComputeEnabled,
                isPrivateCloudComputeAvailable: PrivateCloudComputeCenter.shared.isAvailable,
                modelNameResolver: { manager.modelName(identifier: $0) },
                // The default one also while it is off: another model in its place would be a choice nobody made.
                subscriptionModels: manager.subscriptionModels(keeping: defaultModel),
            )
        }
    }

    static var snapshotProvider: () -> Snapshot = { .live() }

    static func availableModels(source: ModelSourceFilter = .all) -> [ShortcutsEntities.ModelEntity] {
        guard AppEnvironment.isBootstrapped else { return [] }
        return availableModels(from: snapshotProvider(), source: source)
    }

    static func availableModels(from snapshot: Snapshot, source: ModelSourceFilter = .all) -> [ShortcutsEntities.ModelEntity] {
        var entities: [ModelManager.ModelIdentifier: ShortcutsEntities.ModelEntity] = [:]

        func insert(_ id: ModelManager.ModelIdentifier, name: String, source: ShortcutsEntities.ModelEntity.Source, keywords: [String]) {
            entities[id] = ShortcutsEntities.ModelEntity(id: id, displayName: name, source: source, searchKeywords: keywords.compactMap { $0.nilIfEmpty?.lowercased() })
        }

        if source == .all || source == .local {
            for model in snapshot.localModels where !model.id.isEmpty && !model.model_identifier.isEmpty {
                let name = snapshot.modelNameResolver(model.id)
                insert(model.id, name: name, source: .local, keywords: [model.model_identifier, model.id, name])
            }
        }
        if source == .all || source == .cloud {
            for model in snapshot.cloudModels + snapshot.subscriptionModels where !model.id.isEmpty && !model.model_identifier.isEmpty && entities[model.id] == nil {
                let name = snapshot.modelNameResolver(model.id)
                insert(model.id, name: name, source: .cloud, keywords: [model.model_identifier, model.id, name, model.endpoint, model.name])
            }
        }
        if source == .all || source == .appleIntelligence {
            if let id = snapshot.activeOnDeviceAppleIntelligenceID, let name = snapshot.onDeviceAppleIntelligenceDisplayName {
                insert(id, name: name, source: .apple, keywords: [name, id, "apple intelligence"])
            }
            if snapshot.isPrivateCloudComputeReady {
                let id = PrivateCloudComputeCenter.modelIdentifier
                let name = AppleIntelligenceModelNames.privateCloudComputeModel
                insert(id, name: name, source: .apple, keywords: [name, id, "apple intelligence", "private cloud compute", "pcc"])
            }
        }

        return entities.values.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    static func isModelAvailable(_ identifier: ModelManager.ModelIdentifier) -> Bool {
        AppEnvironment.isBootstrapped && isModelAvailable(identifier, in: snapshotProvider())
    }

    static func isModelAvailable(_ identifier: ModelManager.ModelIdentifier, in snapshot: Snapshot) -> Bool {
        !identifier.isEmpty && availableModels(from: snapshot, source: .all).contains { $0.id == identifier }
    }

    static func defaultModelEntity() throws -> ShortcutsEntities.ModelEntity {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        return try defaultModelEntity(from: snapshotProvider())
    }

    static func defaultModelEntity(from snapshot: Snapshot) throws -> ShortcutsEntities.ModelEntity {
        let defaultID = snapshot.defaultModelForConversation
        guard !defaultID.isEmpty, let match = availableModels(from: snapshot, source: .all).first(where: { $0.id == defaultID }) else {
            throw ShortcutError.modelUnavailable
        }
        return match
    }

    static func resolveModelIdentifier(explicit: ShortcutsEntities.ModelEntity?) throws -> ModelManager.ModelIdentifier {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        return try resolveModelIdentifier(explicit: explicit, in: snapshotProvider())
    }

    static func resolveModelIdentifier(explicit: ShortcutsEntities.ModelEntity?, in snapshot: Snapshot) throws -> ModelManager.ModelIdentifier {
        if let explicit {
            guard isModelAvailable(explicit.id, in: snapshot) else { throw ShortcutError.modelUnavailable }
            return explicit.id
        }
        let defaultID = snapshot.defaultModelForConversation
        if !defaultID.isEmpty, isModelAvailable(defaultID, in: snapshot) { return defaultID }
        if let id = snapshot.cloudModels.first(where: { !$0.id.isEmpty && !$0.model_identifier.isEmpty })?.id { return id }
        if let id = snapshot.localModels.first(where: { !$0.id.isEmpty && !$0.model_identifier.isEmpty })?.id { return id }
        if let id = snapshot.activeOnDeviceAppleIntelligenceID { return id }
        if snapshot.isPrivateCloudComputeReady { return PrivateCloudComputeCenter.modelIdentifier }
        throw ShortcutError.modelUnavailable
    }
}
