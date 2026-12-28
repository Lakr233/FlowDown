#if DEBUG
    import Foundation

    /// Stands in for OpenAI, to try a subscription without an account: with
    /// `FLOWDOWN_DEBUG_CHATGPT_SERVER=http://localhost:8765` everything that would go to OpenAI goes there. Its sign-ins
    /// have a place of their own, so none of them is ever sent to the real server.
    enum DebugChatGPTServer {
        static let url = ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_CHATGPT_SERVER"].flatMap(URL.init(string:))

        static func endpoints(at url: URL) -> ChatGPTOAuthClient.Endpoints {
            var endpoints = ChatGPTOAuthClient.Endpoints()
            endpoints.authorize = url.appending(path: "authorize")
            endpoints.token = url.appending(path: "token")
            endpoints.revoke = url.appending(path: "revoke")
            endpoints.keys = url.appending(path: "keys")
            endpoints.models = url.appending(path: "v1/models")
            return endpoints
        }

        static let credentials: SubscriptionCredentialKeychainStore = {
            let groups = SubscriptionCredentialKeychainStore.resolvedAccessGroups(
                bundle: .main,
                canMigrateFromLegacy: SubscriptionCredentialKeychainStore.defaultCanMigrateFromLegacy,
            )
            return SubscriptionCredentialKeychainStore(
                service: "wiki.qaq.flow.subscription.debug",
                accessGroup: groups.shared,
                legacyAccessGroup: groups.legacy,
                canMigrateFromLegacy: SubscriptionCredentialKeychainStore.defaultCanMigrateFromLegacy,
            )
        }()
    }

    /// Optional per-provider local test server overrides for end-to-end testing without live accounts.
    enum DebugSubscriptionServer {
        static let openRouterURL = ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_OPENROUTER_SERVER"].flatMap(URL.init(string:))
        static let kimiCodeURL = ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_KIMI_CODE_SERVER"].flatMap(URL.init(string:))
        static let openCodeGoURL = ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_OPENCODE_GO_SERVER"].flatMap(URL.init(string:))

        static var hasAnyOverride: Bool {
            DebugChatGPTServer.url != nil || openRouterURL != nil || kimiCodeURL != nil || openCodeGoURL != nil
        }
    }
#endif
