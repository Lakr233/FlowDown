import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import os
@testable import Storage
import Testing
import UIKit

@Suite(.serialized, .globalAppState)
struct KWWKSubscriptionProvidersTests {
    // MARK: Completeness & Catalog Mapping

    @Test
    func `every kwwk OAuthSubscription plus coding plans is wired into SubscriptionProvider and Storage`() {
        var coveredStoreIDs: Set<String> = []
        for provider in SubscriptionProvider.allCases {
            #expect(FilesManagedModelFile.isKnownProvider(provider.rawValue), "FilesManagedModelFile missing \(provider.rawValue)")
            #expect(FilesManagedModelFile.providerDisplayName(for: provider.rawValue) == provider.title)
            if provider.supportsRegionSelection {
                for region in SubscriptionRegion.allCases {
                    if let storeID = KWWKSubscriptionCatalog.storeID(for: provider, region: region) {
                        coveredStoreIDs.insert(storeID)
                    }
                }
            } else if let storeID = KWWKSubscriptionCatalog.storeID(for: provider, region: nil) {
                coveredStoreIDs.insert(storeID)
            }
        }
        // OpenRouter is wired via FlowDown's standalone PKCE flow rather than kwwk storeID.
        coveredStoreIDs.insert("openrouter")

        let expectedOAuth = Set(OAuthSubscriptions.providers.map(\.id))
        let missing = expectedOAuth.subtracting(coveredStoreIDs)
        #expect(missing.isEmpty, "Missing kwwk OAuthSubscriptions in FlowDown: \(missing.sorted())")
        #expect(coveredStoreIDs.contains("opencode"))
        #expect(coveredStoreIDs.contains(FireworksNexus.providerId))
    }

    @Test
    func `kwwkModel resolves native API wire and strips audio input for every kwwk-native provider`() {
        let expectedAPIs: [(SubscriptionProvider, SubscriptionRegion?, String, String)] = [
            (.chatGPT, nil, "gpt-6.1-sol", "chatgpt-codex"),
            (.claude, nil, "claude-opus-4-8", "anthropic-messages"),
            (.githubCopilot, nil, "gpt-5.5", "openai-completions"),
            (.githubCopilot, nil, "claude-opus-4.8", "anthropic-messages"),
            (.cursor, nil, "default", "cursor-agent"),
            (.devin, nil, DevinModels.defaultModelId, "devin-agent"),
            (.kiro, nil, KiroModels.defaultModelId, KiroModels.api),
            (.qoder, .global, QoderModels.defaultModelId, "qoder-chat"),
            (.qoder, .china, QoderModels.defaultModelId, "qoder-chat"),
            (.workBuddy, .global, "default-model", "openai-completions"),
            (.workBuddy, .china, "auto", "openai-completions"),
            (.trae, .global, TraeModels.defaultModelId, "openai-completions"),
            (.trae, .china, TraeModels.defaultModelId, "openai-completions"),
            (.raccoon, nil, RaccoonModels.defaultModelId, "openai-completions"),
            (.kimiCode, .global, "kimi-for-coding", "anthropic-messages"),
            (.kimiCode, .china, "kimi-for-coding", "anthropic-messages"),
            (.xai, nil, "grok-4.3", "openai-completions"),
            (.googleAIUltra, nil, "gemini-4-hydrogen", GoogleInteractionsProvider.apiName),
            (.zai, .global, "glm-5.3", "openai-completions"),
            (.zai, .china, "glm-5.3", "openai-completions"),
            (.openCodeZen, nil, OpenCodePlan.zen.defaultModel, "anthropic-messages"),
            (.fireworksNexus, nil, FireworksNexus.defaultModelId, "anthropic-messages"),
        ]
        for (provider, region, modelID, expectedAPI) in expectedAPIs {
            let scope = "fd.test.\(provider.rawValue)"
            let model = KWWKSubscriptionCatalog.kwwkModel(
                identifier: modelID,
                provider: provider,
                region: region,
                providerScope: scope,
            )
            #expect(model.provider == scope)
            #expect(model.id == modelID)
            #expect(model.api == expectedAPI, "\(provider.rawValue) \(modelID) expected api \(expectedAPI), got \(model.api)")
            #expect(!model.input.contains(.audio))
            #expect(!model.input.isEmpty)
        }
    }

    // MARK: Credential Storage & Refresh

    @Test
    func `SubscriptionCredential round-trips kwwk OAuthCredentials including provider extras`() throws {
        let original = OAuthCredentials(
            access: "acc-1",
            refresh: "ref-1",
            expires: 2_000_000_000_000,
            extras: [
                "endpoint": .string("https://api.business.githubcopilot.com"),
                "deviceId": .string("dev-42"),
            ],
        )
        let credential = SubscriptionCredential(
            kwwk: original,
            provider: .githubCopilot,
            storeID: "github-copilot",
            subject: "octocat",
        )
        let data = try JSONEncoder().encode(credential)
        let decoded = try JSONDecoder().decode(SubscriptionCredential.self, from: data)
        #expect(decoded.resolvedProvider == .githubCopilot)
        #expect(decoded.kwwkStoreID == "github-copilot")
        #expect(decoded.kwwkCredentials == original)
        #expect(decoded.tokens?.access == "acc-1")
        #expect(decoded.tokens?.refresh == "ref-1")
    }

