@testable import FlowDown
import Foundation
import MCP
import os
import Security
import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct MCPOAuthTests {
    private struct OAuthEnv {
        let backend: MCPOAuthTestServer
        let store: MCPOAuthMemoryStore
        let presenter: MCPOAuthStubPresenter
        let manager: MCPOAuthManager
        let server: ModelContextServer

        func connection() -> MCPConnection { MCPConnection(config: server) { try $0.createTransport(oauth: manager) } }

        func connectOnce() async throws {
            let connected = connection()
            try await connected.connect()
            connected.disconnect()
        }

        func withServiceServer(name: String? = nil, _ body: (MCPService, ModelContextServer) async throws -> Void) async throws {
            try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
            let service = MCPService.shared
            let original = service.oauth
            service.oauth = manager
            let created = service.create {
                if let name { $0.update(\.name, to: name) }
                $0.update(\.endpoint, to: backend.endpoint.absoluteString)
                $0.update(\.isEnabled, to: false)
            }
            defer {
                service.remove(created.id)
                service.oauth = original
            }
            try await body(service, created)
        }

        @discardableResult
        func seed(serverID: ModelContextServer.ID? = nil, accessToken: String, expiresAt: Date?, scopes: [String] = []) -> MCPOAuthTokenRecord {
            let id = serverID ?? server.id
            backend.registerClient("existing-client")
            let issued = backend.issueTokens()
            store.setClient(.init(clientID: "existing-client", clientSecret: nil, tokenEndpointAuthMethod: "none", source: .dynamic, issuer: backend.issuer.absoluteString, endpoint: backend.endpoint.absoluteString), for: id)
            let record = MCPOAuthTokenRecord(
                endpoint: backend.endpoint.absoluteString, resource: backend.endpoint.absoluteString, issuer: backend.issuer.absoluteString,
                accessToken: accessToken, refreshToken: issued.refresh, expiresAt: expiresAt, scopes: scopes, clientID: "existing-client", tokenEndpoint: "https://\(backend.authHost)/token",
            )
            store.setTokens(record, for: id)
            return record
        }
    }

    private func makeEnv(options: MCPOAuthTestServer.Options = .init(), failsTokenWrites: Bool = false, header: String = "", overrideURL: URL? = nil) -> OAuthEnv {
        let backend = MCPOAuthTestServer(options: options)
        let store = MCPOAuthMemoryStore(failsTokenWrites: failsTokenWrites)
        let presenter = MCPOAuthStubPresenter(server: backend, overrideURL: overrideURL)
        let manager = MCPOAuthManager(store: store, presenter: presenter, configureSession: { MCPOAuthStubProtocol.configure($0) })
        let server = ModelContextServer(name: "OAuth MCP", endpoint: backend.endpoint.absoluteString)
        server.update(\.header, to: header)
        return OAuthEnv(backend: backend, store: store, presenter: presenter, manager: manager, server: server)
    }

    @Test(.timeLimit(.minutes(1)))
    func unauthenticatedConnect_andTestConnection401_failPromptlyWithSignInRequired() async throws {
        let env = makeEnv()
        let connection = env.connection()
        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: (any Error).self) { try await connection.connect() }
        #expect(clock.now - started < .seconds(10) && !connection.isConnected && env.manager.state(for: env.server.id) == .signInRequired)
        #expect(env.presenter.presentCount == 0 && env.backend.count("/register") == 0 && env.backend.count("/token") == 0)

        let svcEnv = makeEnv()
        try await svcEnv.withServiceServer(name: "OAuth Test MCP") { service, server in
            let completions = OSAllocatedUnfairLock(initialState: 0)
            let result: Result<String, Swift.Error> = await withCheckedContinuation { cont in
                service.testConnection(serverID: server.id) { result in
                    completions.withLock { $0 += 1 }
                    cont.resume(returning: result)
                }
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(completions.withLock { $0 } == 1)
            guard case let .failure(error) = result else {
                Issue.record("expected failure")
                return
            }
            #expect(error as? FlowDown.MCPError == .signInRequired(server.displayName))
            #expect(svcEnv.presenter.presentCount == 0 && svcEnv.backend.count("/register") == 0)
            #expect(await !MCPTest.isCommitted(server.id, in: service))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func signIn_registersAuthorizesWithPKCEConnectsAndHandlesFailureModes() async throws {
        let env = makeEnv()
        await #expect(throws: (any Error).self) { try await env.connection().connect() }
        #expect(env.manager.state(for: env.server.id) == .signInRequired)

        try await env.manager.signIn(server: env.server)
        #expect(env.presenter.presentCount == 1 && env.backend.count("/register") == 1 && env.manager.state(for: env.server.id) == .signedIn)

        let authorize = try #require(env.backend.state.withLock { $0.authorizeQueries.first })
        #expect(authorize["resource"] == env.backend.endpoint.absoluteString && authorize["redirect_uri"] == "flowdown://mcp-oauth/callback" && authorize["code_challenge_method"] == "S256" && authorize["scope"] == "mcp:tools")
        let tokenReq = try #require(env.backend.state.withLock { $0.tokenRequests.first })
        #expect(tokenReq["grant_type"] == "authorization_code" && tokenReq["resource"] == env.backend.endpoint.absoluteString && tokenReq["code_verifier"] != nil)

        let tokens = try #require(env.store.tokens(for: env.server.id))
        #expect(tokens.endpoint == env.backend.endpoint.absoluteString && tokens.refreshToken != nil && env.store.client(for: env.server.id)?.source == .dynamic)

        let connected = env.connection()
        try await connected.connect()
        defer { connected.disconnect() }
        #expect(try await connected.listToolInfos(serverID: env.server.id, serverName: "oauth").map(\.name) == ["whoami"])
        #expect(env.backend.state.withLock { $0.authorizationHeaders.last } == "Bearer \(tokens.accessToken)")
        try await env.manager.signIn(server: env.server)
        #expect(env.backend.count("/register") == 1)

        let keychainFail = makeEnv(failsTokenWrites: true)
        await #expect(throws: MCPOAuthError.keychainUnavailable) { try await keychainFail.manager.signIn(server: keychainFail.server) }
        #expect(keychainFail.manager.state(for: keychainFail.server.id) != .signedIn && keychainFail.store.tokens(for: keychainFail.server.id) == nil)

        let noPKCE = makeEnv(options: .init(pkce: false))
        await #expect(throws: MCPOAuthError.pkceUnsupported) { try await noPKCE.manager.signIn(server: noPKCE.server) }
        #expect(noPKCE.presenter.presentCount == 0 && noPKCE.backend.count("/register") == 0)

        let plain401 = makeEnv(options: .init(advertiseOAuth: false))
        await #expect(throws: (any Error).self) { try await plain401.connection().connect() }
        guard case .unsupported = plain401.manager.state(for: plain401.server.id) else {
            Issue.record("expected unsupported, got \(plain401.manager.state(for: plain401.server.id))")
            return
        }

        let forged = makeEnv(overrideURL: URL(string: "flowdown://mcp-oauth/callback?code=forged&state=wrong")!)
        await #expect(throws: (any Error).self) { try await forged.manager.signIn(server: forged.server) }
        #expect(forged.backend.count("/token") == 0 && forged.store.tokens(for: forged.server.id) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func expiredRevokedAndConcurrentTokens_refreshCleanly() async throws {
        let expired = makeEnv()
        expired.seed(accessToken: "expired-token", expiresAt: .now.addingTimeInterval(-60), scopes: ["mcp:tools"])
        try await expired.connectOnce()
        let refresh = try #require(expired.backend.state.withLock { $0.tokenRequests.first })
        #expect(expired.presenter.presentCount == 0 && refresh["grant_type"] == "refresh_token" && refresh["resource"] == expired.backend.endpoint.absoluteString && expired.store.tokens(for: expired.server.id)?.accessToken != "expired-token")

        let revoked = makeEnv()
        revoked.seed(accessToken: "revoked-token", expiresAt: .now.addingTimeInterval(3600))
        try await revoked.connectOnce()
        #expect(revoked.backend.count("/token") == 1 && revoked.manager.state(for: revoked.server.id) != .signInRequired)

        let concurrent = makeEnv()
        let serverID = UUID().uuidString
        let stale = concurrent.seed(serverID: serverID, accessToken: "stale", expiresAt: .distantPast)
        let endpoint = concurrent.backend.endpoint
        let manager = concurrent.manager
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0 ..< 5 { group.addTask { try await manager.refreshTokens(serverID: serverID, endpoint: endpoint, replacing: stale).accessToken } }
            var tokens: Set<String> = []
            for try await token in group { tokens.insert(token) }
            return tokens
        }
        #expect(results.count == 1 && concurrent.backend.count("/token") == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func manualClientHeaderPrecedenceEndpointBindingAndExportCleanup() async throws {
        let env = makeEnv(options: .init(registration: false))
        await #expect(throws: (any Error).self) { try await env.connection().connect() }
        #expect(env.manager.state(for: env.server.id) == .clientIDRequired)
        await #expect(throws: MCPOAuthError.clientIDRequired) { try await env.manager.signIn(server: env.server) }
        #expect(env.presenter.presentCount == 0)

        env.backend.registerClient("typed-client")
        env.manager.setManualClient(server: env.server, clientID: " typed-client ", clientSecret: "s3cret")
        #expect(env.manager.state(for: env.server.id) == .signInRequired)
        try await env.manager.signIn(server: env.server)
        #expect(env.backend.count("/register") == 0 && env.backend.state.withLock { $0.authorizeQueries.first?["client_id"] } == "typed-client" && env.manager.state(for: env.server.id) == .signedIn)
        #expect(try #require(env.backend.state.withLock { $0.tokenBasicAuth.first }) == "Basic " + Data("typed-client:s3cret".utf8).base64EncodedString())

        let manual = makeEnv(header: #"{"authorization": "Bearer manual-secret"}"#)
        #expect(manual.manager.makeAuthorizer(for: manual.server) == nil)
        try await manual.connectOnce()
        #expect(manual.backend.state.withLock { $0.authorizationHeaders.first } == "Bearer manual-secret" && manual.backend.count("/.well-known/oauth-protected-resource/mcp") == 0 && manual.backend.count("/.well-known/oauth-authorization-server") == 0)
        await #expect(throws: MCPOAuthError.manualAuthorizationHeader) { try await manual.manager.signIn(server: manual.server) }

        let bound = makeEnv()
        bound.store.setTokens(.init(endpoint: "https://other.example.com/mcp", resource: "https://other.example.com/mcp", issuer: nil, accessToken: "other", refreshToken: nil, expiresAt: nil, scopes: [], clientID: nil, tokenEndpoint: nil), for: bound.server.id)
        #expect(try #require(bound.manager.makeAuthorizer(for: bound.server)).authorizationHeader(for: bound.backend.endpoint) == nil && !bound.manager.hasTokens(for: bound.server))

        let exportEnv = makeEnv()
        try await exportEnv.withServiceServer { service, server in
            try await exportEnv.manager.signIn(server: try #require(service.server(with: server.id)))
            let tokens = try #require(exportEnv.store.tokens(for: server.id))
            let client = try #require(exportEnv.store.client(for: server.id))
            let text = String(decoding: try service.exportServerData(try #require(service.server(with: server.id))), as: UTF8.self)
            #expect(!text.contains(tokens.accessToken) && !text.contains(client.clientID) && !text.contains("refresh-"))

            service.edit(identifier: server.id) { $0.update(\.endpoint, to: exportEnv.backend.endpoint.absoluteString + "/v2") }
            #expect(exportEnv.store.tokens(for: server.id) == nil)

            exportEnv.store.setTokens(tokens, for: server.id)
            service.remove(server.id)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            #expect(exportEnv.store.tokens(for: server.id) == nil && exportEnv.store.client(for: server.id) == nil)
        }
    }

    static var keychainIsWritable: Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "wiki.qaq.flow.mcp-oauth.tests.probe.\(UUID().uuidString)", kSecAttrAccount as String: "probe"]
        var item = query
        item[kSecValueData as String] = Data([0])
        let status = SecItemAdd(item as CFDictionary, nil)
        SecItemDelete(query as CFDictionary)
        return status != errSecMissingEntitlement
    }

    @Test(.enabled(if: keychainIsWritable, "The unsigned test host has no keychain entitlement."))
    func keychainStore_isDeviceOnlyAndPerServer() throws {
        let store = MCPOAuthKeychainStore(service: "wiki.qaq.flow.mcp-oauth.tests.\(UUID().uuidString)")
        let (first, second) = (UUID().uuidString, UUID().uuidString)
        defer {
            store.removeAll(for: first)
            store.removeAll(for: second)
        }
        let record = MCPOAuthTokenRecord(endpoint: "https://a.example.com/mcp", resource: "https://a.example.com/mcp", issuer: nil, accessToken: "secret-a", refreshToken: "refresh-a", expiresAt: nil, scopes: [], clientID: "c", tokenEndpoint: nil)
        store.setTokens(record, for: first)
        store.setClient(.init(clientID: "c", clientSecret: nil, tokenEndpointAuthMethod: "none", source: .manual, issuer: nil, endpoint: "https://a.example.com/mcp"), for: first)
        #expect(store.tokens(for: first) == record && store.tokens(for: second) == nil && store.storedServerIDs() == [first])

        let attrs = try #require(store.attributes(forTokensOf: first))
        #expect(attrs[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        let sync = attrs[kSecAttrSynchronizable as String]
        #expect(sync == nil || (sync as? Bool) == false || (sync as? NSNumber)?.boolValue == false)

        var updated = record
        updated.accessToken = "secret-b"
        store.setTokens(updated, for: first)
        #expect(store.tokens(for: first)?.accessToken == "secret-b")

        store.removeAll(for: first)
        #expect(store.tokens(for: first) == nil && store.client(for: first) == nil && store.storedServerIDs().isEmpty)
    }
}
