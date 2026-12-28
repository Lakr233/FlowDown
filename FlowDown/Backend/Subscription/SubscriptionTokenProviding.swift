import Foundation
import KWWKAI

/// Hands out the access token (or full `kwwk` OAuth credentials) for one request. Requests ask right before they go out
/// and never keep credentials in memory.
protocol SubscriptionTokenProviding: AnyObject, Sendable {
    /// A token that is still good for a while, renewed first when it is not. Throws a `SubscriptionError` when the person
    /// has to act, and the network's own error when it did not get through (the sign-in stays then).
    func accessToken(for accountID: String) async throws -> String

    /// For a request the provider answered with 401: another token than `rejected`, renewed when that one is still the
    /// current one. The request is sent once more with it, not again after that.
    func accessToken(for accountID: String, replacing rejected: String) async throws -> String

    func accessToken(for accountID: String, provider: SubscriptionProvider) async throws -> String
    func accessToken(for accountID: String, replacing rejected: String, provider: SubscriptionProvider) async throws -> String

    /// Full `kwwk` OAuth credentials (including provider-specific `extras`), refreshed when expiring.
    func kwwkCredentials(for accountID: String, provider: SubscriptionProvider) async throws -> OAuthCredentials
    /// Refreshes or expires `kwwk` OAuth credentials after an authentication rejection for `rejected` access token.
    func kwwkCredentials(for accountID: String, replacing rejected: String, provider: SubscriptionProvider) async throws -> OAuthCredentials
    /// Whether this account currently holds `kwwk` OAuth credentials on this device.
    func hasKWWKCredentials(for accountID: String) -> Bool
    /// Whether this device holds a sign-in from before ChatGPT moved to `kwwk`, expired ones included.
    func isFormerChatGPTSignIn(for accountID: String) -> Bool
}

extension SubscriptionTokenProviding {
    func accessToken(for accountID: String, provider _: SubscriptionProvider) async throws -> String {
        try await accessToken(for: accountID)
    }

    func accessToken(for accountID: String, replacing rejected: String, provider _: SubscriptionProvider) async throws -> String {
        try await accessToken(for: accountID, replacing: rejected)
    }

    func kwwkCredentials(for accountID: String, provider: SubscriptionProvider) async throws -> OAuthCredentials {
        let token = try await accessToken(for: accountID, provider: provider)
        return OAuthCredentials(access: token, refresh: "", expires: .max, extras: [:])
    }

    func kwwkCredentials(for accountID: String, replacing rejected: String, provider: SubscriptionProvider) async throws -> OAuthCredentials {
        let token = try await accessToken(for: accountID, replacing: rejected, provider: provider)
        return OAuthCredentials(access: token, refresh: "", expires: .max, extras: [:])
    }

    func hasKWWKCredentials(for _: String) -> Bool { false }
    func isFormerChatGPTSignIn(for _: String) -> Bool { false }

    /// Whether `kwwk` carries the requests of this account. Older sign-ins of two providers stay with the client they were
    /// made with.
    func usesKWWK(for accountID: String, provider: SubscriptionProvider) -> Bool {
        switch provider {
        case .chatGPT: !isFormerChatGPTSignIn(for: accountID)
        case .kimiCode: hasKWWKCredentials(for: accountID)
        default: provider.isKWWKNative
        }
    }
}
