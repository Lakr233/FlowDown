import ChatClientKit
import CryptoKit
import Foundation
#if canImport(FoundationModels)
    import FoundationModels
#endif
import KWWKAgent
import KWWKAI
import Storage

/// Context-window limits, auto-compaction thresholds, token estimation, and context-overflow classification.
enum KWWKContextPolicy {
    static let compactRatio = 0.8
    static let maxCompactThreshold = 400_000
    static let overflowProviderCode = "context_length_exceeded"

    /// Auto-compaction trigger threshold: `min(80% of contextLimit, 400,000)`.
    /// Uses `Double` arithmetic so `.infinity` (`Int32.max`) never overflows and caps cleanly at `400,000`.
    /// Returns `Int.max` when `contextLimit <= 0` so unknown/invalid limits never trigger spurious compaction.
    static func compactThreshold(for contextLimit: Int) -> Int {
        guard contextLimit > 0 else { return Int.max }
        let scaled = Double(contextLimit) * compactRatio
        if !scaled.isFinite || scaled >= Double(maxCompactThreshold) {
            return maxCompactThreshold
        }
        return max(1, Int(scaled))
    }

    /// Whether a local 100% hard overflow error is enforced before sending.
    /// `.infinity` skips local hard blocking while still running auto-compaction at 400k.
    static func enforcesHardLimit(for contextLimit: Int) -> Bool {
        contextLimit > 0 && contextLimit != ModelContextLength.infinity.rawValue
    }

    /// Adaptive recent-tail retention budget so small-window models (4k Apple Intelligence, 8k MLX) compact effectively.
    static func keepRecentTokens(for contextLimit: Int) -> Int {
        guard contextLimit > 0 else { return 512 }
        let scaled = Double(contextLimit) * 0.25
        if !scaled.isFinite || scaled >= 20_000 {
            return 20_000
        }
        return max(512, Int(scaled))
    }

    /// Adaptive summary word target scaled to the model's context window.
    static func summaryWordTarget(for contextLimit: Int) -> Int {
        if contextLimit <= 8_000 { return 300 }
        if contextLimit <= 16_000 { return 500 }
        return 900
    }

    static func compactionConfig(for contextLimit: Int) -> AgentContextCompactionConfig {
        AgentContextCompactionConfig(
            minMessages: 2,
            summaryWordTarget: summaryWordTarget(for: contextLimit),
            keepRecentTokens: keepRecentTokens(for: contextLimit),
            summaryRetryPolicy: ProviderRetryPolicy(maxAttempts: 1),
            useNativeCompaction: false,
        )
    }

    /// Reasoning level for compaction summary requests. Some wire formats encode `nil` as explicitly disabling
    /// reasoning, which reasoning-mandatory models (e.g. Kimi Code, OpenRouter xAI Grok) reject with HTTP 400.
    static func summaryReasoning(for model: KWWKAI.Model, mandatoryReasoning: Bool) -> ReasoningLevel? {
        (model.reasoning || mandatoryReasoning) ? .medium : nil
    }

    static var overflowErrorMessage: String {
        String(localized: "The conversation exceeds the model's context length limit. Start a new conversation or switch to a model with a larger context window.")
    }

    static var compactingActivityText: String {
        String(localized: "Compacting context…")
    }

    static var compactedHintText: String {
        String(localized: "Context automatically compacted.")
    }

    static var overflowError: NSError {
        NSError.localized(overflowErrorMessage, domain: String(localized: "Inference Service"), code: 1)
    }

    static var overflowProviderFailure: ProviderFailure {
        ProviderFailure(
            message: overflowErrorMessage,
            providerCode: overflowProviderCode,
            shouldRetry: false,
        )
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

    static func isRemoteContextOverflow(error: any Error) -> Bool {
        if let failure = error as? ProviderFailure {
            return isRemoteContextOverflow(failure: failure, message: failure.message)
        }
        #if canImport(FoundationModels)
            if #available(iOS 26.0, macCatalyst 26.0, *),
               let genError = error as? LanguageModelSession.GenerationError,
               case .exceededContextWindowSize = genError
            {
                return true
            }
        #endif
        let reflected = String(reflecting: error)
        if reflected.localizedCaseInsensitiveContains("exceededContextWindowSize") { return true }
        return isRemoteContextOverflow(failure: nil, message: error.localizedDescription)
    }

    /// Formats a context-overflow error with user-facing guidance while preserving any distinct server diagnostic detail.
    static func formattedOverflowError(rawDetail: String?) -> String {
        let base = overflowErrorMessage
        guard let detail = rawDetail?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            return base
        }
        if detail == base || detail.hasPrefix(base) {
            return detail
        }
        return "\(base)\n\n\(detail)"
    }

    static func isSystem(_ message: KWWKAI.Message) -> Bool {
        if case .system = message { return true }
        return false
    }

    static func isToolResult(_ message: KWWKAI.Message) -> Bool {
        if case .toolResult = message { return true }
        return false
    }

    static func isCompactionSummary(_ message: KWWKAI.Message) -> Bool {
        if case let .user(user) = message { return user.source == .compaction }
        return false
    }

    /// Whether the request answers tool calls (its last non-system message is a tool result).
    /// Must be evaluated before `KWWKRequestPasses.replacingGeneratedImages` appends transient visual carriers.
    static func followsToolCalls(_ messages: [KWWKAI.Message]) -> Bool {
        messages.last { !isSystem($0) }.map(isToolResult) ?? false
    }

    /// Estimates full request tokens (system parts + messages + tools) off the main thread.
    static func estimateTokens(
        messages: [KWWKAI.Message],
        systemParts: [String],
        tools: [ChatRequestBody.Tool],
        placement: ConversationSystemPromptBuilder.ContextPlacement,
        preservesThinking: Bool,
    ) -> Int {
        assert(!Thread.isMainThread)
        var request = systemParts.map { ChatRequestBody.Message.system(content: .text($0)) }
        request += ChatServiceBridgeRequest.messages(
            KWWKAI.Context(messages: KWWKRequestPasses.rewritingFailedTurns(messages)),
            input: [.text, .image, .audio],
            placement: placement,
        )
        return ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(
            input: request,
            tools: tools,
            includingReasoning: preservesThinking,
        )
    }

    /// Estimates tokens of trailing messages only (excluding system prompt and tools, which are already billed in prior usage).
    static func estimateMessageTokens(
        _ messages: [KWWKAI.Message],
        placement: ConversationSystemPromptBuilder.ContextPlacement,
        preservesThinking: Bool,
    ) -> Int {
        assert(!Thread.isMainThread)
        guard !messages.isEmpty else { return 0 }
        let request = ChatServiceBridgeRequest.messages(
            KWWKAI.Context(messages: KWWKRequestPasses.rewritingFailedTurns(messages)),
            input: [.text, .image, .audio],
            placement: placement,
        )
        return ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(
            input: request,
            tools: [],
            includingReasoning: preservesThinking,
        )
    }

    static func digest(_ messages: [KWWKAI.Message]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data(SHA256.hash(data: (try? encoder.encode(messages)) ?? Data()))
    }
}
