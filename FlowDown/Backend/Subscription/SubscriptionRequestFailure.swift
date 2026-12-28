import Foundation
import KWWKAI
import Storage

/// What the provider's refusals mean, from an answer with an error status and from an event in the middle of a reply.
enum SubscriptionRequestFailure {
    static let usageLimitCode = "subscription_sharing_usage_limit_exceeded"
    static let signInExpiredCode = "subscription_sharing_invalid_user"
    static let balanceOrLimitCode = "subscription_balance_or_limit_reached"
    static let subscriptionUnavailableCode = "subscription_unavailable"

    /// What an answer or an event says about its error.
    struct Details: Equatable {
        var code: String?
        var httpCode: Int?
        var type: String?
        var limitSource: String?
        var message: String?
        var param: String?
        /// Whether it came as an error object. A request turned away before the model saw it only has a `detail` text.
        var isErrorObject = false

        init(
            code: String? = nil,
            httpCode: Int? = nil,
            type: String? = nil,
            limitSource: String? = nil,
            message: String? = nil,
            param: String? = nil,
            isErrorObject: Bool = false,
        ) {
            self.code = code
            self.httpCode = httpCode
            self.type = type
            self.limitSource = limitSource
            self.message = message
            self.param = param
            self.isErrorObject = isErrorObject
        }

        init(_ root: [String: Any]) {
            let holder = root["response"] as? [String: Any] ?? root
            let error = holder["error"] as? [String: Any] ?? holder
            func text(_ value: Any?) -> String? {
                (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            }
            if let numericCode = error["code"] as? Int {
                httpCode = numericCode
                code = nil
            } else {
                code = text(error["code"])
            }
            type = text(error["type"]) ?? text(root["type"])
            let metadata = error["metadata"] as? [String: Any]
            limitSource = text(metadata?["limit_source"]) ?? text(error["limit_source"])
            message = text(error["message"])
            param = text(error["param"])
            isErrorObject = code != nil || httpCode != nil || text(error["type"]) != nil || message != nil
            if message == nil { message = text(root["detail"]) ?? text(holder["error"]) }
        }
    }

    /// `status` is nil for an error in the middle of a reply.
    static func error(status: Int?, details: Details, provider: SubscriptionProvider) -> SubscriptionError {
        switch provider {
        case .chatGPT:
            chatGPTError(status: status, details: details)
        case .openRouter:
            openRouterError(status: status ?? details.httpCode, details: details)
        case .kimiCode:
            kimiCodeError(status: status ?? details.httpCode, details: details)
        case .openCodeGo, .openCodeZen:
            openCodeError(status: status ?? details.httpCode, details: details, provider: provider)
        default:
            genericProviderError(status: status ?? details.httpCode, details: details, provider: provider)
        }
    }

    private static func chatGPTError(status: Int?, details: Details) -> SubscriptionError {
        switch details.code ?? "" {
        case usageLimitCode: return .usageLimitReached(.chatGPT)
        case "subscription_sharing_user_not_eligible", "subscription_sharing_route_not_supported": return .notEligible(.chatGPT)
        case let code where code.hasPrefix("chatpass_v2_"): return .notEligible(.chatGPT)
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": return .temporarilyUnavailable(.chatGPT)
        case signInExpiredCode: return .signInExpired(.chatGPT)
        default: break
        }
        switch status {
        case 401: return .signInExpired(.chatGPT)
        case 403 where !details.isErrorObject: return .notEligible(.chatGPT)
        case 503: return .temporarilyUnavailable(.chatGPT)
        default: break
        }
        // The list can have models of the new sign-in, which another device put there. Signing in again gets them.
        if status == 404 || details.param == "model" || details.code?.hasPrefix("model_not") == true { return .signInExpired(.chatGPT) }
        return fallbackError(status: status, details: details, provider: .chatGPT)
    }

    /// For somebody who signed in the way Codex does. Why ChatGPT refuses a request only its own words tell.
    static func codexError(status: Int?, details: Details) -> SubscriptionError {
        switch details.code ?? "" {
        case "usage_limit_reached": return .usageLimitReached(.chatGPT)
        case "server_is_overloaded", "slow_down": return .temporarilyUnavailable(.chatGPT)
        default: break
        }
        if status == 401 { return .signInExpired(.chatGPT) }
        if let status, status >= 500 { return .temporarilyUnavailable(.chatGPT) }
        var details = details
        details.message = codexWords(in: details.message)
        return fallbackError(status: status, details: details, provider: .chatGPT)
    }

    /// kwwk hands over the whole body when it finds no message there: ChatGPT may have put one in `detail`, and a page in
    /// front of ChatGPT is nothing to read.
    private static func codexWords(in message: String?) -> String? {
        guard let message, !message.hasPrefix("<") else { return nil }
        guard message.hasPrefix("{") else { return message }
        let body = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any]
        return (body?["detail"] as? String)?.nilIfEmpty
    }

