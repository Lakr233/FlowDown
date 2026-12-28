import Foundation
import KWWKAI

/// What this device keeps of one account's sign-in. Only in its Keychain: never in a file, a log or an address.
struct SubscriptionCredential: Codable, Equatable, Sendable {
    struct Tokens: Codable, Equatable, Sendable {
        var access: String
        /// Good for one renewal, which brings the next one.
        var refresh: String?
        var expiresAt: Date
        var earliestRefreshAt: Date?
        var scopes: [String]

        /// Renewed a little early, so that no request leaves with a token that ends on the way.
        func needsRenewal(at now: Date = .now) -> Bool {
            guard now < expiresAt else { return true }
            if refresh == nil { return false }
            if let earliestRefreshAt, now < earliestRefreshAt { return false }
            return expiresAt.timeIntervalSince(now) < 5 * 60
        }
    }

    /// `nil` once the provider has ended the sign-in. What is left tells it who is signing in again.
    var tokens: Tokens?
    var idToken: String?
    /// The client the tokens were given to. It renews and revokes them, whatever the account's file says by now.
    var clientID: String
    var subject: String
    var savedAt: Date
    /// Which provider owns this credential. `nil` in older Keychain items resolves to `.chatGPT`.
    var provider: String?
    /// Raw `kwwk` OAuth credentials preserving provider-specific `extras` (proxy endpoint, device binding, DPoP key, etc.).
    var kwwkCredentials: OAuthCredentials?
    /// Exact `kwwk` store ID (e.g. `"anthropic"`, `"qoder-cn"`, `"kimi-coding-ai"`).
    var kwwkStoreID: String?

    var resolvedProvider: SubscriptionProvider {
        provider.flatMap(SubscriptionProvider.init(rawValue:)) ?? .chatGPT
    }

    /// From before ChatGPT moved to `kwwk`: good for the endpoints it was made for and for nothing else. It stays in use
    /// until the person signs in again.
    var isFormerChatGPTSignIn: Bool { resolvedProvider == .chatGPT && kwwkStoreID == nil }

    init(
        tokens: Tokens?,
        idToken: String?,
        clientID: String,
        subject: String,
        savedAt: Date,
        provider: String? = nil,
        kwwkCredentials: OAuthCredentials? = nil,
        kwwkStoreID: String? = nil,
    ) {
        self.tokens = tokens
        self.idToken = idToken
        self.clientID = clientID
        self.subject = subject
        self.savedAt = savedAt
        self.provider = provider
        self.kwwkCredentials = kwwkCredentials
        self.kwwkStoreID = kwwkStoreID
    }
}

extension SubscriptionCredential {
    init(_ answer: ChatGPTOAuthClient.Tokens, clientID: String, subject: String) {
        tokens = Tokens(
            access: answer.access, refresh: answer.refresh, expiresAt: answer.expiresAt,
            earliestRefreshAt: answer.earliestRefreshAt, scopes: answer.scopes ?? [],
        )
        idToken = answer.id
        self.clientID = clientID
        self.subject = subject
        savedAt = .now
        provider = SubscriptionProvider.chatGPT.rawValue
        kwwkCredentials = nil
        kwwkStoreID = nil
    }

    init(
        kwwk credentials: OAuthCredentials,
        provider: SubscriptionProvider,
        storeID: String,
        subject: String,
    ) {
        let expiresAt: Date = if credentials.expires == .max {
            .distantFuture
        } else if credentials.expires <= 0 {
            .distantPast
        } else {
            Date(timeIntervalSince1970: TimeInterval(credentials.expires) / 1000.0)
        }
        tokens = Tokens(
            access: credentials.access,
            refresh: credentials.refresh.isEmpty ? nil : credentials.refresh,
            expiresAt: expiresAt,
            earliestRefreshAt: nil,
            scopes: [],
        )
        idToken = nil
        clientID = ""
        self.subject = subject
        savedAt = .now
        self.provider = provider.rawValue
        kwwkCredentials = credentials
        kwwkStoreID = storeID
    }

    static func permanentToken(_ token: String, provider: SubscriptionProvider, subject: String, storeID: String? = nil) -> SubscriptionCredential {
        let kwwk: OAuthCredentials? = storeID.map { _ in OAuthCredentials(access: token, refresh: "", expires: .max, extras: [:]) }
        return SubscriptionCredential(
            tokens: Tokens(access: token, refresh: nil, expiresAt: .distantFuture, earliestRefreshAt: nil, scopes: []),
            idToken: nil,
            clientID: "",
            subject: subject,
            savedAt: .now,
            provider: provider.rawValue,
            kwwkCredentials: kwwk,
            kwwkStoreID: storeID,
        )
    }

    /// What a ChatGPT renewal leaves out stays as it was.
    func renewed(with answer: ChatGPTOAuthClient.Tokens) -> Self {
        var renewed = Self(answer, clientID: clientID, subject: subject)
        renewed.tokens?.refresh = answer.refresh ?? tokens?.refresh
        renewed.tokens?.scopes = answer.scopes ?? tokens?.scopes ?? []
        renewed.idToken = answer.id ?? idToken
        renewed.provider = provider ?? SubscriptionProvider.chatGPT.rawValue
        return renewed
    }

    /// Replaces the stored `kwwk` credentials after a refresh while preserving account metadata.
    func renewed(with kwwk: OAuthCredentials) -> Self {
        let storeID = kwwkStoreID ?? resolvedProvider.rawValue
        return Self(kwwk: kwwk, provider: resolvedProvider, storeID: storeID, subject: subject)
    }
}

extension SubscriptionCredential: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "SubscriptionCredential" }
    var debugDescription: String { description }
}

extension SubscriptionCredential.Tokens: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "SubscriptionCredential.Tokens" }
    var debugDescription: String { description }
}
