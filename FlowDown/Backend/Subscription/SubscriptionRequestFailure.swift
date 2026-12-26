import Foundation
import KWWKAI

/// What the provider's refusals mean, from an answer with an error status and from an event in the middle of a reply
/// (https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery).
enum SubscriptionRequestFailure {
    static let usageLimitCode = "subscription_sharing_usage_limit_exceeded"
    static let signInExpiredCode = "subscription_sharing_invalid_user"

    /// What an answer or an event says about its error.
    struct Details: Equatable {
        var code: String?
        var message: String?
        var param: String?
        /// Whether it came as an error object. A request turned away before the model saw it only has a `detail` text.
        var isErrorObject = false

        init(code: String? = nil, message: String? = nil, param: String? = nil, isErrorObject: Bool = false) {
            self.code = code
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
            code = text(error["code"])
            message = text(error["message"])
            param = text(error["param"])
            isErrorObject = code != nil || message != nil
            if message == nil { message = text(root["detail"]) ?? text(holder["error"]) }
        }
    }

    /// `status` is nil for an error in the middle of a reply.
    static func error(status: Int?, details: Details, provider: SubscriptionProvider) -> SubscriptionError {
        switch details.code ?? "" {
        case usageLimitCode: return .usageLimitReached(provider)
        case "subscription_sharing_user_not_eligible", "subscription_sharing_route_not_supported": return .notEligible(provider)
        case let code where code.hasPrefix("chatpass_v2_"): return .notEligible(provider)
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": return .temporarilyUnavailable(provider)
        case signInExpiredCode: return .signInExpired(provider)
        default: break
        }
        switch status {
        case 401: return .signInExpired(provider)
        case 403 where !details.isErrorObject: return .notEligible(provider)
        case 503: return .temporarilyUnavailable(provider)
        default: break
        }
        guard let message = details.message else {
            if let status, status < 500, status != 429 { return .requestRefused("HTTP \(status)") }
            return .temporarilyUnavailable(provider)
        }
        if let param = details.param, !message.contains(param) { return .requestRefused("\(message) (\(param))") }
        return .requestRefused(message)
    }

    /// The one code of the errors a conversation shows as a `SubscriptionNotice`, however they were met.
    static func code(of error: any Error) -> String? {
        switch error as? SubscriptionError {
        case .usageLimitReached: usageLimitCode
        case .signInExpired: signInExpiredCode
        default: (error as? ProviderFailure)?.providerCode
        }
    }

    /// kwwk's error for `error`: its text is what the person reads, and nothing is asked again. The code stays beside it, so
    /// a reply that met the usage limit can be told from the others in every language.
    static func failure(_ error: SubscriptionError, status: Int? = nil, code: String? = nil, requestID: String? = nil) -> ProviderFailure {
        ProviderFailure(message: error.errorDescription ?? "", httpStatus: status, providerCode: Self.code(of: error) ?? code, requestId: requestID, shouldRetry: false)
    }

    static func failure(status: Int, body: Data, requestID: String?, provider: SubscriptionProvider) -> ProviderFailure {
        let details = Details((try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:])
        return failure(error(status: status, details: details, provider: provider), status: status, code: details.code, requestID: requestID)
    }

    // MARK: Events

    enum Outcome {
        case goesOn
        /// The reply is over: complete, or cut by a limit the clients know how to tell.
        case finished
        case failed(ProviderFailure)
    }

    private static let finalTypes = ["response.completed", "response.incomplete", "response.failed", "response.error", "error"]

    static func outcome(of message: SSEMessage, provider: SubscriptionProvider) -> Outcome {
        // Most events are pieces of text: only one that may end the reply is parsed.
        guard finalTypes.contains(where: { message.event == $0 || message.data.contains("\"\($0)\"") }),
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
}
