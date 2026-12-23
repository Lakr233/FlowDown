import AuthenticationServices
import Combine
import Foundation
import MCP
import os
import Storage
import UIKit

protocol MCPOAuthPresenting: AnyObject, Sendable {
    func present(authorizationURL: URL, callbackScheme: String) async throws -> URL
}

final class MCPOAuthManager: @unchecked Sendable {
    static let shared = MCPOAuthManager(store: MCPOAuthKeychainStore.shared, presenter: MCPOAuthWebPresenter())
    static let callbackScheme = "flowdown"
    static let callbackHost = "mcp-oauth"
    static let redirectURI = URL(string: "flowdown://mcp-oauth/callback")!

    let store: any MCPOAuthStoring
    let presenter: any MCPOAuthPresenting
    let configureSession: @Sendable (URLSessionConfiguration) -> Void
    let http: MCPOAuthHTTPClient
    let states = CurrentValueSubject<[ModelContextServer.ID: MCPOAuthState], Never>([:])

    private struct Shared {
        var states: [ModelContextServer.ID: MCPOAuthState] = [:]
        var challengeMetadataURLs: [ModelContextServer.ID: URL] = [:]
        var challengeScopes: [ModelContextServer.ID: String] = [:]
        var signInFlights: Set<ModelContextServer.ID> = []
        var refreshFlights: [ModelContextServer.ID: Task<MCPOAuthTokenRecord, Swift.Error>] = [:]
    }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())

    init(
        store: any MCPOAuthStoring,
        presenter: any MCPOAuthPresenting,
        configureSession: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in },
    ) {
        self.store = store
        self.presenter = presenter
        self.configureSession = configureSession
        let config = URLSessionConfiguration.ephemeral.with {
            $0.timeoutIntervalForRequest = 15
            $0.timeoutIntervalForResource = 30
            $0.httpCookieAcceptPolicy = .never
            $0.httpShouldSetCookies = false
            configureSession($0)
        }
        http = MCPOAuthHTTPClient(session: URLSession(configuration: config))
    }

    func state(for serverID: ModelContextServer.ID) -> MCPOAuthState { shared.withLock { $0.states[serverID] } ?? .none }
    func setState(_ state: MCPOAuthState, for serverID: ModelContextServer.ID) {
        let snapshot: [ModelContextServer.ID: MCPOAuthState]? = shared.withLock {
            guard $0.states[serverID] ?? .none != state else { return nil }
            $0.states[serverID] = state == .none ? nil : state
            return $0.states
        }
        if let snapshot { states.send(snapshot) }
    }
    static func hasManualAuthorization(_ server: ModelContextServer) -> Bool {
        server.decodedHeaders?.contains {
            $0.key.caseInsensitiveCompare("Authorization") == .orderedSame && !$0.value.trimmingCharacters(in: .whitespaces).isEmpty
        } == true
    }
    func makeAuthorizer(for server: ModelContextServer) -> (any HTTPClientAuthorizer)? {
        guard !Self.hasManualAuthorization(server), let endpoint = URL(string: server.endpoint) else { return nil }
        return MCPOAuthAuthorizer(serverID: server.id, endpoint: endpoint, manager: self)
    }
    func hasTokens(for server: ModelContextServer) -> Bool {
        URL(string: server.endpoint).map { store.tokens(for: server.id)?.matches(endpoint: $0) == true } ?? false
    }
    /// Tokens stay stored after a refusal that can pass: such a server still needs a sign-in.
    func isSignedIn(_ server: ModelContextServer) -> Bool { hasTokens(for: server) && !state(for: server.id).needsSignIn }
    func manualClient(for server: ModelContextServer) -> MCPOAuthClientRecord? {
        guard let record = store.client(for: server.id), record.source == .manual, record.endpoint == server.endpoint else { return nil }
        return record
    }
    func noteConnected(_ server: ModelContextServer) {
        setState(Self.hasManualAuthorization(server) ? .none : (hasTokens(for: server) ? .signedIn : .none), for: server.id)
    }

    func refreshTokens(serverID: ModelContextServer.ID, endpoint: URL, replacing stale: MCPOAuthTokenRecord) async throws -> MCPOAuthTokenRecord {
        let task: Task<MCPOAuthTokenRecord, Swift.Error> = shared.withLock { state in
            if let existing = state.refreshFlights[serverID] { return existing }
            let task = Task<MCPOAuthTokenRecord, Swift.Error> { [self] in
                defer { _ = shared.withLock { $0.refreshFlights.removeValue(forKey: serverID) } }
                if let current = store.tokens(for: serverID), current.matches(endpoint: endpoint),
                   current.accessToken != stale.accessToken, !current.isExpired()
                { return current }
                guard let client = store.client(for: serverID), client.endpoint == endpoint.absoluteString, client.clientID == stale.clientID else {
                    throw MCPOAuthError.tokenRequestFailed("client registration is not in the Keychain")
                }
                let refreshed = try await http.refresh(stale, endpoint: endpoint, client: client)
                store.setTokens(refreshed, for: serverID)
                if self.state(for: serverID).needsSignIn { setState(.signedIn, for: serverID) }
                return refreshed
            }
            state.refreshFlights[serverID] = task
            return task
        }
        return try await task.value
    }

    func assessChallenge(serverID: ModelContextServer.ID, endpoint: URL, headers: [String: String]) async {
        let challenge = DefaultOAuthWWWAuthenticateParser().parseBearer(from: headers)
        shared.withLock {
            $0.challengeMetadataURLs[serverID] = challenge?.resourceMetadataURL
            $0.challengeScopes[serverID] = challenge?.scope
        }
        do {
            let discovery = try await http.discover(endpoint: endpoint, resourceMetadataURL: challenge?.resourceMetadataURL)
            let hasClient = store.client(for: serverID)?.matches(endpoint: endpoint, issuer: discovery.issuer) == true
            setState(hasClient || discovery.registrationEndpoint != nil ? .signInRequired : .clientIDRequired, for: serverID)
        } catch is CancellationError { return }
        catch {
            Logger.network.errorFile("mcp oauth discovery failed for \(serverID): \(error.localizedDescription)")
            setState(.unsupported(error.localizedDescription), for: serverID)
        }
    }

    func signIn(server: ModelContextServer) async throws {
        let serverID = server.id
        guard !Self.hasManualAuthorization(server) else { throw MCPOAuthError.manualAuthorizationHeader }
        guard let endpoint = URL(string: server.endpoint), MCPOAuthHTTPClient.isSecure(endpoint) else { throw MCPOAuthError.insecureEndpoint }
        guard shared.withLock({ $0.signInFlights.insert(serverID).inserted }) else { throw MCPOAuthError.signInInProgress }
        defer { _ = shared.withLock { $0.signInFlights.remove(serverID) } }

        let (metadataURL, challengedScope) = shared.withLock { ($0.challengeMetadataURLs[serverID], $0.challengeScopes[serverID]) }
        let discovery: MCPOAuthDiscovery
        do {
            discovery = try await http.discover(endpoint: endpoint, resourceMetadataURL: metadataURL)
        } catch let error as MCPOAuthError {
            setState(.unsupported(error.localizedDescription), for: serverID)
            throw error
        }

        let client: MCPOAuthClientRecord
        if let existing = store.client(for: serverID), existing.matches(endpoint: endpoint, issuer: discovery.issuer) {
            client = existing
        } else {
            guard let regEndpoint = discovery.registrationEndpoint else {
                setState(.clientIDRequired, for: serverID)
                throw MCPOAuthError.clientIDRequired
            }
            let registered = try await http.register(at: regEndpoint, discovery: discovery, redirectURI: Self.redirectURI, clientName: "FlowDown")
            store.setClient(registered, for: serverID)
            client = registered
        }

        let verifier = PKCE.makeVerifier()
        let state = PKCE.makeVerifier(length: 32)
        let scopeSelector = DefaultOAuthScopeSelector()
        let flow = OAuthAuthorizationCodeFlow()
        let authURL = try flow.buildURL(
            authorizationEndpoint: discovery.authorizationEndpoint, resource: discovery.resource, redirectURI: Self.redirectURI,
            clientID: client.clientID, codeChallenge: try PKCE.makeChallenge(from: verifier),
            scopes: scopeSelector.selectScopes(challengeScope: challengedScope, scopesSupported: discovery.scopes),
            state: state, scopeSerializer: scopeSelector,
        )

        let callback = try await presenter.present(authorizationURL: authURL, callbackScheme: Self.callbackScheme)
        let query = Dictionary(
            (URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
        if let error = query["error"], query["state"] == state {
            throw MCPOAuthError.authorizationDenied(query["error_description"] ?? error)
        }
        // RFC 9207: verify returned issuer matches the one requested.
        if let iss = query["iss"], iss.trimmingCharacters(in: ["/"]) != discovery.issuer.absoluteString.trimmingCharacters(in: ["/"]) {
            throw MCPOAuthError.authorizationDenied("issuer mismatch")
        }
        let code = try flow.extractCode(from: callback, expectedRedirectURI: Self.redirectURI, expectedState: state)

        let tokens: MCPOAuthTokenRecord
        do {
            tokens = try await http.exchangeCode(code, verifier: verifier, redirectURI: Self.redirectURI, discovery: discovery, client: client)
        } catch let rejected as MCPOAuthHTTPClient.TokenRejected {
            if client.source == .dynamic, rejected.message.hasPrefix("invalid_client") { store.setClient(nil, for: serverID) }
            throw rejected
        }
        guard store.setTokens(tokens, for: serverID) else { throw MCPOAuthError.keychainUnavailable }
        setState(.signedIn, for: serverID)
    }

    func signOut(serverID: ModelContextServer.ID) {
        store.setTokens(nil, for: serverID)
        setState(.signInRequired, for: serverID)
    }
    func setManualClient(server: ModelContextServer, clientID: String, clientSecret: String?) {
        let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret?.nilIfEmpty
        store.setTokens(nil, for: server.id)
        store.setClient(
            clientID.isEmpty ? nil : MCPOAuthClientRecord(
                clientID: clientID, clientSecret: secret, tokenEndpointAuthMethod: secret == nil ? "none" : "client_secret_basic",
                source: .manual, issuer: nil, endpoint: server.endpoint,
            ),
            for: server.id,
        )
        let current = state(for: server.id)
        if current == .clientIDRequired || current == .signedIn {
            setState(clientID.isEmpty ? .clientIDRequired : .signInRequired, for: server.id)
        }
    }
    func removeAll(for serverID: ModelContextServer.ID) {
        store.removeAll(for: serverID)
        shared.withLock {
            $0.challengeMetadataURLs[serverID] = nil
            $0.challengeScopes[serverID] = nil
        }
        setState(.none, for: serverID)
    }
    func purge(keeping serverIDs: Set<ModelContextServer.ID>) {
        for orphan in store.storedServerIDs().subtracting(serverIDs) { removeAll(for: orphan) }
    }
}

final class MCPOAuthAuthorizer: HTTPClientAuthorizer, @unchecked Sendable {
    let serverID: ModelContextServer.ID
    let endpoint: URL
    private let manager: MCPOAuthManager
    private let lastSentToken = OSAllocatedUnfairLock<String?>(initialState: nil)

    init(serverID: ModelContextServer.ID, endpoint: URL, manager: MCPOAuthManager) {
        self.serverID = serverID
        self.endpoint = endpoint
        self.manager = manager
    }

    var maxAuthorizationAttempts: Int { 2 }
    func validateEndpointSecurity(for _: URL) throws {}
    private func currentTokens() -> MCPOAuthTokenRecord? {
        guard let record = manager.store.tokens(for: serverID), record.matches(endpoint: endpoint) else { return nil }
        return record
    }
    func authorizationHeader(for _: URL) -> String? {
        guard let record = currentTokens(), !record.isExpired() else { return nil }
        lastSentToken.withLock { $0 = record.accessToken }
        return "Bearer \(record.accessToken)"
    }
    func prepareAuthorization(for _: URL, session _: URLSession) async throws {
        guard let record = currentTokens(), record.refreshToken != nil, record.isExpired(skew: 60) else { return }
        _ = try? await manager.refreshTokens(serverID: serverID, endpoint: endpoint, replacing: record)
    }

    func handleChallenge(statusCode: Int, headers: [String: String], endpoint _: URL, operationKey _: String?, session _: URLSession) async throws -> Bool {
        guard statusCode == 401 else { return false }
        if let record = currentTokens() {
            if lastSentToken.withLock({ $0 }) != record.accessToken, !record.isExpired() { return true }
            if record.refreshToken != nil {
                do {
                    _ = try await manager.refreshTokens(serverID: serverID, endpoint: endpoint, replacing: record)
                    return true
                } catch let rejected as MCPOAuthHTTPClient.TokenRejected where rejected.endsSignIn {
                    manager.store.setTokens(nil, for: serverID)
                } catch {
                    Logger.network.errorFile("mcp oauth refresh failed for \(serverID): \(error.localizedDescription)")
                    manager.setState(.signInRequired, for: serverID)
                    return false
                }
            } else { manager.store.setTokens(nil, for: serverID) }
        }
        await manager.assessChallenge(serverID: serverID, endpoint: endpoint, headers: headers)
        return false
    }
}

final class MCPOAuthWebPresenter: NSObject, MCPOAuthPresenting, ASWebAuthenticationPresentationContextProviding, @unchecked Sendable {
    func present(authorizationURL: URL, callbackScheme: String) async throws -> URL {
        let box = OSAllocatedUnfairLock<ASWebAuthenticationSession?>(initialState: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    let session = ASWebAuthenticationSession(url: authorizationURL, callbackURLScheme: callbackScheme) { url, error in
                        if let url { continuation.resume(returning: url) }
                        else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { continuation.resume(throwing: MCPOAuthError.cancelled) }
                        else { continuation.resume(throwing: error ?? MCPOAuthError.cancelled) }
                    }
                    session.presentationContextProvider = self
                    session.prefersEphemeralWebBrowserSession = false
                    box.withLock { $0 = session }
                    if !session.start() {
                        box.withLock { $0 = nil }
                        continuation.resume(throwing: MCPOAuthError.cancelled)
                    }
                }
            }
        } onCancel: { Task { @MainActor in box.withLock { $0 }?.cancel() } }
    }

    nonisolated func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap(\.windows)
            if let window = windows.first(where: \.isKeyWindow) ?? windows.first { return window }
            return scenes.first.map { ASPresentationAnchor(windowScene: $0) } ?? ASPresentationAnchor()
        }
    }
}
