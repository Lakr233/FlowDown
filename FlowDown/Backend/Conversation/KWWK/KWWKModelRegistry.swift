import ChatClientKit
import Foundation
import KWWKAI
import Storage

/// Every FlowDown model on kwwk: which provider runs a model identifier, its kwwk `Model`, and the private registry one
/// run streams through. Nothing calls it until the kwwk path is switched on.
enum KWWKModelRegistry {
    /// The provider a model runs on.
    enum Route: Equatable {
        /// A cloud model of the settings: kwwk's OpenAI provider as `KWWKModelFactory` sets it up.
        case cloud(CloudModel.ID)
        /// A model today's `ChatService` clients run: `ChatServiceBridgeProvider`.
        case chatService(ChatServiceBridgeProvider.Scope)
    }

    /// In `ModelManager.chatService(for:)`'s order: Apple Intelligence, Private Cloud Compute, cloud, MLX. Nil for a model
    /// that no longer exists.
    static func route(for identifier: ModelManager.ModelIdentifier, manager: ModelManager = .shared) -> Route? {
        if #available(iOS 26.0, macCatalyst 26.0, *), identifier == AppleIntelligenceModel.shared.modelIdentifier { return .chatService(.appleIntelligence) }
        if identifier == PrivateCloudComputeCenter.modelIdentifier { return .chatService(.privateCloudCompute) }
        if let cloud = manager.cloudModel(identifier: identifier) { return .cloud(cloud.id) }
        if manager.localModel(identifier: identifier) != nil { return .chatService(.mlx) }
        return nil
    }

    /// The kwwk model for a FlowDown model, with the provider scope and api `registry` registers its provider under.
    static func model(for identifier: ModelManager.ModelIdentifier, manager: ModelManager = .shared) -> KWWKAI.Model? {
        switch route(for: identifier, manager: manager) {
        case .cloud:
            if let native = manager.kwwkNativeSubscriptionProvider(forModel: identifier) {
                return native.model
            }
            return manager.cloudModel(identifier: identifier).map { cloud in
                var configuration = KWWKModelFactory.Configuration(cloud)
                configuration.contextWindow = manager.modelContextLength(identifier: identifier)
                return KWWKModelFactory.model(configuration)
            }
        case let .chatService(scope):
            return ChatServiceBridgeProvider.model(
                identifier: identifier, scope: scope, capabilities: manager.modelCapabilities(identifier: identifier),
                contextWindow: manager.modelContextLength(identifier: identifier),
            )
        case nil:
            return nil
        }
    }

    /// A private registry for one run, never the shared one: each cloud model's provider under its own scope
    /// (`fd.<CloudModel.id>`), and the bridge under the MLX, Apple Intelligence and Private Cloud Compute scopes. `tools`
    /// are the run's definitions (MCP tools make every tool strict, as today).
    static func registry(
        cloudModels: [CloudModel], tools: [ChatRequestBody.Tool]?, client: any HTTPClient = KWWKModelFactory.httpClient,
        manager: ModelManager = .shared, sessionID: String? = nil,
    ) async -> APIRegistry {
        let registry = APIRegistry()
        for cloud in cloudModels {
            let configuration = KWWKModelFactory.Configuration(cloud)
            let native = manager.kwwkNativeSubscriptionProvider(forModel: cloud.id, sessionID: sessionID, sendingThrough: client)
            let provider: any APIProvider
            if let missingMessage = manager.missingSecretMessage(forCloudModel: cloud.id) {
                provider = KWWKFailingProvider(
                    api: native?.model.api ?? configuration.api, message: missingMessage,
                    code: manager.subscriptionProblem(forModel: cloud.id).flatMap(SubscriptionRequestFailure.code(of:)),
                )
            } else if let native {
                provider = native.provider
            } else {
                do {
                    provider = try KWWKModelFactory.provider(
                        configuration, tools: tools,
                        client: manager.subscriptionRequestClient(forModel: cloud.id, sessionID: sessionID, sendingThrough: client) ?? client,
                    )
                } catch {
                    // An endpoint that makes no URL: the model fails with today's error when it is used, not before.
                    provider = KWWKFailingProvider(api: configuration.api, message: error.localizedDescription)
                }
            }
            await registry.register(provider, scope: configuration.providerScope)
        }
        for scope in ChatServiceBridgeProvider.Scope.allCases {
            await registry.register(ChatServiceBridgeProvider(scope: scope, manager: manager, definitions: tools), scope: scope.rawValue)
        }
        return registry
    }
}

/// A provider whose every request fails at once with one message, never retried.
struct KWWKFailingProvider: APIProvider {
    let api: String
    let message: String
    var code: String?

    func stream(model: KWWKAI.Model, context _: KWWKAI.Context, options _: StreamOptions?) -> AssistantMessageStream {
        let (stream, continuation) = AssistantMessageStream.makeStream()
        let failed = KWWKAI.AssistantMessage(
            content: [], api: api, provider: model.provider, model: model.id, stopReason: .error, errorMessage: message,
            failure: ProviderFailure(message: message, providerCode: code, shouldRetry: false),
        )
        continuation.push(.error(reason: .error, error: failed))
        continuation.end(failed)
        return stream
    }
}
