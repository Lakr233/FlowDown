import Foundation
import KWWKAI
import Logger

/// What FlowDown asks OpenAI about a sign-in itself. New sign-ins come from `kwwk`, which also renews them. The ones made
/// before that, with "Sign in with ChatGPT" for apps without a secret, are renewed and ended here for as long as they are
/// in use. https://developers.openai.com/siwc/token-sharing-open-source/sign-in
struct ChatGPTOAuthClient: Sendable {
    struct Endpoints: Sendable {
        var token = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
        var revoke = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
        var revokeCodex = URL(string: "https://auth.openai.com/oauth/revoke")!
        /// What the tokens are for, sent with every request for one.
        var resource = "https://api.openai.com/v1"
    }

    /// The client of `kwwk`'s ChatGPT sign-in.
    static let codexClientID = OpenAICodexOAuthProvider().clientID
    /// Without this one granted, the tokens say who somebody is and nothing more.
    static let planScope = "chatgpt.tokens.use.direct"

    struct Tokens: Sendable {
        var access: String
        var refresh, id: String?
        var expiresAt: Date
        var earliestRefreshAt: Date?
        var scopes: [String]?
    }

    /// An answer that is not a success.
    struct Refusal: Error, Equatable {
        let status: Int
        /// The machine-readable code, `nil` when there was none, for example from a proxy.
        let code: String?

        init(status: Int, body: Data) {
            self.status = status
            code = ChatGPTOAuthClient.errorCode(in: body)
        }

        /// The refresh token is worth nothing from now on. Any other refusal can pass.
        var endsSignIn: Bool {
            guard (400 ..< 500).contains(status), let code else { return false }
            return ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"].contains(code)
        }

        var isTemporary: Bool { status >= 500 || status == 429 || status == 408 }
        var reason: String { ["HTTP \(status)", code].compactMap(\.self).joined(separator: " ") }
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

    /// The same for a sign-in of `kwwk`'s, as `codex logout` has it.
    func revokeCodex(_ refreshToken: String) async throws {
        var request = URLRequest(url: endpoints.revokeCodex)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(SubscriptionIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(ChatGPTHTTPClient.originator, forHTTPHeaderField: "originator")
        request.httpBody = try JSONEncoder().encode([
            "token": refreshToken, "token_type_hint": "refresh_token", "client_id": Self.codexClientID,
        ])
        _ = try await send(request)
    }

    private func tokens(_ parameters: [String: String]) async throws -> Tokens {
        let body = try await send(form: parameters, to: endpoints.token)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let answer = try? decoder.decode(TokenAnswer.self, from: body), !answer.accessToken.isEmpty,
              answer.tokenType.map({ $0.lowercased() == "bearer" }) ?? true
        else { throw SubscriptionError.signInFailed("unexpected token answer") }
        return Tokens(
            access: answer.accessToken, refresh: answer.refreshToken?.nilIfEmpty, id: answer.idToken?.nilIfEmpty,
            expiresAt: Date.now.addingTimeInterval(answer.expiresIn ?? 3600), earliestRefreshAt: answer.earliestRefreshAt?.date,
            scopes: answer.scope.map { $0.split(separator: " ").map(String.init) },
        )
    }

    private func send(form: [String: String], to url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(SubscriptionFormEncoding.formBody(form).utf8)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else {
            let refusal = Refusal(status: status, body: data)
            Logger.network.errorFile("[Subscription] \(request.url?.lastPathComponent ?? "") answered \(refusal.reason)")
            throw refusal
        }
        return data
    }

    /// `{"error":"code"}` as OAuth has it, or `{"error":{"code":"…"}}` as the rest of OpenAI has it.
    private static func errorCode(in data: Data) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return code(((body["error"] as? [String: Any])?["code"] ?? body["error"] ?? body["code"]) as? String)
    }

    /// Only what looks like a code: it ends up in the log and in front of the person.
    static func code(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.count <= 48, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-".contains($0)) }) else { return nil }
        return text
    }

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
