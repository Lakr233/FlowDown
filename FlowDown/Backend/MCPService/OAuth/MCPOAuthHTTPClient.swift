import Foundation
import MCP

struct MCPOAuthDiscovery: Equatable {
    var endpoint, resource, issuer, authorizationEndpoint, tokenEndpoint: URL
    var registrationEndpoint: URL?
    var scopes: [String]?
}

struct MCPOAuthHTTPClient {
    struct TokenRejected: Swift.Error, LocalizedError {
        let status: Int
        let message: String
        /// `error` of the answer; `nil` when it had none, for example from a proxy.
        let code: String?
        /// Whether the server has ended this sign-in. Any other refusal can pass.
        var endsSignIn: Bool { code == "invalid_grant" || code == "invalid_client" }
        var errorDescription: String? { MCPOAuthError.tokenRequestFailed(message).errorDescription }
    }

    private struct ProtectedResourceMetadata: Decodable {
        var resource: String?
        var authorizationServers, scopesSupported: [String]?
    }
    private struct ServerMetadata: Decodable {
        var issuer, authorizationEndpoint, tokenEndpoint, registrationEndpoint: String?
        var codeChallengeMethodsSupported: [String]?
    }
    private struct TokenResponse: Decodable {
        var accessToken: String
        var tokenType, refreshToken, scope: String?
        var expiresIn: Double?
    }
    private struct Registration: Decodable {
        var clientId: String
        var clientSecret, tokenEndpointAuthMethod: String?
    }
    private struct ErrorBody: Decodable {
        var error, errorDescription: String?
    }

    private static let snakeCaseDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    let session: URLSession
    private let discovery = DefaultOAuthMetadataDiscovery()
    init(session: URLSession) { self.session = session }

    func discover(endpoint: URL, resourceMetadataURL: URL? = nil) async throws -> MCPOAuthDiscovery {
        let canonical: URL
        do { canonical = try discovery.canonicalResourceURI(from: endpoint) } catch { throw MCPOAuthError.insecureEndpoint }

        var candidates = discovery.protectedResourceMetadataURLs(for: endpoint)
        if let resourceMetadataURL, Self.isSecure(resourceMetadataURL) { candidates.insert(resourceMetadataURL, at: 0) }
        guard let resourceMeta: ProtectedResourceMetadata = try await fetchFirstJSON(candidates) else {
            throw MCPOAuthError.discoveryFailed("no protected resource metadata")
        }
        var resource = canonical
        if let advertised = resourceMeta.resource.flatMap(URL.init(string:)) {
            // RFC 9728 §3.3: refuse metadata pointing at another resource.
            guard discovery.protectedResourceMatches(resource: advertised, endpoint: canonical) else {
                throw MCPOAuthError.discoveryFailed("metadata is for a different resource")
            }
            resource = advertised
        }
        guard let issuer = resourceMeta.authorizationServers?.first.flatMap(URL.init(string:)), Self.isSecure(issuer) else {
            throw MCPOAuthError.discoveryFailed("no authorization server")
        }
        guard let serverMeta: ServerMetadata = try await fetchFirstJSON(discovery.authorizationServerMetadataURLs(for: issuer)) else {
            throw MCPOAuthError.discoveryFailed("no authorization server metadata")
        }
        if let advertised = serverMeta.issuer, Self.trimmed(advertised) != Self.trimmed(issuer.absoluteString) {
            throw MCPOAuthError.discoveryFailed("issuer mismatch")
        }
        guard let authEndpoint = serverMeta.authorizationEndpoint.flatMap(URL.init(string:)),
              let tokenEndpoint = serverMeta.tokenEndpoint.flatMap(URL.init(string:)),
              Self.isSecure(authEndpoint), Self.isSecure(tokenEndpoint)
        else { throw MCPOAuthError.discoveryFailed("missing or insecure endpoints") }
        guard serverMeta.codeChallengeMethodsSupported?.contains("S256") == true else { throw MCPOAuthError.pkceUnsupported }

        return MCPOAuthDiscovery(
            endpoint: endpoint, resource: resource, issuer: issuer, authorizationEndpoint: authEndpoint, tokenEndpoint: tokenEndpoint,
            registrationEndpoint: serverMeta.registrationEndpoint.flatMap(URL.init(string:)).flatMap { Self.isSecure($0) ? $0 : nil },
            scopes: resourceMeta.scopesSupported,
        )
    }

    func register(at registrationEndpoint: URL, discovery: MCPOAuthDiscovery, redirectURI: URL, clientName: String) async throws -> MCPOAuthClientRecord {
        let body = try JSONSerialization.data(withJSONObject: [
            "client_name": clientName, "redirect_uris": [redirectURI.absoluteString],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"], "token_endpoint_auth_method": "none",
        ] as [String: Any])
        let (data, status) = try await post(registrationEndpoint, contentType: "application/json", body: body)
        guard (200 ..< 300).contains(status) else { throw MCPOAuthError.registrationFailed(Self.describeError(data, status: status)) }
        guard let reg = try? Self.snakeCaseDecoder.decode(Registration.self, from: data), !reg.clientId.isEmpty else {
            throw MCPOAuthError.registrationFailed("invalid response")
        }
        return MCPOAuthClientRecord(
            clientID: reg.clientId, clientSecret: reg.clientSecret,
            tokenEndpointAuthMethod: reg.tokenEndpointAuthMethod ?? (reg.clientSecret == nil ? "none" : "client_secret_basic"),
            source: .dynamic, issuer: discovery.issuer.absoluteString, endpoint: discovery.endpoint.absoluteString,
        )
    }