    private static func openRouterError(status: Int?, details: Details) -> SubscriptionError {
        let limitSource = details.limitSource?.lowercased()
        switch status {
        case 401:
            return .signInExpired(.openRouter)
        case 402:
            if limitSource == "openrouter_in_flight_budget" {
                return .temporarilyUnavailable(.openRouter)
            }
            return .balanceOrLimitReached(.openRouter)
        case 403:
            if let limitSource, limitSource == "openrouter_key_limit" || limitSource.hasSuffix("_budget") {
                return .balanceOrLimitReached(.openRouter)
            }
            return .requestRefused(details.message ?? "HTTP 403")
        case 429:
            return details.message.map(SubscriptionError.requestRefused) ?? .temporarilyUnavailable(.openRouter)
        case 502, 503:
            return .temporarilyUnavailable(.openRouter)
        default:
            break
        }
        return fallbackError(status: status, details: details, provider: .openRouter)
    }

    private static func kimiCodeError(status: Int?, details: Details) -> SubscriptionError {
        switch status {
        case 401:
            return .signInExpired(.kimiCode)
        case 400:
            if details.message?.contains("2097152") == true || details.code?.contains("2097152") == true {
                return .payloadTooLarge(.kimiCode)
            }
        case 413:
            return .payloadTooLarge(.kimiCode)
        case 403:
            return .requestRefused(details.message ?? "HTTP 403")
        case 429:
            let combined = [details.message, details.code, details.type].compactMap(\.self).joined(separator: " ").lowercased()
            let transientMarkers = ["concurrent", "overloaded", "overload", "in flight"]
            if transientMarkers.contains(where: combined.contains) {
                return .temporarilyUnavailable(.kimiCode)
            }
            let quotaMarkers = ["5-hour", "5 hour", "weekly", "monthly", "credit", "quota", "balance", "limit reached", "usage limit"]
            if quotaMarkers.contains(where: combined.contains) {
                return .usageLimitReached(.kimiCode)
            }
            return details.message.map(SubscriptionError.requestRefused) ?? .temporarilyUnavailable(.kimiCode)
        case 503:
            return .temporarilyUnavailable(.kimiCode)
        default:
            break
        }
        return fallbackError(status: status, details: details, provider: .kimiCode)
    }

    private static func openCodeError(status: Int?, details: Details, provider: SubscriptionProvider) -> SubscriptionError {
        switch status {
        case 401:
            return .signInExpired(provider)
        case 402, 429:
            return .usageLimitReached(provider)
        case 403:
            let isEntitlement = details.type?.caseInsensitiveCompare("EntitlementError") == .orderedSame
                || details.code?.caseInsensitiveCompare("EntitlementError") == .orderedSame
                || details.message?.localizedCaseInsensitiveContains("entitlementerror") == true
                || details.message?.localizedCaseInsensitiveContains("subscription required") == true
            if isEntitlement { return .subscriptionUnavailable(provider) }
            return .requestRefused(details.message ?? "HTTP 403")
        case 503:
            return .temporarilyUnavailable(provider)
        default:
            break
        }
        return fallbackError(status: status, details: details, provider: provider)
    }

    private static func genericProviderError(status: Int?, details: Details, provider: SubscriptionProvider) -> SubscriptionError {
        switch status {
        case 401:
            return .signInExpired(provider)
        case 402:
            return .usageLimitReached(provider)
        case 429:
            return .usageLimitReached(provider)
        case 502, 503, 504:
            return .temporarilyUnavailable(provider)
        default:
            break
        }
        return fallbackError(status: status, details: details, provider: provider)
    }

    private static func fallbackError(status: Int?, details: Details, provider: SubscriptionProvider) -> SubscriptionError {
        guard let message = details.message else {
            if let status, status < 500, status != 429 { return .requestRefused("HTTP \(status)") }
            return .temporarilyUnavailable(provider)
        }
        if let param = details.param, !message.contains(param) { return .requestRefused("\(message) (\(param))") }
        return .requestRefused(message)
    }

    /// The one code of the errors a conversation shows as a `SubscriptionNotice`, however they were met.
    /// ChatGPT uses the bare OpenAI codes for backward compatibility; other providers append `:<provider>`.
    static func code(of error: any Error) -> String? {
        guard let sub = error as? SubscriptionError else {
            return (error as? ProviderFailure)?.providerCode
        }
        switch sub {
        case let .usageLimitReached(provider):
            return provider == .chatGPT ? usageLimitCode : "\(usageLimitCode):\(provider.rawValue)"
        case let .balanceOrLimitReached(provider):
            return "\(balanceOrLimitCode):\(provider.rawValue)"
        case let .subscriptionUnavailable(provider):
            return "\(subscriptionUnavailableCode):\(provider.rawValue)"
        case let .signInExpired(provider):
            return provider == .chatGPT ? signInExpiredCode : "\(signInExpiredCode):\(provider.rawValue)"
        default:
            return nil
        }
    }

    /// kwwk's error for `error`: its text is what the person reads, and nothing is asked again. The code stays beside it, so
    /// a reply that met a notice-worthy limit or expiry can be told from the others in every language.
    static func failure(
        _ error: SubscriptionError,
        status: Int? = nil,
        code: String? = nil,
        requestID: String? = nil,
        upstreamMessage: String? = nil,
    ) -> ProviderFailure {
        ProviderFailure(
            message: error.errorDescription ?? "",
            httpStatus: status,
            providerCode: Self.code(of: error) ?? code,
            requestId: requestID,
            shouldRetry: false,
            upstreamMessage: upstreamMessage,
        )
    }

