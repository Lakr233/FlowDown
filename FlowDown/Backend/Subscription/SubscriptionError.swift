import Foundation

/// What can go wrong between FlowDown and a subscription, in the words the person reads.
enum SubscriptionError: Error, LocalizedError, Equatable {
    /// The person closed the sign-in page. Nothing to tell them.
    case cancelled
    case signInTimedOut
    /// No port to receive the sign-in on.
    case signInUnavailable
    /// An answer that is not what was asked for. The text is for the log and the details, it holds no token or address.
    case signInFailed(String)
    /// Signed in, but the plan may not be used.
    case notAllowed(SubscriptionProvider)
    /// Signed in again as somebody else.
    case otherAccount(SubscriptionProvider, email: String)
    case keychainUnavailable
    /// The device has not been unlocked since restart and the Keychain cannot be read yet.
    case deviceLocked
    /// Never signed in on this device, or signed out.
    case signInRequired(SubscriptionProvider)
    /// Signed in once, and the provider takes it no longer.
    case signInExpired(SubscriptionProvider)
    /// This plan, workspace or region cannot be used. Asking again changes nothing.
    case notEligible(SubscriptionProvider)
    case usageLimitReached(SubscriptionProvider)
    /// Prepaid balance or authorization token spending limit reached (for example OpenRouter 402/403).
    case balanceOrLimitReached(SubscriptionProvider)
    /// Subscription entitlement is missing or inactive (for example OpenCode Go 403 `EntitlementError`).
    case subscriptionUnavailable(SubscriptionProvider)
    /// Request body exceeds the provider's hard size limit (for example Kimi Code 2 MB limit).
    case payloadTooLarge(SubscriptionProvider)
    case temporarilyUnavailable(SubscriptionProvider)
    /// The provider's own words for a request it refuses.
    case requestRefused(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            String(localized: "Sign-in was canceled.")
        case .signInTimedOut:
            String(localized: "Signing in took too long. Try again.")
        case .signInUnavailable:
            String(localized: "FlowDown couldn't start signing in. Try again.")
        case let .signInFailed(reason):
            String(localized: "FlowDown couldn't finish signing in. Details: \(reason)")
        case let .notAllowed(provider):
            if provider == .openRouter {
                String(localized: "FlowDown wasn't allowed to access your OpenRouter account. Sign in again and allow it to continue.")
            } else {
                String(localized: "FlowDown wasn't allowed to use your \(provider.title) plan. Sign in again and allow it to continue.")
            }
        case let .otherAccount(provider, email):
            String(localized: "This is a different \(provider.title) account. Sign in as \(email).")
        case .keychainUnavailable:
            String(localized: "FlowDown couldn't save your sign-in to this device's Keychain. Try again later.")
        case .deviceLocked:
            String(localized: "Unlock your device to use this subscription.")
        case let .signInRequired(provider):
            if provider.isTokenSignIn {
                String(localized: "Enter an authorization token for \(provider.title) on this device to use this model.")
            } else {
                String(localized: "Sign in to \(provider.title) on this device to use this model.")
            }
        case let .signInExpired(provider):
            if provider.isTokenSignIn {
                String(localized: "Your \(provider.title) authorization token is no longer valid. Update your token to continue.")
            } else {
                String(localized: "Your \(provider.title) sign-in has expired. Sign in again to continue.")
            }
        case let .notEligible(provider):
            String(localized: "Your \(provider.title) plan can't be used in FlowDown. Your plan, workspace, or region may not support it.")
        case let .usageLimitReached(provider):
            switch provider {
            case .chatGPT:
                String(localized: "Usage limit reached") + "\n" + String(localized: "Review your plan or this app's limit in \(provider.title) settings.")
            case .kimiCode:
                String(localized: "Usage limit reached") + "\n" + String(localized: "Review your usage or add quota in the Kimi Code Console.")
            case .openCodeGo, .openCodeZen:
                String(localized: "Usage limit reached") + "\n" + String(localized: "Review your subscription usage in the OpenCode Console.")
            case .openRouter:
                String(localized: "Balance or limit reached") + "\n" + String(localized: "Review your OpenRouter balance or this token's limit.")
            default:
                String(localized: "Usage limit reached") + "\n" + String(localized: "Review your usage in \(provider.title) settings.")
            }
        case let .balanceOrLimitReached(provider):
            if provider == .openRouter {
                String(localized: "Balance or limit reached") + "\n" + String(localized: "Review your OpenRouter balance or this token's limit.")
            } else {
                String(localized: "Usage limit reached") + "\n" + String(localized: "Review your usage in \(provider.title) settings.")
            }
        case let .subscriptionUnavailable(provider):
            String(localized: "\(provider.title) subscription unavailable") + "\n" + String(localized: "Make sure this workspace has an active \(provider.title) subscription.")
        case let .payloadTooLarge(provider):
            String(localized: "Your message or attachments exceed \(provider.title)'s request size limit. Try sending fewer or smaller images.")
        case let .temporarilyUnavailable(provider):
            String(localized: "\(provider.title) is temporarily unavailable. Try again later.")
        case let .requestRefused(message):
            message
        }
    }
}
