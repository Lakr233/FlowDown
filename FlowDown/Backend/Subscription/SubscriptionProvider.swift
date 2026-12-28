import CryptoKit
import Foundation
import Storage

/// FlowDown's own wire identity for subscription requests.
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
/// provider is one more row.
enum SubscriptionProvider: String, CaseIterable, Sendable {
    case chatGPT = "chatgpt"
    case claude = "anthropic"
    case githubCopilot = "github-copilot"
    case cursor = "cursor"
    case devin = "devin"
    case kiro = "kiro"
    case qoder = "qoder"
    case workBuddy = "workbuddy"
    case trae = "trae"
    case raccoon = "raccoon"
    case kimiCode = "kimi-code"
    case xai = "xai"
    case googleAIUltra = "google-ai-ultra"
    case zai = "zai"
    case openRouter = "openrouter"
    case openCodeGo = "opencode-go"
    case openCodeZen = "opencode"
    case fireworksNexus = "fireworks-nexus"

    /// The product's own name, the same in every language.
    var title: String {
        switch self {
        case .chatGPT: "ChatGPT"
        case .claude: "Claude"
        case .githubCopilot: "GitHub Copilot"
        case .cursor: "Cursor"
        case .devin: "Devin"
        case .kiro: "Kiro"
        case .qoder: "Qoder"
        case .workBuddy: "WorkBuddy"
        case .trae: "Trae"
        case .raccoon: "Raccoon"
        case .kimiCode: "Kimi Code"
        case .xai: "xAI Grok"
        case .googleAIUltra: "Google AI Ultra"
        case .zai: "Z.AI Coding Plan"
        case .openRouter: "OpenRouter"
        case .openCodeGo: "OpenCode Go"
        case .openCodeZen: "OpenCode Zen"
        case .fireworksNexus: "Fireworks Nexus"
        }
    }

    /// Backed by `kwwk`'s native OAuth/protocol providers rather than FlowDown's standalone OpenAI-wire clients.
    var isKWWKNative: Bool {
        switch self {
        case .openRouter, .openCodeGo: false
        default: true
        }
    }

    /// Uses short-lived access tokens renewed with a refresh token.
    var isRefreshingOAuth: Bool {
        switch self {
        case .chatGPT, .claude, .githubCopilot, .cursor, .kiro, .qoder, .workBuddy, .trae, .raccoon, .kimiCode, .xai, .googleAIUltra:
            true
        case .devin, .zai, .openRouter, .openCodeGo, .openCodeZen, .fireworksNexus:
            false
        }
    }

    /// Connects via a browser OAuth session (loopback callback, polling, or device verification).
    var isBrowserSignIn: Bool { !isTokenSignIn }

    /// Uses an RFC 8628 device code verified in the browser.
    var isDeviceCodeSignIn: Bool {
        switch self {
        case .githubCopilot, .kimiCode, .xai: true
        default: false
        }
    }

    /// Connects by pasting an authorization token from the provider's console.
    var isTokenSignIn: Bool {
        switch self {
        case .openCodeGo, .openCodeZen, .fireworksNexus: true
        default: false
        }
    }

    /// Offers a Global vs. China Mainland region selector at sign-in.
    var supportsRegionSelection: Bool {
        switch self {
        case .qoder, .workBuddy, .trae, .kimiCode, .zai: true
        default: false
        }
    }

    /// Has a remote token-revocation endpoint called on sign-out.
    var supportsRemoteRevocation: Bool { self == .chatGPT }

    /// Shows a one-time plan disclosure alert after the first sign-in on a device.
    var announcesPlanOnFirstSignIn: Bool { self == .chatGPT }

    /// Keeps the full model catalog in memory on demand and writes only user-enabled models to `.fdmm`.
    var usesOnDemandCatalog: Bool {
        switch self {
        case .openRouter, .cursor, .devin, .openCodeZen, .fireworksNexus: true
        default: false
        }
    }

    var defaultResponseFormat: CloudModel.ResponseFormat {
        switch self {
        case .chatGPT, .kimiCode: .responses
        default: .chatCompletions
        }
    }

