import Foundation
import Storage

/// OpenCode Go token verification, entitlement check, and live model catalog.
/// Every request sends `User-Agent: FlowDown/<shortVersion>` and `x-opencode-session`.
struct OpenCodeGoSubscriptionClient: Sendable {
    struct Endpoints: Sendable {
        static let defaultResponses = "https://opencode.ai/inference/go/openai/v1/responses"
        static let defaultChatCompletions = "https://opencode.ai/inference/go/openai/v1/chat/completions"

        var me = URL(string: "https://opencode.ai/console/api/v2/me")!
        var usage = URL(string: "https://opencode.ai/inference/go/v1/usage")!
        var models = URL(string: "https://opencode.ai/inference/go/v1/models")!

        #if DEBUG
            static func debug(at url: URL) -> Endpoints {
                Endpoints(
                    me: url.appending(path: "console/api/v2/me"),
                    usage: url.appending(path: "inference/go/v1/usage"),
                    models: url.appending(path: "inference/go/v1/models"),
                )
            }
        #endif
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

    /// 3-step free verification before saving `.fdmm` or Keychain:
    /// 1. `GET /console/api/v2/me` (validates token and reads workspace identity).
    /// 2. `GET /inference/go/v1/usage` (confirms active OpenCode Go entitlement).
    /// 3. `GET /inference/go/v1/models` (loads live chat models and wire routing).
    func verify(token: String) async throws -> (account: ManagedModelFile.Account, models: [ManagedModelFile.Model]) {
        let identity = try await fetchWorkspace(token: token)
        try await checkEntitlement(token: token)
        let models = try await fetchModels(token: token)
        let subject = identity.workspaceID ?? SubscriptionIdentity.sha256Hex(token)
        let account = ManagedModelFile.Account(subject: subject, email: identity.workspaceName, clientID: "", region: nil, keyHash: nil)
        return (account, models)
    }

    func fetchModels(token: String) async throws -> [ManagedModelFile.Model] {
        let request = makeRequest(url: endpoints.models, token: token)
        let (data, status) = try await perform(request)
        guard (200 ..< 300).contains(status) else {
            throw mapStatus(status, data: data)
        }
        guard let models = Self.parseModels(in: data) else {
            throw SubscriptionError.temporarilyUnavailable(.openCodeGo)
        }
        return models
    }

    static func parseModels(in data: Data) -> [ManagedModelFile.Model]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = (root["data"] as? [[String: Any]]) ?? (root["models"] as? [[String: Any]])
        else { return nil }

        struct Candidate {
            var model: ManagedModelFile.Model
            let isFeatured: Bool
        }

        var seen: Set<String> = []
        var candidates: [Candidate] = []
        for entry in list {
            guard let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                  seen.insert(id).inserted
            else { continue }

            // Keep chat models only (skip embeddings, decision models, etc.).
            if let type = (entry["type"] as? String)?.lowercased(), type != "chat" {
                continue
            }

            let go = entry["go"] as? [String: Any]
            // Skip free training-data contributor models.
            if (go?["training"] as? Bool) == true {
                continue
            }

            var capabilities: Set<ModelCapabilities> = []
            let modalities = entry["modalities"] as? [String: Any]
            let inputs = (modalities?["input"] as? [String]) ?? (entry["input_modalities"] as? [String]) ?? []
            if inputs.contains(where: { $0 == "image" || $0.hasPrefix("image/") }) {
                capabilities.insert(.visual)
            }

            let capDict = entry["capabilities"] as? [String: Any]
            let toolsValue = capDict?["tools"]
            if (toolsValue as? Bool) == true || ((toolsValue as? [String: Any])?["supported"] as? Bool) == true {
                capabilities.insert(.tool)
            }

            let apiDict = entry["api"] as? [String: Any]
            let chatCompat = ((apiDict?["chat-completions"] as? [String: Any])?["compatibility"] as? [String: Any])
            if (chatCompat?["reasoning_field"] as? String) == "reasoning_content" {
                capabilities.insert(.preservedThinking)
            }

            let rawContext = ((entry["limit"] as? [String: Any])?["context"] as? Int)
                ?? (entry["context_length"] as? Int)
                ?? (entry["context_window"] as? Int)
            let contextLength = rawContext.flatMap { $0 > 0 ? $0 : nil }

            let recommendedAPI = (entry["recommended_api"] as? String)?.lowercased()
            let wireFormat = recommendedAPI == "responses"
                ? CloudModel.ResponseFormat.responses.rawValue
                : CloudModel.ResponseFormat.chatCompletions.rawValue

            let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? id
            let isFeatured = (go?["featured"] as? Bool) == true

            let model = ManagedModelFile.Model(
                identifier: id,
                name: name,
                capabilities: capabilities,
                contextLength: contextLength,
                isEnabled: isFeatured,
                wireFormat: wireFormat,
                mandatoryReasoning: nil,
            )
            candidates.append(Candidate(model: model, isFeatured: isFeatured))
        }

        let hasFeatured = candidates.contains { $0.isFeatured }
        if !hasFeatured {
            let defaultEnabledLimit = candidates.count <= 12 ? candidates.count : 8
            for index in candidates.indices {
                candidates[index].model.isEnabled = index < defaultEnabledLimit
            }
        }
        return candidates.map(\.model)
    }

    // MARK: Steps

    private func fetchWorkspace(token: String) async throws -> (workspaceID: String?, workspaceName: String) {
        let request = makeRequest(url: endpoints.me, token: token)
        let (data, status) = try await perform(request)
        guard (200 ..< 300).contains(status) else {
            throw mapStatus(status, data: data)
        }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let container = (root["data"] as? [String: Any]) ?? root
        let workspace = container["workspace"] as? [String: Any]
        let workspaceID = ((workspace?["id"] as? String)
            ?? (container["workspace_id"] as? String)
            ?? (container["id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let workspaceName = ((workspace?["name"] as? String)
            ?? (container["workspace_name"] as? String)
            ?? (container["name"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? ""
        return (workspaceID, workspaceName)
    }

    private func checkEntitlement(token: String) async throws {
        let request = makeRequest(url: endpoints.usage, token: token)
        let (data, status) = try await perform(request)
        guard (200 ..< 300).contains(status) else {
            if status == 403 {
                throw SubscriptionError.subscriptionUnavailable(.openCodeGo)
            }
            throw mapStatus(status, data: data)
        }
    }

    // MARK: HTTP

    private func makeRequest(url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(SubscriptionIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: SubscriptionIdentity.openCodeSessionHeader)
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200 ..< 300).contains(status) {
            Logger.network.errorFile("[Subscription] OpenCode Go \(request.url?.lastPathComponent ?? "") answered HTTP \(status)")
        }
        return (data, status)
    }

    private func mapStatus(_ status: Int, data: Data) -> SubscriptionError {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return SubscriptionRequestFailure.error(status: status, details: .init(root), provider: .openCodeGo)
    }
}