    static func failure(status: Int, body: Data, requestID: String?, provider: SubscriptionProvider) -> ProviderFailure {
        let jsonRoot = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let details = Details(jsonRoot ?? [:])
        let plainText: String? = (jsonRoot == nil && (status == 400 || status == 413))
            ? String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            : nil

        // Preserve Kimi Code's 2 MB payload limit (413 or 400 mentioning 2097152) ahead of generic context overflow.
        if provider == .kimiCode {
            let isPayloadTooLarge = status == 413
                || (status == 400 && (
                    details.message?.contains("2097152") == true
                        || details.code?.contains("2097152") == true
                        || plainText?.contains("2097152") == true
                ))
            if isPayloadTooLarge {
                return failure(
                    .payloadTooLarge(.kimiCode),
                    status: status,
                    code: nil,
                    requestID: requestID,
                )
            }
        }

        let effectiveMessage = details.message ?? plainText
        let rawFailure = ProviderFailure(
            message: effectiveMessage ?? "",
            httpStatus: status,
            providerCode: details.code,
            requestId: requestID,
            shouldRetry: false,
            upstreamMessage: effectiveMessage,
        )
        let isOverflow = SubscriptionContextOverflow.isRemoteContextOverflow(failure: rawFailure, message: effectiveMessage)
        if isOverflow {
            let candidate = ProviderFailure(
                message: effectiveMessage ?? SubscriptionContextOverflow.overflowErrorMessage,
                httpStatus: status == 401 ? 400 : status,
                providerCode: details.code ?? SubscriptionContextOverflow.overflowProviderCode,
                requestId: requestID,
                shouldRetry: false,
                upstreamMessage: effectiveMessage,
            )
            if candidate.category == .contextOverflow { return candidate }
            return ProviderFailure(
                message: effectiveMessage ?? SubscriptionContextOverflow.overflowErrorMessage,
                httpStatus: 400,
                providerCode: SubscriptionContextOverflow.overflowProviderCode,
                requestId: requestID,
                shouldRetry: false,
                upstreamMessage: effectiveMessage,
            )
        }
        let mapped = error(status: status, details: details, provider: provider)
        let resolvedCode = Self.code(of: mapped) ?? details.code
        return failure(
            mapped,
            status: status,
            code: resolvedCode,
            requestID: requestID,
        )
    }

    // MARK: Events

    enum Outcome {
        case goesOn
        /// A Chat Completions chunk with a terminal `finish_reason`; keep reading for trailing usage frames and `[DONE]`.
        case finishedChunk
        /// The reply is over: complete, or cut by a limit the clients know how to tell.
        case finished
        case failed(ProviderFailure)
    }

    private static let finalResponsesTypes = ["response.completed", "response.incomplete", "response.failed", "response.error", "error"]

    static func outcome(
        of message: SSEMessage,
        provider: SubscriptionProvider,
        responseFormat: CloudModel.ResponseFormat = .responses,
    ) -> Outcome {
        switch responseFormat {
        case .responses:
            return responsesOutcome(of: message, provider: provider)
        case .chatCompletions:
            return chatCompletionsOutcome(of: message, provider: provider)
        }
    }

    private static func responsesOutcome(of message: SSEMessage, provider: SubscriptionProvider) -> Outcome {
        // Most events are pieces of text: only one that may end the reply is parsed.
        guard finalResponsesTypes.contains(where: { message.event == $0 || message.data.contains("\"\($0)\"") }),
              let root = (try? JSONSerialization.jsonObject(with: Data(message.data.utf8))) as? [String: Any]
        else { return .goesOn }
        switch root["type"] as? String ?? message.event {
        case "response.completed", "response.incomplete":
            return .finished
        case "response.failed", "response.error", "error":
            let details = Details(root)
            return .failed(failure(error(status: nil, details: details, provider: provider), code: details.code))
        default:
            return .goesOn
        }
    }

    private static func chatCompletionsOutcome(of message: SSEMessage, provider: SubscriptionProvider) -> Outcome {
        let trimmed = message.data.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[DONE]" { return .finished }
        guard trimmed.contains("\"error\"") || trimmed.contains("\"finish_reason\""),
              let root = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
        else { return .goesOn }

        if let rawError = root["error"], !(rawError is NSNull) {
            let details = Details(root)
            return .failed(failure(error(status: nil, details: details, provider: provider), status: details.httpCode, code: details.code))
        }
        if let choices = root["choices"] as? [[String: Any]], let first = choices.first,
           let finishReason = (first["finish_reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        {
            if finishReason == "error" {
                let errorRoot = (first["error"] as? [String: Any]).map { ["error": $0] } ?? root
                let details = Details(errorRoot)
                return .failed(failure(error(status: nil, details: details, provider: provider), status: details.httpCode, code: details.code))
            }
            return .finishedChunk
        }
        return .goesOn
    }
}
