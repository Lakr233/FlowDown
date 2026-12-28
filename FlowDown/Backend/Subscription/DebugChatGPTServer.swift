#if DEBUG
    import Foundation

    /// Stands in for OpenAI, to try a subscription without an account: with
    /// `FLOWDOWN_DEBUG_CHATGPT_SERVER=http://localhost:8765` everything that would go to OpenAI goes there. Its sign-ins
    /// have a place of their own, so none of them is ever sent to the real server.
    enum DebugChatGPTServer {
        static let url = ProcessInfo.processInfo.environment["FLOWDOWN_DEBUG_CHATGPT_SERVER"].flatMap(URL.init(string:))

        static func endpoints(at url: URL) -> ChatGPTOAuthClient.Endpoints {
            var endpoints = ChatGPTOAuthClient.Endpoints()
            endpoints.token = url.appending(path: "token")
            endpoints.revoke = url.appending(path: "revoke")
            endpoints.revokeCodex = url.appending(path: "revoke")
            return endpoints
        }

        /// `kwwk` has OpenAI's addresses built in: the same path at the stand-in.
        static func address(for address: URL) -> URL {
            guard let url, address.host == "auth.openai.com" || address.host == "chatgpt.com",
                  var components = URLComponents(url: address, resolvingAgainstBaseURL: false)
            else { return address }
            (components.scheme, components.host, components.port) = (url.scheme, url.host, url.port)
            return components.url ?? address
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
