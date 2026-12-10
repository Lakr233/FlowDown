@testable import ChatClientKit
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

enum OnlineE2ETestSupport {
    static let enableFlag = "FLOWDOWN_ENABLE_E2E"
    static let endpointEnvName = "FLOWDOWN_ONLINE_E2E_ENDPOINT"
    static let modelIDEnvName = "FLOWDOWN_ONLINE_E2E_MODEL_ID"

    private static let runtimeDirectory = URL(fileURLWithPath: "/tmp/flowdown-online-e2e", isDirectory: true)
    private static let localToken = "flowdown-local-e2e-token"
    private static let localModelIdentifier = "flowdown-local-e2e"
    private static let transientErrorCodes: Set<Int> = [
        NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
        NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorResourceUnavailable, NSURLErrorSecureConnectionFailed,
    ]

    static var isEnabled: Bool { isEnabled(for: .chatCompletions) }
    static var isExecutionEnabled: Bool { isExecutionEnabled(in: ProcessInfo.processInfo.environment) }
    static var responseFormats: [CloudModel.ResponseFormat] { responseFormats(in: ProcessInfo.processInfo.environment) }

    static func isEnabled(for format: CloudModel.ResponseFormat) -> Bool {
        isEnabled(for: format, in: ProcessInfo.processInfo.environment)
    }

    static func isEnabled(for format: CloudModel.ResponseFormat, in env: [String: String]) -> Bool {
        isExecutionEnabled(in: env) && runtimeEndpoint(for: format, in: env) != nil
    }

    static func isExecutionEnabled(in env: [String: String]) -> Bool {
        if let flag = env[enableFlag] { return flag == "1" }
        return FileManager.default.fileExists(atPath: runtimeDirectory.appendingPathComponent("flowdown_e2e_enabled").path)
    }

    static func responseFormats(in env: [String: String]) -> [CloudModel.ResponseFormat] {
        isEnabled(for: .chatCompletions, in: env) ? [.chatCompletions] : []
    }

    static func runtimeCloudModel(responseFormat: CloudModel.ResponseFormat = .chatCompletions) throws -> CloudModel {
        let env = ProcessInfo.processInfo.environment
        return CloudModel(
            deviceId: Storage.deviceId, model_identifier: trimmedNonEmpty(env[modelIDEnvName]) ?? localModelIdentifier,
            model_list_endpoint: responseFormat.defaultModelListEndpoint, creation: .now,
            endpoint: try resolveEndpoint(for: responseFormat, in: env), token: localToken, headers: [:], bodyFields: "",
            context: .long_100k, capabilities: [.tool], comment: "Local captured fixture server for online E2E tests",
            name: "Local E2E Fixture", response_format: responseFormat,
        )
    }

    static func makeCompletionsClient() throws -> RemoteCompletionsChatClient {
        let env = ProcessInfo.processInfo.environment
        let endpoint = splitEndpoint(try resolveEndpoint(for: .chatCompletions, in: env))
        return RemoteCompletionsChatClient(
            model: trimmedNonEmpty(env[modelIDEnvName]) ?? localModelIdentifier,
            baseURL: endpoint.baseURL, path: endpoint.path, apiKey: localToken,
        )
    }

    static func makeClient(for format: CloudModel.ResponseFormat) throws -> any ChatService {
        guard format == .chatCompletions else {
            throw NSError(domain: "OnlineE2ETestSupport", code: 1, userInfo: [NSLocalizedDescriptionKey: "Local online E2E fixtures support chat completions only."])
        }
        return try makeCompletionsClient()
    }

    static func collect(_ client: any ChatService, body: ChatRequestBody) async throws -> ChatResponse {
        try await retryingTransientErrors {
            let stream = try await client.streamingChat(body: body)
            var chunks: [ChatResponseChunk] = []
            for try await chunk in stream { chunks.append(chunk) }
            return ChatResponse(chunks: chunks)
        }
    }

