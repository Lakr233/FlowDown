import Foundation
import KWWKAI
import Storage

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
