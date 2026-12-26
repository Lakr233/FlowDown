import Foundation

/// Hands out the access token for one request. Requests ask right before they go out and never keep one.
protocol SubscriptionTokenProviding: AnyObject, Sendable {
    /// A token that is still good for a while, renewed first when it is not. Throws a `SubscriptionError` when the person
    /// has to act, and the network's own error when it did not get through (the sign-in stays then).
    func accessToken(for accountID: String) async throws -> String

    /// For a request the provider answered with 401: another token than `rejected`, renewed when that one is still the
    /// current one. The request is sent once more with it, not again after that.
    func accessToken(for accountID: String, replacing rejected: String) async throws -> String

    func accessToken(for accountID: String, provider: SubscriptionProvider) async throws -> String
    func accessToken(for accountID: String, replacing rejected: String, provider: SubscriptionProvider) async throws -> String
}

extension SubscriptionTokenProviding {
    func accessToken(for accountID: String, provider _: SubscriptionProvider) async throws -> String {
        try await accessToken(for: accountID)
    }

    func accessToken(for accountID: String, replacing rejected: String, provider _: SubscriptionProvider) async throws -> String {
        try await accessToken(for: accountID, replacing: rejected)
    }
}
