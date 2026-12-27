import Foundation
import KWWKAI
import ObjectiveC.runtime
import Storage

private final class SubscriptionModelMetadataBox: Sendable {
    let provider: SubscriptionProvider
    let hostLabel: String
    let mandatoryReasoning: Bool

    init(provider: SubscriptionProvider, hostLabel: String, mandatoryReasoning: Bool) {
        self.provider = provider
        self.hostLabel = hostLabel
        self.mandatoryReasoning = mandatoryReasoning
    }
}

private nonisolated(unsafe) var subscriptionModelMetadataKey: UInt8 = 0

extension SubscriptionProvider {
    /// Where every request of ChatGPT's models goes, in the Responses format.
    var responsesEndpoint: String {
        endpoint(for: nil, account: nil)
    }

    func responseFormat(for model: ManagedModelFile.Model?) -> CloudModel.ResponseFormat {
        if let raw = model?.wireFormat, let format = CloudModel.ResponseFormat(rawValue: raw) {
            return format
        }
        return defaultResponseFormat
    }

    func endpoint(for model: ManagedModelFile.Model?, account: ManagedModelFile.Account?) -> String {
        switch self {
        case .chatGPT:
            #if DEBUG
                if let server = DebugChatGPTServer.url { return server.appending(path: "v1/responses").absoluteString }
            #endif
            return "https://api.openai.com/v1/responses"
        case .openRouter:
            #if DEBUG
                if let server = DebugSubscriptionServer.openRouterURL { return server.appending(path: "api/v1/chat/completions").absoluteString }
            #endif
            return "https://openrouter.ai/api/v1/chat/completions"
        case .kimiCode:
            #if DEBUG
                if let server = DebugSubscriptionServer.kimiCodeURL { return server.appending(path: "coding/v1/responses").absoluteString }
            #endif
            let region = account?.region.flatMap(SubscriptionRegion.init(rawValue:)) ?? .defaultRegion
            return region.responsesURL.absoluteString
        case .openCodeGo:
            let format = responseFormat(for: model)
            #if DEBUG
                if let server = DebugSubscriptionServer.openCodeGoURL {
                    let path = format == .responses ? "inference/go/openai/v1/responses" : "inference/go/openai/v1/chat/completions"
                    return server.appending(path: path).absoluteString
                }
            #endif
            return format == .responses
                ? OpenCodeGoSubscriptionClient.Endpoints.defaultResponses
                : OpenCodeGoSubscriptionClient.Endpoints.defaultChatCompletions
        default:
            let region = account?.region.flatMap(SubscriptionRegion.init(rawValue:))
            let resolved = KWWKSubscriptionCatalog.kwwkModel(
                identifier: model?.identifier ?? "",
                provider: self,
                region: region,
                providerScope: rawValue,
            )
            return resolved.baseURL.nilIfEmpty ?? usageURL(for: account).absoluteString
        }
    }
}

extension CloudModel {
    private var subscriptionMetadata: SubscriptionModelMetadataBox? {
        objc_getAssociatedObject(self, &subscriptionModelMetadataKey) as? SubscriptionModelMetadataBox
    }

    /// Whose subscription the model belongs to, nil for a model of the settings.
    var subscriptionProvider: SubscriptionProvider? {
        guard SubscriptionModels.isSubscriptionModel(id) else { return nil }
        if let provider = subscriptionMetadata?.provider { return provider }
        guard AppEnvironment.isBootstrapped else { return nil }
        return SubscriptionModels.account(of: id, in: ModelManager.shared.subscriptionAccounts())
            .flatMap { SubscriptionProvider(rawValue: $0.provider) }
    }

    /// Provider display label for this model, disambiguated with the account label when multiple accounts of the same
    /// provider exist.
    var subscriptionHostLabel: String? {
        guard SubscriptionModels.isSubscriptionModel(id) else { return nil }
        if let label = subscriptionMetadata?.hostLabel { return label }
        guard AppEnvironment.isBootstrapped else { return nil }
        let accounts = ModelManager.shared.subscriptionAccounts()
        guard let account = SubscriptionModels.account(of: id, in: accounts) else { return nil }
        return SubscriptionModels.hostLabel(for: account, among: accounts)
    }

    /// Whether the underlying subscription model requires reasoning to remain enabled.
    var subscriptionMandatoryReasoning: Bool {
        guard SubscriptionModels.isSubscriptionModel(id) else { return false }
        if let mandatory = subscriptionMetadata?.mandatoryReasoning { return mandatory }
        guard AppEnvironment.isBootstrapped else { return false }
        return SubscriptionModels.managedModel(for: id, in: ModelManager.shared.subscriptionAccounts())?.mandatoryReasoning ?? false
    }
}

/// The models of the signed-in accounts as the rest of the app knows a cloud model, made when one is asked for.
///
/// They are never part of `ModelManager.cloudModels`: that list is exported, shared with other apps, written to the app
/// group, and FlowDown chooses from it on its own. A subscription is only used when someone chose its model.
enum SubscriptionModels {
    static func isSubscriptionModel(_ identifier: String) -> Bool {
        identifier.lowercased().hasPrefix(SubscriptionModelID.prefix)
    }