    static func retryingTransientErrors<T>(maxAttempts: Int = 3, operation: @escaping () async throws -> T) async throws -> T {
        precondition(maxAttempts > 0)
        var lastError: Error?
        for attempt in 1 ... maxAttempts {
            do {
                return try await operation()
            } catch {
                lastError = error
                guard attempt < maxAttempts, isTransientNetworkError(error) else { throw error }
                try await Task.sleep(for: .seconds(Double(attempt)))
            }
        }
        throw lastError ?? CancellationError()
    }

    static func isTransientNetworkError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return transientErrorCodes.contains(ns.code) }
        return (ns.userInfo[NSUnderlyingErrorKey] as? Error).map(isTransientNetworkError) ?? false
    }

    static func parsedArgs(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    @MainActor
    static func withTemporaryCloudModel<T>(
        responseFormat: CloudModel.ResponseFormat,
        _ body: (ModelManager.ModelIdentifier) async throws -> T,
    ) async throws -> T {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let model = try runtimeCloudModel(responseFormat: responseFormat)
        ModelManager.shared.insertCloudModel(model)
        defer { ModelManager.shared.removeCloudModel(identifier: model.id) }
        return try await body(model.id)
    }

    static func toolExchange(_ call: ToolRequest, result: String) -> [ChatRequestBody.Message] {
        [
            .assistant(content: nil, toolCalls: [.init(id: call.id, function: .init(name: call.name, arguments: call.args))]),
            .tool(content: .text(result), toolCallID: call.id),
        ]
    }

    static func runtimeEndpoint(for format: CloudModel.ResponseFormat, in env: [String: String]) -> String? {
        guard format == .chatCompletions else { return nil }
        if let endpoint = trimmedNonEmpty(env[endpointEnvName]) { return endpoint }
        if env.keys.contains(enableFlag) { return nil }
        return trimmedNonEmpty(try? String(contentsOf: runtimeDirectory.appendingPathComponent("flowdown-online-e2e.endpoint"), encoding: .utf8))
    }

    private static func resolveEndpoint(for format: CloudModel.ResponseFormat, in env: [String: String]) throws -> String {
        guard let endpoint = runtimeEndpoint(for: format, in: env) else {
            throw NSError(domain: "OnlineE2ETestSupport", code: 2, userInfo: [NSLocalizedDescriptionKey: "Local online E2E endpoint is not configured."])
        }
        return endpoint
    }

    private static func splitEndpoint(_ endpoint: String) -> (baseURL: String?, path: String?) {
        guard let c = URLComponents(string: endpoint), c.host != nil else {
            return (endpoint.isEmpty ? nil : endpoint, endpoint.isEmpty ? nil : "/")
        }
        var base = URLComponents()
        base.scheme = c.scheme
        base.host = c.host
        base.port = c.port
        var path = URLComponents()
        path.path = c.path.isEmpty ? "/" : c.path
        path.queryItems = c.queryItems
        path.fragment = c.fragment
        return (base.string, path.string ?? c.path)
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

struct OnlineE2ETestSupportTests {
    @Test
    func `response formats endpoint resolution and disable flags behave as expected`() {
        let url = "http://127.0.0.1:8765/v1/chat/completions"
        let enabled = [OnlineE2ETestSupport.enableFlag: "1", OnlineE2ETestSupport.endpointEnvName: url]
        #expect(OnlineE2ETestSupport.runtimeEndpoint(for: .chatCompletions, in: enabled) == url)
        #expect(OnlineE2ETestSupport.runtimeEndpoint(for: .responses, in: enabled) == nil)
        #expect(OnlineE2ETestSupport.responseFormats(in: enabled) == [.chatCompletions])

        let missing = [OnlineE2ETestSupport.enableFlag: "1"]
        #expect(OnlineE2ETestSupport.responseFormats(in: missing).isEmpty)
        #expect(!OnlineE2ETestSupport.isEnabled(for: .chatCompletions, in: missing))

        let disabled = [OnlineE2ETestSupport.enableFlag: "0", OnlineE2ETestSupport.endpointEnvName: url]
        #expect(!OnlineE2ETestSupport.isExecutionEnabled(in: disabled))
        #expect(OnlineE2ETestSupport.responseFormats(in: disabled).isEmpty)
    }
}
