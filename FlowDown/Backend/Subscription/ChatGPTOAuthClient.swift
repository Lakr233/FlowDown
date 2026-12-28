import Foundation
import Logger
import Storage

/// OpenAI's side of "Sign in with ChatGPT" for apps without a secret: every request FlowDown sends for the sign-in
/// itself. https://developers.openai.com/siwc/token-sharing-open-source/sign-in
struct ChatGPTOAuthClient: Sendable {
    struct Endpoints: Sendable {
        var issuer = "https://auth.openai.com"
        var authorize = URL(string: "https://auth.openai.com/api/accounts/authorize")!
        var token = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
        var revoke = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
        var keys = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
        /// What the tokens are for, sent with every request for one.
        var resource = "https://api.openai.com/v1"
        var models = URL(string: "https://api.openai.com/v1/models")!
    }

    /// The client id of somebody who has none yet. OpenAI answers with the one to use from then on.
    static let registeringClientID = "dynamic_agent_client"
    static let agentName = "FlowDown"
    /// Without this one granted, the tokens say who somebody is and nothing more.
    static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = ["openid", "profile", "email", "offline_access", "resource.invoke", planScope]

    struct Authorization: Sendable {
        /// `nil` the first time: OpenAI registers FlowDown for this person then.
        var clientID: String?
        var hostID, redirectURI, state, nonce, codeChallenge: String
        var idTokenHint, loginHint: String?
    }

    struct Tokens: Sendable {
        var access: String
        var refresh, id: String?
        var expiresAt: Date
        var earliestRefreshAt: Date?
        var scopes: [String]?
        /// The provider's clock, for the times in the ID token: this device's may be wrong.
        var receivedAt: Date
    }

    /// An answer that is not a success.
    struct Refusal: Error, Equatable {
        let status: Int
        /// The machine-readable code, `nil` when there was none, for example from a proxy.
        let code: String?

        /// The refresh token is worth nothing from now on. Any other refusal can pass.
        var endsSignIn: Bool {
            guard (400 ..< 500).contains(status), let code else { return false }
            return ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"].contains(code)
        }

        var isTemporary: Bool { status >= 500 || status == 429 || status == 408 }
        var reason: String { code ?? "HTTP \(status)" }
    }

    let endpoints: Endpoints
    private let session: URLSession

    init(endpoints: Endpoints = .init(), configureSession: (URLSessionConfiguration) -> Void = { _ in }) {
        self.endpoints = endpoints
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configureSession(configuration)
        session = URLSession(configuration: configuration)
    }

    /// Where the browser goes. It holds the ID token of the last sign-in: never write it to a log.
    func authorizationURL(_ authorization: Authorization) -> URL {
        var parameters = [
            "client_id": authorization.clientID ?? Self.registeringClientID,
            "ext_agent_host_id": authorization.hostID,
            "response_type": "code",
            "redirect_uri": authorization.redirectURI,
            "scope": Self.scopes.joined(separator: " "),
            "resource": endpoints.resource,
            "state": authorization.state,
            "nonce": authorization.nonce,
            "code_challenge_method": "S256",
            "code_challenge": authorization.codeChallenge,
        ]
        if authorization.clientID == nil {
            parameters["agent_name_hint"] = Self.agentName
        } else {
            parameters["id_token_hint"] = authorization.idTokenHint
            parameters["login_hint"] = authorization.loginHint
        }
        var components = URLComponents(url: endpoints.authorize, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = SubscriptionFormEncoding.formBody(parameters)
        return components.url!
    }

    func exchange(code: String, verifier: String, redirectURI: String, clientID: String) async throws -> Tokens {
        try await tokens([
            "grant_type": "authorization_code", "client_id": clientID, "code": code, "code_verifier": verifier,
            "redirect_uri": redirectURI, "resource": endpoints.resource,
        ])
    }

    /// Without `scope`: what was granted stays granted.
    func refresh(_ refreshToken: String, clientID: String) async throws -> Tokens {
        try await tokens([
            "grant_type": "refresh_token", "client_id": clientID, "refresh_token": refreshToken, "resource": endpoints.resource,
        ])
    }

    /// Returns once OpenAI has confirmed it, also for a token that was already worth nothing.
    func revoke(_ refreshToken: String, clientID: String) async throws {
        _ = try await send(form: ["token": refreshToken, "token_type_hint": "refresh_token", "client_id": clientID], to: endpoints.revoke)
    }

    func signingKeys() async throws -> [ChatGPTIdentityToken.Key] {
        try ChatGPTIdentityToken.keys(in: try await send(URLRequest(url: endpoints.keys)).body)
    }

    /// The models of this account, as OpenAI lists them.
    func models(accessToken: String) async throws -> [ManagedModelFile.Model] {
        var request = URLRequest(url: endpoints.models)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let body = try await send(request).body
        guard let models = ChatGPTModelList.models(in: body) else { throw SubscriptionError.temporarilyUnavailable(.chatGPT) }
        return models
    }

    private func tokens(_ parameters: [String: String]) async throws -> Tokens {
        let (body, date) = try await send(form: parameters, to: endpoints.token)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let answer = try? decoder.decode(TokenAnswer.self, from: body), !answer.accessToken.isEmpty,
              answer.tokenType.map({ $0.lowercased() == "bearer" }) ?? true
        else { throw SubscriptionError.signInFailed("unexpected token answer") }
        return Tokens(
            access: answer.accessToken, refresh: answer.refreshToken?.nilIfEmpty, id: answer.idToken?.nilIfEmpty,
            expiresAt: Date.now.addingTimeInterval(answer.expiresIn ?? 3600), earliestRefreshAt: answer.earliestRefreshAt?.date,
            scopes: answer.scope.map { $0.split(separator: " ").map(String.init) }, receivedAt: date ?? .now,
        )
    }

    private func send(form: [String: String], to url: URL) async throws -> (body: Data, date: Date?) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(SubscriptionFormEncoding.formBody(form).utf8)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> (body: Data, date: Date?) {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let refusal = Refusal(status: status, code: Self.errorCode(in: data))
            Logger.network.errorFile("[Subscription] \(request.url?.lastPathComponent ?? "") answered HTTP \(status) \(refusal.code ?? "")")
            throw refusal
        }
        return (data, (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date").flatMap(Self.httpDate.date(from:)))
    }

    /// `{"error":"code"}` as OAuth has it, or `{"error":{"code":"…"}}` as the rest of OpenAI has it.
    private static func errorCode(in data: Data) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return code(((body["error"] as? [String: Any])?["code"] ?? body["error"] ?? body["code"]) as? String)
    }

    /// Only what looks like a code: it ends up in the log and in front of the person.
    static func code(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.count <= 64, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }) else { return nil }
        return text
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    private struct TokenAnswer: Decodable {
        var accessToken: String
        var refreshToken, idToken, tokenType, scope: String?
        var expiresIn: Double?
        var earliestRefreshAt: Moment?
    }

    /// A time in seconds since 1970 or in words: OpenAI names `earliest_refresh_at` without saying which. Anything else is no reason to refuse the tokens.
    private struct Moment: Decodable {
        let date: Date?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let seconds = try? container.decode(Double.self) {
                date = Date(timeIntervalSince1970: seconds)
            } else if let text = try? container.decode(String.self) {
                date = Double(text).map(Date.init(timeIntervalSince1970:)) ?? (try? Date(text, strategy: .iso8601))
            } else {
                date = nil
            }
        }
    }
}