    static func account(of identifier: String, in accounts: [ManagedModelFile]) -> ManagedModelFile? {
        guard let accountID = SubscriptionModelID(identifier)?.accountID.lowercased() else { return nil }
        return accounts.first { $0.objectId.lowercased() == accountID }
    }

    static func managedModel(for identifier: String, in accounts: [ManagedModelFile]) -> ManagedModelFile.Model? {
        guard let parsed = SubscriptionModelID(identifier),
              let account = accounts.first(where: { $0.objectId.lowercased() == parsed.accountID.lowercased() })
        else { return nil }
        let target = parsed.modelIdentifier.lowercased()
        return account.models.first { $0.identifier.lowercased() == target }
    }

    /// The model with this id, also one that is turned off: a conversation or the default model may still name it.
    static func model(_ identifier: String, in accounts: [ManagedModelFile]) -> CloudModel? {
        guard let account = account(of: identifier, in: accounts) else { return nil }
        let key = identifier.lowercased()
        return made(of: account, allAccounts: accounts) { _, id in id.lowercased() == key }.first
    }

    /// The models that are turned on, in the provider's order, and the one called `kept` also while it is off. Empty for a
    /// provider this version does not know.
    static func models(of account: ManagedModelFile, keeping kept: String = "", among accounts: [ManagedModelFile]? = nil) -> [CloudModel] {
        let kept = kept.lowercased()
        return made(of: account, allAccounts: accounts ?? [account]) { model, id in model.isEnabled || id.lowercased() == kept }
    }

    static func accountDisplayLabel(for account: ManagedModelFile, among accounts: [ManagedModelFile]) -> String? {
        let sameProvider = accounts.filter { $0.provider == account.provider }
        guard sameProvider.count > 1 else { return nil }
        if let email = account.account.email.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let duplicate = sameProvider.filter { $0.account.email.trimmingCharacters(in: .whitespacesAndNewlines) == email }.count > 1
            return duplicate ? "\(email) #\(account.objectId.prefix(4))" : email
        }
        if let provider = SubscriptionProvider(rawValue: account.provider),
           provider.supportsRegionSelection,
           let region = account.account.region.flatMap(SubscriptionRegion.init(rawValue:))
        {
            let label = region.localizedTitle
            let duplicate = sameProvider.filter {
                $0.account.region == account.account.region && $0.account.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.count > 1
            return duplicate ? "\(label) #\(account.objectId.prefix(4))" : label
        }
        return String(account.objectId.prefix(6))
    }

    static func accountDisplayLabel(for account: SubscriptionAccountInfo, among accounts: [SubscriptionAccountInfo]) -> String? {
        let sameProvider = accounts.filter { $0.provider == account.provider }
        guard sameProvider.count > 1 else { return nil }
        if let email = account.email.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let duplicate = sameProvider.filter { $0.email.trimmingCharacters(in: .whitespacesAndNewlines) == email }.count > 1
            return duplicate ? "\(email) #\(account.id.prefix(4))" : email
        }
        if account.provider.supportsRegionSelection, let region = account.region {
            let label = region.localizedTitle
            let duplicate = sameProvider.filter {
                $0.region == account.region && $0.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.count > 1
            return duplicate ? "\(label) #\(account.id.prefix(4))" : label
        }
        return String(account.id.prefix(6))
    }

    static func hostLabel(for account: ManagedModelFile, among accounts: [ManagedModelFile]) -> String {
        guard let provider = SubscriptionProvider(rawValue: account.provider) else { return account.provider }
        if let label = accountDisplayLabel(for: account, among: accounts) {
            return "\(provider.title) (\(label))"
        }
        return provider.title
    }

    private static func made(
        of account: ManagedModelFile,
        allAccounts: [ManagedModelFile],
        where isIncluded: (ManagedModelFile.Model, String) -> Bool,
    ) -> [CloudModel] {
        guard let provider = SubscriptionProvider(rawValue: account.provider) else { return [] }
        let label = hostLabel(for: account, among: allAccounts)
        return account.models.compactMap { model in
            let id = SubscriptionModelID(accountID: account.objectId, modelIdentifier: model.identifier).id
            guard isIncluded(model, id) else { return nil }
            let format = provider.responseFormat(for: model)
            let cloud = CloudModel(
                deviceId: Storage.deviceId,
                objectId: id,
                model_identifier: model.identifier,
                model_list_endpoint: "",
                creation: account.creation,
                endpoint: provider.endpoint(for: model, account: account.account),
                headers: provider.defaultRequestHeaders,
                context: contextLength(model.contextLength),
                // Subscription routes take no audio input, whatever the model can do elsewhere.
                capabilities: model.capabilities.subtracting([.auditory]),
                name: model.name,
                response_format: format,
            )
            cloud.markModified(account.modified)
            let metadata = SubscriptionModelMetadataBox(
                provider: provider,
                hostLabel: label,
                mandatoryReasoning: model.mandatoryReasoning ?? false,
            )
            objc_setAssociatedObject(cloud, &subscriptionModelMetadataKey, metadata, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return cloud
        }
    }

    /// The largest length FlowDown has that the model can hold.
    static func contextLength(_ tokens: Int?) -> ModelContextLength {
        guard let tokens, tokens > 0 else { return .long_200k }
        return ModelContextLength.allCases.last { $0.rawValue <= tokens } ?? .short_4k
    }
}

extension ModelManager {
    /// The models that are turned on, account by account, and the one called `kept` also while it is off.
    func subscriptionModels(keeping kept: ModelIdentifier = "") -> [CloudModel] {
        let accounts = subscriptionAccounts()
        return accounts.flatMap { SubscriptionModels.models(of: $0, keeping: kept, among: accounts) }
    }