    func exchangeCode(_ code: String, verifier: String, redirectURI: URL, discovery: MCPOAuthDiscovery, client: MCPOAuthClientRecord) async throws -> MCPOAuthTokenRecord {
        try await requestTokenRecord(
            tokenEndpoint: discovery.tokenEndpoint,
            parameters: [
                "grant_type": "authorization_code", "code": code, "code_verifier": verifier,
                "redirect_uri": redirectURI.absoluteString, "resource": discovery.resource.absoluteString,
            ],
            endpoint: discovery.endpoint, resource: discovery.resource.absoluteString,
            issuer: discovery.issuer.absoluteString, client: client, previous: nil,
        )
    }

    func refresh(_ record: MCPOAuthTokenRecord, endpoint: URL, client: MCPOAuthClientRecord) async throws -> MCPOAuthTokenRecord {
        guard let refreshToken = record.refreshToken, let tokenEndpoint = record.tokenEndpoint.flatMap(URL.init(string:)), Self.isSecure(tokenEndpoint) else {
            throw MCPOAuthError.tokenRequestFailed("no refresh token")
        }
        var parameters = ["grant_type": "refresh_token", "refresh_token": refreshToken, "resource": record.resource]
        if !record.scopes.isEmpty { parameters["scope"] = record.scopes.joined(separator: " ") }
        return try await requestTokenRecord(
            tokenEndpoint: tokenEndpoint, parameters: parameters, endpoint: endpoint,
            resource: record.resource, issuer: record.issuer, client: client, previous: record,
        )
    }

    private func requestTokenRecord(
        tokenEndpoint: URL, parameters: [String: String], endpoint: URL, resource: String,
        issuer: String?, client: MCPOAuthClientRecord, previous: MCPOAuthTokenRecord?,
    ) async throws -> MCPOAuthTokenRecord {
        var parameters = parameters
        var authHeader: String?
        switch (client.tokenEndpointAuthMethod, client.clientSecret) {
        case let ("client_secret_post", secret?):
            parameters["client_id"] = client.clientID
            parameters["client_secret"] = secret
        case let (_, secret?) where client.tokenEndpointAuthMethod != "none":
            let credentials = "\(Self.formEncode(client.clientID)):\(Self.formEncode(secret))"
            authHeader = "Basic \(Data(credentials.utf8).base64EncodedString())"
        default:
            parameters["client_id"] = client.clientID
        }
        let (data, status) = try await post(
            tokenEndpoint, contentType: "application/x-www-form-urlencoded",
            body: Data(Self.formBody(parameters).utf8), authorization: authHeader,
        )
        guard (200 ..< 300).contains(status) else {
            let message = Self.describeError(data, status: status)
            if (400 ..< 500).contains(status) { throw TokenRejected(status: status, message: message, code: Self.errorCode(data)) }
            throw MCPOAuthError.tokenRequestFailed(message)
        }
        guard let token = try? Self.snakeCaseDecoder.decode(TokenResponse.self, from: data), !token.accessToken.isEmpty else {
            throw MCPOAuthError.tokenRequestFailed("invalid response")
        }
        if let type = token.tokenType, type.lowercased() != "bearer" {
            throw MCPOAuthError.tokenRequestFailed("unsupported token type \(type)")
        }
        return MCPOAuthTokenRecord(
            endpoint: endpoint.absoluteString, resource: resource, issuer: issuer, accessToken: token.accessToken,
            refreshToken: token.refreshToken ?? previous?.refreshToken,
            expiresAt: token.expiresIn.map { Date.now.addingTimeInterval($0) },
            scopes: token.scope.map { $0.split(separator: " ").map(String.init) } ?? previous?.scopes ?? [],
            clientID: client.clientID, tokenEndpoint: tokenEndpoint.absoluteString,
        )
    }

    private func post(_ url: URL, contentType: String, body: Data, authorization: String? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func fetchFirstJSON<T: Decodable>(_ urls: [URL]) async throws -> T? {
        for url in urls {
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await session.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 200,
                   let decoded = try? Self.snakeCaseDecoder.decode(T.self, from: data)
                { return decoded }
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch { continue }
        }
        return nil
    }

    static func isSecure(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": url.host?.isEmpty == false
        case "http": ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "")
        default: false
        }
    }

    private static func trimmed(_ string: String) -> String { string.hasSuffix("/") ? String(string.dropLast()) : string }
    private static let formAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    static func formEncode(_ string: String) -> String { string.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? string }
    static func formBody(_ parameters: [String: String]) -> String {
        parameters.sorted { $0.key < $1.key }.map { "\(formEncode($0.key))=\(formEncode($0.value))" }.joined(separator: "&")
    }

    private static func errorCode(_ data: Data) -> String? { (try? snakeCaseDecoder.decode(ErrorBody.self, from: data))?.error }

    static func describeError(_ data: Data, status: Int) -> String {
        if let body = try? snakeCaseDecoder.decode(ErrorBody.self, from: data), let error = body.error {
            return body.errorDescription?.nilIfEmpty.map { "\(error): \($0)" } ?? error
        }
        return "HTTP \(status)"
    }
}
