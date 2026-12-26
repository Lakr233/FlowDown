@testable import FlowDown
import Foundation
import Security
import Testing

@Suite(.serialized)
struct SubscriptionCredentialStoreTests {
    private static func credential(_ mark: String) -> SubscriptionCredential {
        SubscriptionCredential(
            tokens: .init(access: "access-\(mark)", refresh: "refresh-\(mark)", expiresAt: .now, earliestRefreshAt: .now, scopes: ["a", "b"]),
            idToken: "id-\(mark)", clientID: "oaiapp_1", subject: "user-1", savedAt: .now,
        )
    }

    @Test(.enabled(if: MCPOAuthTests.keychainIsWritable, "The unsigned test host has no keychain entitlement."))
    func theKeychainKeepsItOnThisDevice() throws {
        let store = SubscriptionCredentialKeychainStore(service: "wiki.qaq.flow.subscription.tests.\(UUID().uuidString)")
        let other = SubscriptionCredentialKeychainStore(service: "wiki.qaq.flow.subscription.tests.\(UUID().uuidString)")
        defer {
            store.removeEverything()
            other.removeEverything()
        }
        let id = UUID().uuidString
        #expect(try store.credential(for: id) == nil && store.accountIDs().isEmpty && store.hostID() == nil)

        let first = Self.credential("1"), second = Self.credential("2")
        try store.save(first, for: id)
        try store.save(first, for: "other")
        try other.save(first, for: id)
        try store.save(second, for: id.lowercased())
        #expect(try store.credential(for: id) == second && store.credential(for: "OTHER") == first)
        #expect(try store.accountIDs() == [id.lowercased(), "other"])

        let attributes = try #require(try store.attributes(of: id))
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect((attributes[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue != true)

        let hostID = try store.hostIDForSignIn()
        #expect(try store.hostIDForSignIn() == hostID && other.hostID() == nil)
        try store.removeCredential(for: id)
        try store.removeCredential(for: id)
        #expect(try store.credential(for: id) == nil && store.accountIDs() == ["other"] && store.hostID() == hostID)

        #expect(store.removeEverything() && store.removeEverything())
        #expect(try store.accountIDs().isEmpty && store.hostID() == nil && other.credential(for: id) == first)
    }

    @Test
    func theAppsOwnServiceIsNotSharedWithTheMCPSignIns() {
        #expect(SubscriptionCredentialKeychainStore.shared.service == "wiki.qaq.flow.subscription")
        #expect(SubscriptionCredentialKeychainStore.shared.service != MCPOAuthKeychainStore.shared.service)
    }

    @Test
    func openAIsAddresses() {
        let endpoints = ChatGPTOAuthClient.Endpoints()
        #expect(endpoints.issuer == "https://auth.openai.com" && endpoints.resource == "https://api.openai.com/v1")
        #expect([endpoints.authorize, endpoints.token, endpoints.revoke, endpoints.keys, endpoints.models].map(\.absoluteString) == [
            "https://auth.openai.com/api/accounts/authorize", "https://auth.openai.com/api/accounts/oauth/token",
            "https://auth.openai.com/api/accounts/oauth/revoke", "https://auth.openai.com/.well-known/jwks.json", "https://api.openai.com/v1/models",
        ])
    }
}
