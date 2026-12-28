import Foundation
import KWWKAI
import Logger
import Storage

/// Shared constants and helpers used by both the main `FlowDown` target and `FlowDownTranslationProvider`.
enum SubscriptionHTTPDefaults {
    static let streamingTimeout: TimeInterval = 15 * 60
    static let refreshRequestTimeout: TimeInterval = 15
    static let refreshResourceTimeout: TimeInterval = 30
    static let completionsAPI = "openai-completions"
    static let httpClient: any HTTPClient = KWWKPerRequestHTTPClient()
    static let refreshHTTPClient: any HTTPClient = KWWKPerRequestHTTPClient(
        requestTimeout: refreshRequestTimeout,
        resourceTimeout: refreshResourceTimeout,
    )

    static func providerScope(for id: String) -> String { "fd.\(id)" }
}

/// Aligns ChatGPT Codex OAuth and API requests with `codex_cli_rs` (matching Codex CLI and `kwwk`'s Codex endpoints).
struct ChatGPTHTTPClient: HTTPClient {
    static let originator = "codex_cli_rs"
    static let userAgent = "codex_cli_rs"

    let inner: any HTTPClient

    func stream(
        url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await inner.stream(url: Self.address(for: url), method: method, headers: Self.named(headers), body: body, cancellation: cancellation)
    }

    func stream(
        url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?, timeoutSeconds: TimeInterval,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await inner.stream(url: Self.address(for: url), method: method, headers: Self.named(headers), body: body, cancellation: cancellation, timeoutSeconds: timeoutSeconds)
    }

    static func address(for url: URL) -> URL {
        #if DEBUG
            DebugChatGPTServer.address(for: url)
        #else
            url
        #endif
    }

    private static func named(_ headers: [String: String]) -> [String: String] {
        var headers = headers.filter { !["user-agent", "originator"].contains($0.key.lowercased()) }
        headers["User-Agent"] = userAgent
        headers["originator"] = originator
        return headers
    }
}

/// RFC 3986 form encoding shared by OAuth token clients without pulling MCP into the translation extension.
enum SubscriptionFormEncoding {
    private static let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    static func encode(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }

    static func formBody(_ parameters: [String: String]) -> String {
        parameters.sorted { $0.key < $1.key }.map { "\(encode($0.key))=\(encode($0.value))" }.joined(separator: "&")
    }
}

/// Pure `KWWKAI`-only remote context-overflow classification shared across main app and translation extension.
enum SubscriptionContextOverflow {
    static let overflowProviderCode = "context_length_exceeded"

    static var overflowErrorMessage: String {
        String(localized: "The conversation exceeds the model's context length limit. Start a new conversation or switch to a model with a larger context window.")
    }

    static func isRemoteContextOverflow(failure: ProviderFailure?, message: String?) -> Bool {
        if let failure, !failure.message.isEmpty, failure.message == SubscriptionError.payloadTooLarge(.kimiCode).errorDescription {
            return false
        }
        if let failure, failure.category == .contextOverflow { return true }
        if let status = failure?.httpStatus {
            if status == 429 || status >= 500 { return false }
            if status == 401 || status == 403 {
                let authText = [failure?.providerCode, failure?.message, failure?.upstreamMessage, message]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
                    .joined(separator: " ")
                return ProviderContextLimit.isPlanContextLimit(authText.lowercased())
            }
        }
        let combined = [failure?.providerCode, failure?.rawStopReason, failure?.message, failure?.upstreamMessage, message]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            .joined(separator: " ")
        guard !combined.isEmpty else { return false }
        if ProviderContextLimit.isInputOverflow(combined) { return true }
        let lower = combined.lowercased()
        let rateLimitSignals = ["rate_limit_error", "rate limit", "too many requests", "per minute"]
        if rateLimitSignals.contains(where: lower.contains) { return false }
        let extraSignals = [
            "exceededcontextwindowsize",
            "exceeded context window",
            "context_window_exceeded",
            "context window exceeded",
            "exceeds the maximum context",
            "too many tokens",
        ]
        return extraSignals.contains(where: lower.contains)
    }
}

/// Logs cached prompt tokens reported in a streamed SSE usage block (debug log only).
enum SubscriptionPromptCache {
    static func log(_ raw: String?) {
        guard let raw, raw.contains("\"usage\""), let counts = cachedTokens(in: raw) else { return }
        Logger.model.debugFile("prompt cache usage: prompt_tokens=\(counts.prompt.map(String.init) ?? "-") cached_tokens=\(counts.cached)")
    }

    static func cachedTokens(in raw: String) -> (prompt: Int?, cached: Int)? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return nil }
        let usage = (object["usage"] as? [String: Any]) ?? ((object["response"] as? [String: Any])?["usage"] as? [String: Any])
        guard let usage else { return nil }
        let details = (usage["prompt_tokens_details"] as? [String: Any]) ?? (usage["input_tokens_details"] as? [String: Any])
        let cached = (details?["cached_tokens"] as? NSNumber) ?? (usage["prompt_cache_hit_tokens"] as? NSNumber)
        guard let cached else { return nil }
        let prompt = (usage["prompt_tokens"] as? NSNumber) ?? (usage["input_tokens"] as? NSNumber)
        return (prompt?.intValue, cached.intValue)
    }
}

#if APP_EXTENSION
    extension String {
        var nilIfEmpty: String? {
            let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    extension NSError {
        static func localized(_ message: String, domain: String = "Model", code: Int = -1) -> NSError {
            NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    extension NSNumber {
        var isBool: Bool { CFBooleanGetTypeID() == CFGetTypeID(self) }
        var isInteger: Bool { !isBool && floor(doubleValue) == doubleValue }
    }

    struct InferenceUserCancellationError: LocalizedError {
        var errorDescription: String? { String(localized: "User cancelled the operation.") }
    }
#endif
