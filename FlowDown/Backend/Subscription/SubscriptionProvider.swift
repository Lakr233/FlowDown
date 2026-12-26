import CryptoKit
import Foundation
import Storage

/// FlowDown's own wire identity for subscription requests. Never spoofs any other client.
enum SubscriptionIdentity {
    static var shortVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? "6.0.4"
    }

    static var userAgent: String { "FlowDown/\(shortVersion)" }
    static let openRouterReferer = "https://flowdown.ai"
    static let openRouterTitle = "FlowDown"
    static let openRouterCategories = "general-chat,personal-agent"
    static let openCodeSessionHeader = "x-opencode-session"

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A subscription people already pay for that FlowDown can sign in to. Menus and pages list `allCases`: one more
/// provider is one more row. Each one is here because its terms allow it.
enum SubscriptionProvider: String, CaseIterable, Sendable {
    case chatGPT = "chatgpt"
    case openRouter = "openrouter"
    case kimiCode = "kimi-code"
    case openCodeGo = "opencode-go"

    /// The product's own name, the same in every language.
    var title: String {
        switch self {
        case .chatGPT: "ChatGPT"
        case .openRouter: "OpenRouter"
        case .kimiCode: "Kimi Code"
        case .openCodeGo: "OpenCode Go"
        }
    }

    /// Uses short-lived access tokens renewed with a rotating refresh token.
    var isRefreshingOAuth: Bool { self == .chatGPT }
    /// Connects via a browser OAuth session (`ASWebAuthenticationSession` + loopback callback).
    var isBrowserSignIn: Bool { self == .chatGPT || self == .openRouter }
    /// Connects by pasting an authorization token from the provider's console.
    var isTokenSignIn: Bool { self == .kimiCode || self == .openCodeGo }
    /// Has a remote token-revocation endpoint called on sign-out.
    var supportsRemoteRevocation: Bool { self == .chatGPT }
    /// Shows a one-time plan disclosure alert after the first sign-in on a device.
    var announcesPlanOnFirstSignIn: Bool { self == .chatGPT }
    /// Keeps the full model catalog in memory on demand and writes only user-enabled models to `.fdmm`.
    var usesOnDemandCatalog: Bool { self == .openRouter }

    var defaultResponseFormat: CloudModel.ResponseFormat {
        switch self {
        case .chatGPT, .kimiCode: .responses
        case .openRouter, .openCodeGo: .chatCompletions
        }
    }

    /// Static headers required on every request to this provider. Dynamic headers (like `x-opencode-session`) are
    /// added per request by `SubscriptionRequestClient`.
    var defaultRequestHeaders: [String: String] {
        switch self {
        case .chatGPT:
            [:]
        case .openRouter:
            [
                "HTTP-Referer": SubscriptionIdentity.openRouterReferer,
                "X-OpenRouter-Title": SubscriptionIdentity.openRouterTitle,
                "X-OpenRouter-Categories": SubscriptionIdentity.openRouterCategories,
            ]
        case .kimiCode, .openCodeGo:
            ["User-Agent": SubscriptionIdentity.userAgent]
        }
    }

    /// Where the person sees and limits what FlowDown may use.
    var usageURL: URL { usageURL(for: nil) }

    func usageURL(for account: ManagedModelFile.Account?) -> URL {
        switch self {
        case .chatGPT:
            URL(string: "https://chatgpt.com/settings/usage")!
        case .openRouter:
            if let keyHash = account?.keyHash?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               let url = URL(string: "https://openrouter.ai/keys/\(keyHash)")
            {
                url
            } else {
                URL(string: "https://openrouter.ai/settings/keys")!
            }
        case .kimiCode:
            (account?.region.flatMap(KimiCodeRegion.init(rawValue:)) ?? .defaultRegion).consoleURL
        case .openCodeGo:
            URL(string: "https://opencode.ai/console")!
        }
    }

    func consoleURL(region: KimiCodeRegion? = nil) -> URL {
        switch self {
        case .chatGPT: URL(string: "https://chatgpt.com/settings/usage")!
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")!
        case .kimiCode: (region ?? .defaultRegion).consoleURL
        case .openCodeGo: URL(string: "https://opencode.ai/console")!
        }
    }

    func consoleHostDisplay(region: KimiCodeRegion? = nil) -> String {
        switch self {
        case .chatGPT: "chatgpt.com/settings/usage"
        case .openRouter: "openrouter.ai/settings/keys"
        case .kimiCode: (region ?? .defaultRegion).consoleHostDisplay
        case .openCodeGo: "opencode.ai/console"
        }
    }
}

/// The id a model of a subscription has everywhere in FlowDown (default model, conversations, Shortcuts). It is made of
/// what every device knows, so it is the same on each of them, after signing in again and after a new model list.
struct SubscriptionModelID: Hashable, Sendable {
    static let prefix = "fdmm."

    let accountID: String
    let modelIdentifier: String

    init(accountID: String, modelIdentifier: String) {
        self.accountID = accountID
        self.modelIdentifier = modelIdentifier
    }

    init?(_ id: String) {
        guard id.lowercased().hasPrefix(Self.prefix) else { return nil }
        let parts = id.dropFirst(Self.prefix.count).split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        self.init(accountID: String(parts[0]), modelIdentifier: String(parts[1]))
    }

    var id: String { "\(Self.prefix)\(accountID).\(modelIdentifier)" }
}
