import Foundation
import KWWKAI
import Storage

extension SubscriptionProvider {
    /// Where every request of the provider's models goes, in the Responses format.
    var responsesEndpoint: String {
        #if DEBUG
            if let server = DebugChatGPTServer.url { return server.appending(path: "v1/responses").absoluteString }
        #endif
        return switch self {
        case .chatGPT: "https://api.openai.com/v1/responses"
        }
    }
}

extension CloudModel {
    /// Whose subscription the model belongs to, nil for a model of the settings.
    var subscriptionProvider: SubscriptionProvider? {
        guard SubscriptionModels.isSubscriptionModel(id) else { return nil }
        return SubscriptionProvider.allCases.first { $0.responsesEndpoint == endpoint }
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

    /// The model with this id, also one that is turned off: a conversation or the default model may still name it.
    static func model(_ identifier: String, in accounts: [ManagedModelFile]) -> CloudModel? {
        guard let account = account(of: identifier, in: accounts) else { return nil }
        let key = identifier.lowercased()
        return made(of: account) { _, id in id.lowercased() == key }.first
    }

    /// The models that are turned on, in the provider's order, and the one called `kept` also while it is off. Empty for a
    /// provider this version does not know.
    static func models(of account: ManagedModelFile, keeping kept: String = "") -> [CloudModel] {
        let kept = kept.lowercased()
        return made(of: account) { model, id in model.isEnabled || id.lowercased() == kept }
    }

    private static func made(of account: ManagedModelFile, where isIncluded: (ManagedModelFile.Model, String) -> Bool) -> [CloudModel] {
        guard let provider = SubscriptionProvider(rawValue: account.provider) else { return [] }
        return account.models.compactMap { model in
            let id = SubscriptionModelID(accountID: account.objectId, modelIdentifier: model.identifier).id
            guard isIncluded(model, id) else { return nil }
            let cloud = CloudModel(
                deviceId: Storage.deviceId,
                objectId: id,
                model_identifier: model.identifier,
                model_list_endpoint: "",
                creation: account.creation,
                endpoint: provider.responsesEndpoint,
                headers: [:],
                context: contextLength(model.contextLength),
                // The provider takes no audio from other apps, whatever the model can do elsewhere.
                capabilities: model.capabilities.subtracting([.auditory]),
                name: model.name,
                response_format: .responses,
            )
            cloud.markModified(account.modified)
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
        subscriptionAccounts().flatMap { SubscriptionModels.models(of: $0, keeping: kept) }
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
        return account.models.isEmpty || account.models.contains { $0.identifier.lowercased() == name }
    }

    /// What the requests of this model go through, nil for a model that is not of a subscription.
    func subscriptionRequestClient(
        forModel identifier: ModelIdentifier, sendingThrough client: any HTTPClient = SubscriptionRequestClient.httpClient,
    ) -> SubscriptionRequestClient? {
        guard SubscriptionModels.isSubscriptionModel(identifier),
              let account = SubscriptionModels.account(of: identifier, in: subscriptionAccounts()),
              let provider = SubscriptionProvider(rawValue: account.provider)
        else { return nil }
        return SubscriptionRequestClient(accountID: account.objectId, provider: provider, tokens: subscriptionTokens, inner: client)
    }
}