    @Test
    func `SubscriptionSessions refreshes expiring kwwk credentials and marks rejected grants expired`() async throws {
        final class FakeRefresher: OAuthProvider, @unchecked Sendable {
            let id = "anthropic"
            let name = "Anthropic"
            let lock = OSAllocatedUnfairLock<Result<OAuthCredentials, Error>>(
                initialState: .success(OAuthCredentials(
                    access: "new-access",
                    refresh: "new-refresh",
                    expires: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
                    extras: ["email": .string("user@example.com")],
                )),
            )
            let calls = OSAllocatedUnfairLock(initialState: 0)

            func refresh(_: OAuthCredentials, using _: any HTTPClient) async throws -> OAuthCredentials {
                calls.withLock { $0 += 1 }
                return try lock.withLock { try $0.get() }
            }
        }

        let store = SubscriptionCredentialMemoryStore()
        let refresher = FakeRefresher()
        let sessions = SubscriptionSessions(
            store: store,
            kwwkRefresherFactory: { storeID, _ in storeID == "anthropic" ? refresher : nil },
        )

        let expiring = OAuthCredentials(
            access: "old-access",
            refresh: "old-refresh",
            expires: Int64(Date().addingTimeInterval(60).timeIntervalSince1970 * 1000),
            extras: ["email": .string("user@example.com")],
        )
        try sessions.adopt(
            SubscriptionCredential(kwwk: expiring, provider: .claude, storeID: "anthropic", subject: "user@example.com"),
            for: "acc-claude",
        )

        let refreshed = try await sessions.kwwkCredentials(for: "acc-claude", provider: .claude)
        #expect(refreshed.access == "new-access")
        #expect(refreshed.refresh == "new-refresh")
        #expect(refresher.calls.withLock { $0 } == 1)
        #expect(sessions.state(for: "acc-claude") == .signedIn)

        // Rejected refresh marks the session expired and clears tokens.
        refresher.lock.withLock {
            $0 = .failure(OAuthRefreshError(providerId: "anthropic", kind: .rejected, status: 401, detail: "invalid_grant"))
        }
        await #expect(throws: SubscriptionError.signInExpired(.claude)) {
            _ = try await sessions.kwwkCredentials(for: "acc-claude", replacing: "new-access", provider: .claude)
        }
        #expect(sessions.state(for: "acc-claude") == .expired)
    }

    // MARK: KWWK Sign-In Flow

    @Test
    func `SubscriptionSignIn runs kwwk OAuth login with region mapping and device-code callback`() async throws {
        let store = SubscriptionCredentialMemoryStore()
        let sessions = SubscriptionSessions(store: store)
        let recorded = OSAllocatedUnfairLock<(storeID: String?, hadKimiIdentity: Bool, receivedCode: String?)>(
            initialState: (nil, false, nil),
        )
        let signIn = SubscriptionSignIn(
            sessions: sessions,
            presenter: ChatGPTTestBrowser { _ in },
            notifications: NotificationCenter(),
            kwwkLogin: { storeID, callbacks, kimiIdentity, _ in
                recorded.withLock {
                    $0.storeID = storeID
                    $0.hadKimiIdentity = kimiIdentity != nil
                }
                await callbacks.onDeviceCode?(OAuthLogin.DeviceCode(
                    code: "ABCD-1234",
                    verificationURL: URL(string: "https://example.com/verify")!,
                    pageHoldsCode: true,
                ))
                return OAuthCredentials(
                    access: "kimi-access",
                    refresh: "kimi-refresh",
                    expires: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
                    extras: ["deviceId": .string(kimiIdentity?.deviceId ?? "")],
                )
            },
        )

        let outcome = try await signIn.signIn(
            to: .kimiCode,
            region: .china,
            onDeviceCode: { code in recorded.withLock { $0.receivedCode = code.code } },
            .newAccount { _ in "acc-kimi-cn" },
        )
        let snapshot = recorded.withLock { $0 }
        #expect(snapshot.storeID == KimiSite.china.id)
        #expect(snapshot.hadKimiIdentity)
        #expect(snapshot.receivedCode == "ABCD-1234")
        #expect(outcome.accountID == "acc-kimi-cn")
        #expect(outcome.account.region == SubscriptionRegion.china.rawValue)
        #expect(sessions.hasKWWKCredentials(for: "acc-kimi-cn"))
        let models = try outcome.models.get()
        #expect(!models.isEmpty)
    }

    // MARK: Network.framework Loopback Listener

    @Test(.timeLimit(.minutes(1)))
    func `KWWKLoopbackListener handles CORS preflight and browser redirect callbacks on ephemeral ports`() async throws {
        let listener = KWWKLoopbackListener(host: "127.0.0.1", port: 0, path: "/callback")
        defer { listener.stop() }
        try await listener.listen()
        let callbackURL = try #require(URL(string: listener.redirectURI))
        #expect((callbackURL.port ?? 0) > 0)

        // OPTIONS preflight returns 204 with CORS headers and leaves the listener active.
        var preflight = URLRequest(url: callbackURL)
        preflight.httpMethod = "OPTIONS"
        let (_, preflightResp) = try await URLSession.shared.data(for: preflight)
        let preflightHTTP = try #require(preflightResp as? HTTPURLResponse)
        #expect(preflightHTTP.statusCode == 204)
        #expect(preflightHTTP.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")

        // Deliver a CORS callback with code & state.
        let waiter = Task { try await listener.waitForCallback() }
        var deliver = URLRequest(url: URL(string: "\(listener.redirectURI)?code=xyz&state=s1")!)
        deliver.setValue("https://example.com", forHTTPHeaderField: "Origin")
        let (_, deliverResp) = try await URLSession.shared.data(for: deliver)
        let deliverHTTP = try #require(deliverResp as? HTTPURLResponse)
        #expect(deliverHTTP.statusCode == 200)

        let params = try await waiter.value
        #expect(params["code"] == "xyz")
        #expect(params["state"] == "s1")
    }

    // MARK: Native Provider Routing & Auxiliary ChatService Adapter

    @Test
    func `KWWKSubscriptionAPIProvider retries once on 401 and streams through KWWKChatServiceAdapter`() async throws {
        final class FakeXaiHTTP: HTTPClient, @unchecked Sendable {
            let calls = OSAllocatedUnfairLock<[String]>(initialState: [])

            func stream(
                url: URL,
                method _: String,
                headers: [String: String],
                body _: Data?,
                cancellation _: CancellationHandle?,
            ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
                let auth = headers.first { $0.key.caseInsensitiveCompare("authorization") == .orderedSame }?.value ?? ""
                let count = calls.withLock { list -> Int in
                    list.append(auth)
                    return list.count
                }
                if count == 1 {
                    let resp = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    let data = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(#"{"error":{"message":"expired"}}"#.utf8))
                        cont.finish()
                    }
                    return (resp, data)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["content-type": "text/event-stream"])!
                let sse = """
                data: {"id":"1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello from Grok"},"finish_reason":null}]}

                data: {"id":"1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

                data: [DONE]

                """
                let data = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return (resp, data)
            }
        }

        final class RotatingTokens: SubscriptionTokenProviding, @unchecked Sendable {
            func accessToken(for _: String) async throws -> String { "tok-1" }
            func accessToken(for _: String, replacing _: String) async throws -> String { "tok-2" }
            func kwwkCredentials(for _: String, provider _: SubscriptionProvider) async throws -> OAuthCredentials {
                OAuthCredentials(access: "tok-1", refresh: "ref-1", expires: .max)
            }
            func kwwkCredentials(for _: String, replacing _: String, provider _: SubscriptionProvider) async throws -> OAuthCredentials {
                OAuthCredentials(access: "tok-2", refresh: "ref-2", expires: .max)
            }
            func hasKWWKCredentials(for _: String) -> Bool { true }
        }

        let http = FakeXaiHTTP()
        let model = KWWKSubscriptionCatalog.kwwkModel(
            identifier: "grok-4.3",
            provider: .xai,
            region: nil,
            providerScope: "fd.xai.test",
        )
        let provider = KWWKSubscriptionAPIProvider(
            api: model.api,
            accountID: "acc-xai",
            provider: .xai,
            region: nil,
            sessionID: "sess-1",
            tokens: RotatingTokens(),
            httpClient: http,
        )
        let adapter = KWWKChatServiceAdapter(model: model, provider: provider)
        let response = try await adapter.chat(body: .init(messages: [.user(content: .text("Hi"))]))
        #expect(response.text == "Hello from Grok")
        #expect(http.calls.withLock { $0 } == ["Bearer tok-1", "Bearer tok-2"])
    }

    // MARK: Sign-In UI Smoke Test Across All 18 Providers

    @Test @MainActor
    func `SubscriptionSignInController renders cleanly for all 18 providers`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        for provider in SubscriptionProvider.allCases {
            let controller = SubscriptionSignInController(provider: provider)
            controller.loadViewIfNeeded()
            #expect(controller.title == provider.title)
            #expect((controller.regionRow != nil) == provider.supportsRegionSelection, "\(provider.rawValue) regionRow mismatch")
            #expect((controller.tokenTextField != nil) == provider.isTokenSignIn, "\(provider.rawValue) tokenTextField mismatch")
            #expect(controller.actionBar.primaryButton.isEnabled == !provider.isTokenSignIn, "\(provider.rawValue) button state mismatch")
        }
    }
}
