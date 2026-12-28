import AppIntents
import ChatClientKit
import Foundation
import Storage

enum ModelSourceFilter: String, AppEnum, CaseIterable {
    case all, local, cloud, subscription, appleIntelligence

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: LocalizedStringResource("Model Source"))
    static let caseDisplayRepresentations: [ModelSourceFilter: DisplayRepresentation] = [
        .all: DisplayRepresentation(title: LocalizedStringResource("All")),
        .local: DisplayRepresentation(title: LocalizedStringResource("Local")),
        .cloud: DisplayRepresentation(title: LocalizedStringResource("Cloud")),
        .subscription: DisplayRepresentation(title: LocalizedStringResource("Subscription")),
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
            case local, cloud, subscription, apple

            var localizedDescription: LocalizedStringResource {
                switch self {
                case .local: LocalizedStringResource("Local")
                case .cloud: LocalizedStringResource("Cloud")
                case .subscription: LocalizedStringResource("Subscription")
                case .apple: LocalizedStringResource("Apple Intelligence")
                }
            }
        }

        let id: ModelManager.ModelIdentifier
        let displayName: String
        let source: Source
        var providerLabel: String? = nil
        var searchKeywords: [String] = []

        var displayRepresentation: DisplayRepresentation {
            let subtitle: LocalizedStringResource = if source == .subscription, let label = providerLabel?.nilIfEmpty {
                LocalizedStringResource(stringLiteral: label)
            } else {
                source.localizedDescription
            }
            return DisplayRepresentation(title: LocalizedStringResource(stringLiteral: displayName), subtitle: subtitle)
        }

        func matches(_ term: String) -> Bool {
            let lower = term.lowercased()
            return displayName.lowercased().contains(lower)
                || id.lowercased().contains(lower)
                || (providerLabel?.lowercased().contains(lower) ?? false)
                || searchKeywords.contains { $0.contains(lower) }
        }
    }

    struct ModelQuery: EntityStringQuery, EnumerableEntityQuery, ShortcutEntityQuery {
        typealias Entity = ModelEntity
        static let findIntentDescription: IntentDescription? = IntentDescription(LocalizedStringResource("Choose from the models available in FlowDown. Shortcuts time out after about 30 seconds, so pick a fast model without heavy reasoning."), categoryName: LocalizedStringResource("Models"))

        func entities(for identifiers: [ModelEntity.ID]) async throws -> [ModelEntity] {
            guard AppEnvironment.isBootstrapped, (try? await ShortcutEnvironmentGuard.modelsLoaded()) != nil else { return [] }
            return await ShortcutsModelCatalog.entities(for: identifiers)
        }

        func loadEntities() async -> [ModelEntity] {
            guard AppEnvironment.isBootstrapped, (try? await ShortcutEnvironmentGuard.modelsLoaded()) != nil else { return [] }
            return await ShortcutsModelCatalog.availableModels()
        }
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
            guard AppEnvironment.isBootstrapped, (try? await ShortcutEnvironmentGuard.templatesLoaded()) != nil else { return [] }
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
        /// Legacy field kept for unit tests that inject subscription `CloudModel`s directly.
        var subscriptionModels: [CloudModel] = []
        /// Known `.fdmm` accounts loaded from storage (used for provider labels, search keywords, filtering, and
        /// preserving explicit references to disabled, signed-out, or expired subscription models).
        var subscriptionAccounts: [ManagedModelFile] = []
        /// Returns why a subscription model cannot run on this device, or `nil` when signed in and usable.
        var subscriptionProblemResolver: (ModelManager.ModelIdentifier) -> SubscriptionError? = { _ in nil }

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
            let accounts = manager.subscriptionAccounts()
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
                subscriptionModels: manager.subscriptionModels(keeping: defaultModel),
                subscriptionAccounts: accounts,
                subscriptionProblemResolver: { manager.subscriptionProblem(forModel: $0) },
            )
        }
    }

    static var snapshotProvider: () -> Snapshot = { .live() }

    static func availableModels(source: ModelSourceFilter = .all) -> [ShortcutsEntities.ModelEntity] {
        guard AppEnvironment.isBootstrapped else { return [] }
        return availableModels(from: snapshotProvider(), source: source)
    }

    static func availableModels(from snapshot: Snapshot, source: ModelSourceFilter = .all) -> [ShortcutsEntities.ModelEntity] {
        var entities: [String: ShortcutsEntities.ModelEntity] = [:]

        func insert(
            _ id: ModelManager.ModelIdentifier,
            name: String,
            source: ShortcutsEntities.ModelEntity.Source,
            providerLabel: String? = nil,
            keywords: [String],
        ) {
            let key = id.lowercased()
            guard entities[key] == nil else { return }
            entities[key] = ShortcutsEntities.ModelEntity(
                id: id,
                displayName: name,
                source: source,
                providerLabel: providerLabel,
                searchKeywords: keywords.compactMap { $0.nilIfEmpty?.lowercased() },
            )
        }

        if source == .all || source == .local {
            for model in snapshot.localModels where !model.id.isEmpty && !model.model_identifier.isEmpty {
                let name = snapshot.modelNameResolver(model.id)
                insert(model.id, name: name, source: .local, keywords: [model.model_identifier, model.id, name])
            }
        }
        if source == .all || source == .cloud {
            for model in snapshot.cloudModels where !model.id.isEmpty && !model.model_identifier.isEmpty && !SubscriptionModels.isSubscriptionModel(model.id) {
                let name = snapshot.modelNameResolver(model.id)
                insert(model.id, name: name, source: .cloud, keywords: [model.model_identifier, model.id, name, model.endpoint, model.name])
            }
        }
        if source == .all || source == .subscription {
            if !snapshot.subscriptionAccounts.isEmpty {
                let defaultKey = snapshot.defaultModelForConversation.lowercased()
                for account in snapshot.subscriptionAccounts {
                    guard let provider = SubscriptionProvider(rawValue: account.provider) else { continue }
                    let hostLabel = SubscriptionModels.hostLabel(for: account, among: snapshot.subscriptionAccounts)
                    for model in account.models where !model.identifier.isEmpty {
                        let id = SubscriptionModelID(accountID: account.objectId, modelIdentifier: model.identifier).id
                        guard model.isEnabled || id.lowercased() == defaultKey else { continue }
                        guard snapshot.subscriptionProblemResolver(id) == nil else { continue }
                        let entity = subscriptionEntity(id: id, model: model, account: account, provider: provider, hostLabel: hostLabel)
                        insert(entity.id, name: entity.displayName, source: .subscription, providerLabel: entity.providerLabel, keywords: entity.searchKeywords)
                    }
                }
            } else {
                for model in snapshot.subscriptionModels where !model.id.isEmpty && !model.model_identifier.isEmpty {
                    guard snapshot.subscriptionProblemResolver(model.id) == nil else { continue }
                    let displayName = model.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? model.model_identifier
                    let label = model.subscriptionHostLabel ?? model.subscriptionProvider?.title
                    let keywords = [
                        model.model_identifier, model.id, displayName, model.name,
                        label ?? "", model.subscriptionProvider?.rawValue ?? "",
                        "subscription", String(localized: "Subscription"),
                    ]
                    insert(model.id, name: displayName, source: .subscription, providerLabel: label, keywords: keywords)
                }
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

        return entities.values.sorted {
            let cmp = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return ($0.providerLabel ?? $0.id).localizedCaseInsensitiveCompare($1.providerLabel ?? $1.id) == .orderedAscending
        }
    }

    static func entities(for identifiers: [ModelManager.ModelIdentifier]) -> [ShortcutsEntities.ModelEntity] {
        guard AppEnvironment.isBootstrapped else { return [] }
        return entities(for: identifiers, in: snapshotProvider())
    }

    static func entities(for identifiers: [ModelManager.ModelIdentifier], in snapshot: Snapshot) -> [ShortcutsEntities.ModelEntity] {
        var seen: Set<String> = []
        var result: [ShortcutsEntities.ModelEntity] = []
        for identifier in identifiers {
            guard let entity = entity(forIdentifier: identifier, in: snapshot) else { continue }
            if seen.insert(entity.id.lowercased()).inserted {
                result.append(entity)
            }
        }
        return result
    }

    /// Resolves `identifier` case-insensitively across available models AND known `.fdmm` subscription models
    /// (including disabled, signed-out, or expired accounts) so configured Shortcut chips remain intact.
    static func entity(forIdentifier identifier: ModelManager.ModelIdentifier) -> ShortcutsEntities.ModelEntity? {
        guard AppEnvironment.isBootstrapped else { return nil }
        return entity(forIdentifier: identifier, in: snapshotProvider())
    }

    static func entity(forIdentifier identifier: ModelManager.ModelIdentifier, in snapshot: Snapshot) -> ShortcutsEntities.ModelEntity? {
        guard !identifier.isEmpty else { return nil }
        if let available = availableModels(from: snapshot, source: .all).first(where: { $0.id.caseInsensitiveCompare(identifier) == .orderedSame }) {
            return available
        }
        guard SubscriptionModels.isSubscriptionModel(identifier) else { return nil }
        if let resolved = resolveSubscriptionRecord(for: identifier, in: snapshot) {
            return subscriptionEntity(
                id: resolved.id,
                model: resolved.model,
                account: resolved.account,
                provider: resolved.provider,
                hostLabel: resolved.hostLabel,
            )
        }
        if let legacy = snapshot.subscriptionModels.first(where: { $0.id.caseInsensitiveCompare(identifier) == .orderedSame }) {
            let displayName = legacy.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? legacy.model_identifier
            let label = legacy.subscriptionHostLabel ?? legacy.subscriptionProvider?.title
            return ShortcutsEntities.ModelEntity(
                id: legacy.id,
                displayName: displayName,
                source: .subscription,
                providerLabel: label,
                searchKeywords: [legacy.model_identifier, legacy.id, displayName, label ?? "", "subscription", String(localized: "Subscription")]
                    .compactMap { $0.nilIfEmpty?.lowercased() },
            )
        }
        return nil
    }

    static func canonicalAvailableIdentifier(_ identifier: ModelManager.ModelIdentifier) -> ModelManager.ModelIdentifier? {
        guard AppEnvironment.isBootstrapped else { return nil }
        return canonicalAvailableIdentifier(identifier, in: snapshotProvider())
    }

    static func canonicalAvailableIdentifier(_ identifier: ModelManager.ModelIdentifier, in snapshot: Snapshot) -> ModelManager.ModelIdentifier? {
        guard !identifier.isEmpty else { return nil }
        return availableModels(from: snapshot, source: .all).first { $0.id.caseInsensitiveCompare(identifier) == .orderedSame }?.id
    }

    static func isModelAvailable(_ identifier: ModelManager.ModelIdentifier) -> Bool {
        canonicalAvailableIdentifier(identifier) != nil
    }

    static func isModelAvailable(_ identifier: ModelManager.ModelIdentifier, in snapshot: Snapshot) -> Bool {
        canonicalAvailableIdentifier(identifier, in: snapshot) != nil
    }

    /// Validates an explicitly chosen model identifier for configuration intents (`SetConversationModelIntent`,
    /// `CreateNewConversationIntent`), surfacing `SubscriptionError` when a known subscription account is signed out,
    /// expired, or locked instead of a generic `ShortcutError.modelUnavailable`.
    static func validateSelectableModelIdentifier(_ identifier: ModelManager.ModelIdentifier) throws -> ModelManager.ModelIdentifier {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        return try validateSelectableModelIdentifier(identifier, in: snapshotProvider())
    }

    static func validateSelectableModelIdentifier(
        _ identifier: ModelManager.ModelIdentifier,
        in snapshot: Snapshot,
    ) throws -> ModelManager.ModelIdentifier {
        if SubscriptionModels.isSubscriptionModel(identifier) {
            return try resolveSubscriptionIdentifier(identifier, in: snapshot)
        }
        guard let canonical = canonicalAvailableIdentifier(identifier, in: snapshot) else {
            throw ShortcutError.modelUnavailable
        }
        return canonical
    }

    static func defaultModelEntity() throws -> ShortcutsEntities.ModelEntity {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        return try defaultModelEntity(from: snapshotProvider())
    }

    static func defaultModelEntity(from snapshot: Snapshot) throws -> ShortcutsEntities.ModelEntity {
        let defaultID = snapshot.defaultModelForConversation
        guard !defaultID.isEmpty else { throw ShortcutError.modelUnavailable }
        if let match = availableModels(from: snapshot, source: .all).first(where: { $0.id.caseInsensitiveCompare(defaultID) == .orderedSame }) {
            return match
        }
        if SubscriptionModels.isSubscriptionModel(defaultID), let entity = entity(forIdentifier: defaultID, in: snapshot) {
            if let problem = snapshot.subscriptionProblemResolver(entity.id) {
                throw problem
            }
            return entity
        }
        throw ShortcutError.modelUnavailable
    }

    static func resolveModelIdentifier(explicit: ShortcutsEntities.ModelEntity?) throws -> ModelManager.ModelIdentifier {
        try ShortcutEnvironmentGuard.ensureBootstrapped()
        return try resolveModelIdentifier(explicit: explicit, in: snapshotProvider())
    }

    static func resolveModelIdentifier(explicit: ShortcutsEntities.ModelEntity?, in snapshot: Snapshot) throws -> ModelManager.ModelIdentifier {
        if let explicit {
            if SubscriptionModels.isSubscriptionModel(explicit.id) {
                return try resolveSubscriptionIdentifier(explicit.id, in: snapshot)
            }
            guard let canonical = canonicalAvailableIdentifier(explicit.id, in: snapshot) else {
                throw ShortcutError.modelUnavailable
            }
            return canonical
        }

        let defaultID = snapshot.defaultModelForConversation
        if !defaultID.isEmpty {
            if SubscriptionModels.isSubscriptionModel(defaultID) {
                if let resolved = try resolveSubscriptionIdentifierIfKnown(defaultID, in: snapshot) {
                    return resolved
                }
            } else if let canonical = canonicalAvailableIdentifier(defaultID, in: snapshot) {
                return canonical
            }
        }

        // Automatic fallback when no model is configured never selects a subscription model on its own.
        if let id = snapshot.cloudModels.first(where: { !$0.id.isEmpty && !$0.model_identifier.isEmpty && !SubscriptionModels.isSubscriptionModel($0.id) })?.id { return id }
        if let id = snapshot.localModels.first(where: { !$0.id.isEmpty && !$0.model_identifier.isEmpty })?.id { return id }
        if let id = snapshot.activeOnDeviceAppleIntelligenceID { return id }
        if snapshot.isPrivateCloudComputeReady { return PrivateCloudComputeCenter.modelIdentifier }
        throw ShortcutError.modelUnavailable
    }

    private static func resolveSubscriptionIdentifier(_ identifier: ModelManager.ModelIdentifier, in snapshot: Snapshot) throws -> ModelManager.ModelIdentifier {
        if let resolved = resolveSubscriptionRecord(for: identifier, in: snapshot) {
            if let problem = snapshot.subscriptionProblemResolver(resolved.id) {
                throw problem
            }
            return resolved.id
        }
        if let legacy = snapshot.subscriptionModels.first(where: { $0.id.caseInsensitiveCompare(identifier) == .orderedSame }) {
            if let problem = snapshot.subscriptionProblemResolver(legacy.id) {
                throw problem
            }
            return legacy.id
        }
        throw ShortcutError.modelUnavailable
    }

    /// Resolves a default subscription model when its account/model exists, propagating sign-in/expiry/device-locked
    /// errors instead of silently falling back to a different model.
    private static func resolveSubscriptionIdentifierIfKnown(_ identifier: ModelManager.ModelIdentifier, in snapshot: Snapshot) throws -> ModelManager.ModelIdentifier? {
        if let resolved = resolveSubscriptionRecord(for: identifier, in: snapshot) {
            if let problem = snapshot.subscriptionProblemResolver(resolved.id) {
                throw problem
            }
            return resolved.id
        }
        if let legacy = snapshot.subscriptionModels.first(where: { $0.id.caseInsensitiveCompare(identifier) == .orderedSame }) {
            if let problem = snapshot.subscriptionProblemResolver(legacy.id) {
                throw problem
            }
            return legacy.id
        }
        return nil
    }

    private static func resolveSubscriptionRecord(
        for identifier: ModelManager.ModelIdentifier,
        in snapshot: Snapshot,
    ) -> (id: String, model: ManagedModelFile.Model, account: ManagedModelFile, provider: SubscriptionProvider, hostLabel: String)? {
        guard let parsed = SubscriptionModelID(identifier),
              let account = SubscriptionModels.account(of: identifier, in: snapshot.subscriptionAccounts),
              let provider = SubscriptionProvider(rawValue: account.provider),
              let model = account.models.first(where: { $0.identifier.caseInsensitiveCompare(parsed.modelIdentifier) == .orderedSame })
        else { return nil }
        let canonicalID = SubscriptionModelID(accountID: account.objectId, modelIdentifier: model.identifier).id
        let hostLabel = SubscriptionModels.hostLabel(for: account, among: snapshot.subscriptionAccounts)
        return (canonicalID, model, account, provider, hostLabel)
    }

    private static func subscriptionEntity(
        id: String,
        model: ManagedModelFile.Model,
        account: ManagedModelFile,
        provider: SubscriptionProvider,
        hostLabel: String,
    ) -> ShortcutsEntities.ModelEntity {
        let displayName = model.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? model.identifier
        let keywords: [String] = [
            model.identifier,
            id,
            displayName,
            model.name,
            provider.title,
            provider.rawValue,
            hostLabel,
            account.account.email,
            "subscription",
            String(localized: "Subscription"),
        ]
        return ShortcutsEntities.ModelEntity(
            id: id,
            displayName: displayName,
            source: .subscription,
            providerLabel: hostLabel,
            searchKeywords: keywords.compactMap { $0.nilIfEmpty?.lowercased() },
        )
    }
}