    /// Static headers required on every request to this provider. Dynamic headers (like `x-opencode-session`) are
    /// added per request by `SubscriptionRequestClient`.
    var defaultRequestHeaders: [String: String] {
        switch self {
        case .openRouter:
            [
                "HTTP-Referer": SubscriptionIdentity.openRouterReferer,
                "X-OpenRouter-Title": SubscriptionIdentity.openRouterTitle,
                "X-OpenRouter-Categories": SubscriptionIdentity.openRouterCategories,
            ]
        case .kimiCode, .openCodeGo:
            ["User-Agent": SubscriptionIdentity.userAgent]
        default:
            [:]
        }
    }

    /// Host label shown next to the region selector when `supportsRegionSelection` is true.
    func regionHostLabel(for region: SubscriptionRegion) -> String {
        switch self {
        case .kimiCode:
            region == .china ? "kimi.com" : "kimi.ai"
        case .qoder:
            region == .china ? "qoder.cn" : "qoder.com"
        case .workBuddy:
            region == .china ? "codebuddy.cn" : "workbuddy.ai"
        case .trae:
            region == .china ? "trae.cn" : "trae.ai"
        case .zai:
            region == .china ? "bigmodel.cn" : "z.ai"
        default:
            region.hostLabel
        }
    }

    /// Where the person sees and limits what FlowDown may use.
    var usageURL: URL { usageURL(for: nil) }

    func usageURL(for account: ManagedModelFile.Account?) -> URL {
        let region = account?.region.flatMap(SubscriptionRegion.init(rawValue:)) ?? .defaultRegion
        switch self {
        case .chatGPT:
            return URL(string: "https://chatgpt.com/codex/settings/usage")!
        case .claude:
            return URL(string: "https://claude.ai/settings/usage")!
        case .githubCopilot:
            return URL(string: "https://github.com/settings/copilot")!
        case .cursor:
            return URL(string: "https://cursor.com/dashboard?tab=usage")!
        case .devin:
            return URL(string: "https://app.devin.ai/settings")!
        case .kiro:
            return URL(string: "https://app.kiro.dev")!
        case .qoder:
            return URL(string: region == .china ? "https://qoder.cn" : "https://qoder.com")!
        case .workBuddy:
            return URL(string: region == .china ? "https://www.codebuddy.cn" : "https://www.workbuddy.ai")!
        case .trae:
            return URL(string: region == .china ? "https://www.trae.cn" : "https://www.trae.ai")!
        case .raccoon:
            return URL(string: "https://xiaohuanxiong.com")!
        case .kimiCode:
            return region.consoleURL
        case .xai:
            return URL(string: "https://grok.com")!
        case .googleAIUltra:
            return URL(string: "https://one.google.com/ai")!
        case .zai:
            return URL(string: region == .china ? "https://bigmodel.cn/usercenter/proj-mgmt/apikeys" : "https://z.ai/manage-apikey/apikey-list")!
        case .openRouter:
            if let keyHash = account?.keyHash?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               let url = URL(string: "https://openrouter.ai/keys/\(keyHash)")
            {
                return url
            }
            return URL(string: "https://openrouter.ai/settings/keys")!
        case .openCodeGo, .openCodeZen:
            return URL(string: "https://opencode.ai/console")!
        case .fireworksNexus:
            return URL(string: "https://nexus.fireworks.ai")!
        }
    }

    func consoleURL(region: SubscriptionRegion? = nil) -> URL {
        switch self {
        case .openCodeGo, .openCodeZen:
            URL(string: "https://opencode.ai/console")!
        case .fireworksNexus:
            URL(string: "https://nexus.fireworks.ai")!
        default:
            usageURL(for: region.map { ManagedModelFile.Account(subject: "", email: "", clientID: "", region: $0.rawValue) })
        }
    }

    func consoleHostDisplay(region: SubscriptionRegion? = nil) -> String {
        switch self {
        case .chatGPT: "chatgpt.com/codex/settings/usage"
        case .openRouter: "openrouter.ai/settings/keys"
        case .kimiCode: (region ?? .defaultRegion).consoleHostDisplay
        case .openCodeGo, .openCodeZen: "opencode.ai/console"
        case .fireworksNexus: "nexus.fireworks.ai"
        default:
            consoleURL(region: region).host ?? title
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
