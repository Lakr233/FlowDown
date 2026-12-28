import Foundation
import Logger
import Storage

/// OpenRouter's OAuth PKCE exchange, key inspection, and user-scoped model catalog.
/// https://openrouter.ai/docs/guides/overview/auth/oauth
struct OpenRouterSubscriptionClient: Sendable {
    struct Endpoints: Sendable {
        var authorize = URL(string: "https://openrouter.ai/auth")!
        var exchangeKey = URL(string: "https://openrouter.ai/api/v1/auth/keys")!
        var keyInfo = URL(string: "https://openrouter.ai/api/v1/key")!
        var userModels = URL(string: "https://openrouter.ai/api/v1/models/user")!
        var publicModels = URL(string: "https://openrouter.ai/api/v1/models")!

        #if DEBUG
            static func debug(at url: URL) -> Endpoints {
                Endpoints(
                    authorize: url.appending(path: "auth"),
                    exchangeKey: url.appending(path: "api/v1/auth/keys"),
                    keyInfo: url.appending(path: "api/v1/key"),
                    userModels: url.appending(path: "api/v1/models/user"),
                    publicModels: url.appending(path: "api/v1/models"),
                )
            }
        #endif
    }

    struct Authorization: Sendable {
        var callbackURL: String
        var codeChallenge: String
        var state: String
        var keyLabel = "FlowDown"
    }

    struct ExchangeResult: Equatable, Sendable {
        let key: String
        let userID: String?
    }

    struct KeyInfo: Equatable, Sendable {
        let label: String
        let keyHash: String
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

    func authorizationURL(_ authorization: Authorization) -> URL {
        let parameters = [
            "callback_url": authorization.callbackURL,
            "code_challenge": authorization.codeChallenge,
            "code_challenge_method": "S256",
            "state": authorization.state,
            "key_label": authorization.keyLabel,
        ]
        var components = URLComponents(url: endpoints.authorize, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = SubscriptionFormEncoding.formBody(parameters)
        return components.url!
    }

    func exchange(code: String, verifier: String) async throws -> ExchangeResult {
        var request = makeRequest(url: endpoints.exchangeKey, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: String] = [
            "code": code,
            "code_verifier": verifier,
            "code_challenge_method": "S256",
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let (data, status) = try await perform(request)
        guard (200 ..< 300).contains(status) else {
            throw mapStatus(status, data: data, duringExchange: true)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let key = (root["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        else {
            throw SubscriptionError.signInFailed("unexpected key answer")
        }
        let userID = (root["user_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        return ExchangeResult(key: key, userID: userID)
    }

    func fetchKeyInfo(token: String) async throws -> KeyInfo {
        let request = makeRequest(url: endpoints.keyInfo, method: "GET", token: token)
        let (data, status) = try await perform(request)
        guard (200 ..< 300).contains(status) else {
            throw mapStatus(status, data: data, duringExchange: false)
        }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let container = (root["data"] as? [String: Any]) ?? root
        let label = (container["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "OpenRouter"
        return KeyInfo(label: label, keyHash: SubscriptionIdentity.sha256Hex(token))
    }

    /// Fetches the user-filtered catalog (`/api/v1/models/user`), falling back to `/api/v1/models` on error or empty
    /// response. Auth failures (401) are never masked by fallback.
    func fetchCatalog(token: String) async throws -> [ManagedModelFile.Model] {
        let userRequest = makeRequest(url: endpoints.userModels, method: "GET", token: token)
        do {
            let (data, status) = try await perform(userRequest)
            if status == 401 { throw SubscriptionError.signInExpired(.openRouter) }
            if (200 ..< 300).contains(status), let models = Self.parseModels(in: data), !models.isEmpty {
                return models
            }
        } catch let error as SubscriptionError {
            if case .signInExpired = error { throw error }
        } catch {
            // Fall through to public catalog when user-scoped catalog is unreachable.
        }

        let publicRequest = makeRequest(url: endpoints.publicModels, method: "GET", token: token)
        let (data, status) = try await perform(publicRequest)
        if status == 401 { throw SubscriptionError.signInExpired(.openRouter) }
        guard (200 ..< 300).contains(status) else {
            throw mapStatus(status, data: data, duringExchange: false)
        }
        guard let models = Self.parseModels(in: data) else {
            throw SubscriptionError.temporarilyUnavailable(.openRouter)
        }
        return models
    }

    static func parseModels(in data: Data) -> [ManagedModelFile.Model]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["data"] as? [[String: Any]]
        else { return nil }
        var seen: Set<String> = []
        return list.compactMap { entry in
            guard let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                  seen.insert(id).inserted
            else { return nil }

            let architecture = entry["architecture"] as? [String: Any]
            if let outputs = architecture?["output_modalities"] as? [String], !outputs.isEmpty, !outputs.contains("text") {
                return nil
            }

            var capabilities: Set<ModelCapabilities> = []
            if let inputs = architecture?["input_modalities"] as? [String],
               inputs.contains(where: { $0 == "image" || $0.hasPrefix("image/") })
            {
                capabilities.insert(.visual)
            }
            if let params = entry["supported_parameters"] as? [String], params.contains("tools") {
                capabilities.insert(.tool)
            }

            let rawContext = (entry["context_length"] as? Int)
                ?? ((entry["top_provider"] as? [String: Any])?["context_length"] as? Int)
            let contextLength = rawContext.flatMap { $0 > 0 ? $0 : nil }
            let reasoning = entry["reasoning"] as? [String: Any]
            let mandatoryReasoning: Bool? = (reasoning?["mandatory"] as? Bool) == true ? true : nil
            let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? id

            return ManagedModelFile.Model(
                identifier: id,
                name: name,
                capabilities: capabilities,
                contextLength: contextLength,
                isEnabled: false,
                wireFormat: nil,
                mandatoryReasoning: mandatoryReasoning,
            )
        }
    }

    // MARK: HTTP

    private func makeRequest(url: URL, method: String, token: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(SubscriptionIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        for (header, value) in SubscriptionProvider.openRouter.defaultRequestHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200 ..< 300).contains(status) {
            Logger.network.errorFile("[Subscription] OpenRouter \(request.url?.lastPathComponent ?? "") answered HTTP \(status)")
        }
        return (data, status)
    }

    private func mapStatus(_ status: Int, data: Data, duringExchange: Bool) -> SubscriptionError {
        if status == 401 {
            return duringExchange ? .signInFailed("HTTP 401") : .signInExpired(.openRouter)
        }
        if status >= 500 || status == 429 || status == 408 {
            return .temporarilyUnavailable(.openRouter)
        }
        if duringExchange {
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let details = SubscriptionRequestFailure.Details(root)
            return .signInFailed(ChatGPTOAuthClient.code(details.code) ?? "HTTP \(status)")
        }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return SubscriptionRequestFailure.error(status: status, details: .init(root), provider: .openRouter)
    }
}