    /// Why no request can go out with this model on this device, nil when one can and for every other model.
    func subscriptionProblem(forModel identifier: ModelIdentifier) -> SubscriptionError? {
        guard SubscriptionModels.isSubscriptionModel(identifier),
              let account = SubscriptionModels.account(of: identifier, in: subscriptionAccounts())
        else { return nil }
        return subscriptionStatus(account.objectId)
    }

    /// Whether `identifier` stays the chosen model although it is not found: its account or the account's list is not here
    /// yet, or only a newer FlowDown knows the provider. `clearDefaultModel(ofSubscriptionAccount:)` takes the choice back
    /// once the account is removed.
    func waitsForSubscriptionModel(_ identifier: ModelIdentifier) -> Bool {
        guard let account = SubscriptionModels.account(of: identifier, in: subscriptionAccounts()) else { return true }
        let name = SubscriptionModelID(identifier)?.modelIdentifier.lowercased()
        let usesOnDemandCatalog = SubscriptionProvider(rawValue: account.provider)?.usesOnDemandCatalog == true
        return (!usesOnDemandCatalog && account.models.isEmpty) || account.models.contains { $0.identifier.lowercased() == name }
    }

    /// True when `identifier` routes through `KWWKSubscriptionAPIProvider` (native kwwk protocol) rather than FlowDown's
    /// OpenAI-wire `SubscriptionRequestClient`. Legacy pre-OAuth Kimi Code accounts without `kwwkCredentials` stay on
    /// `SubscriptionRequestClient` for full backward compatibility.
    func kwwkNativeSubscriptionRoute(
        forModel identifier: ModelIdentifier,
    ) -> (account: ManagedModelFile, provider: SubscriptionProvider, modelIdentifier: String, region: SubscriptionRegion?)? {
        let accounts = subscriptionAccounts()
        guard SubscriptionModels.isSubscriptionModel(identifier),
              let parsed = SubscriptionModelID(identifier),
              let account = SubscriptionModels.account(of: identifier, in: accounts),
              let provider = SubscriptionProvider(rawValue: account.provider),
              provider.isKWWKNative
        else { return nil }
        if provider == .kimiCode, subscriptionTokens?.hasKWWKCredentials(for: account.objectId) != true {
            return nil
        }
        let region = account.account.region.flatMap(SubscriptionRegion.init(rawValue:))
        return (account, provider, parsed.modelIdentifier, region)
    }

    func kwwkNativeSubscriptionProvider(
        forModel identifier: ModelIdentifier,
        sessionID: String? = nil,
        sendingThrough client: any HTTPClient = SubscriptionRequestClient.httpClient,
    ) -> (model: KWWKAI.Model, provider: KWWKSubscriptionAPIProvider)? {
        guard let route = kwwkNativeSubscriptionRoute(forModel: identifier) else { return nil }
        let scope = KWWKModelFactory.providerScope(for: identifier)
        let model = KWWKSubscriptionCatalog.kwwkModel(
            identifier: route.modelIdentifier,
            provider: route.provider,
            region: route.region,
            providerScope: scope,
        )
        let apiProvider = KWWKSubscriptionAPIProvider(
            api: model.api,
            accountID: route.account.objectId,
            provider: route.provider,
            region: route.region,
            sessionID: sessionID,
            tokens: subscriptionTokens,
            httpClient: client,
        )
        return (model, apiProvider)
    }

    /// What the requests of this model go through, nil for a model that is not of a subscription (or routes via kwwk native).
    func subscriptionRequestClient(
        forModel identifier: ModelIdentifier,
        sessionID: String? = nil,
        sendingThrough client: any HTTPClient = SubscriptionRequestClient.httpClient,
    ) -> SubscriptionRequestClient? {
        if kwwkNativeSubscriptionRoute(forModel: identifier) != nil { return nil }
        let accounts = subscriptionAccounts()
        guard SubscriptionModels.isSubscriptionModel(identifier),
              let account = SubscriptionModels.account(of: identifier, in: accounts),
              let provider = SubscriptionProvider(rawValue: account.provider)
        else { return nil }
        let managedModel = SubscriptionModels.managedModel(for: identifier, in: accounts)
        let format = provider.responseFormat(for: managedModel)
        return SubscriptionRequestClient(
            accountID: account.objectId,
            provider: provider,
            responseFormat: format,
            sessionID: sessionID,
            tokens: subscriptionTokens,
            inner: client,
        )
    }
}
