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
    /// Never signed in on this device, or signed out.
    case signInRequired(SubscriptionProvider)
    /// Signed in once, and the provider takes it no longer.
    case signInExpired(SubscriptionProvider)
    /// This plan, workspace or region cannot be used. Asking again changes nothing.
    case notEligible(SubscriptionProvider)
    case usageLimitReached(SubscriptionProvider)
    case temporarilyUnavailable(SubscriptionProvider)
    /// The provider's own words for a request it refuses.
    case requestRefused(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: String(localized: "Sign-in was canceled.")
        case .signInTimedOut: String(localized: "Signing in took too long. Try again.")
        case .signInUnavailable: String(localized: "FlowDown couldn't start signing in. Try again.")
        case let .signInFailed(reason): String(localized: "FlowDown couldn't finish signing in. Details: \(reason)")
        case let .notAllowed(provider): String(localized: "FlowDown wasn't allowed to use your \(provider.title) plan. Sign in again and allow it to continue.")
        case let .otherAccount(provider, email): String(localized: "This is a different \(provider.title) account. Sign in as \(email).")
        case .keychainUnavailable: String(localized: "FlowDown couldn't save your sign-in to this device's Keychain. Try again later.")
        case let .signInRequired(provider): String(localized: "Sign in to \(provider.title) on this device to use this model.")
        case let .signInExpired(provider): String(localized: "Your \(provider.title) sign-in has expired. Sign in again to continue.")
        case let .notEligible(provider): String(localized: "Your \(provider.title) plan can't be used in FlowDown. Your plan, workspace, or region may not support it.")
        case let .usageLimitReached(provider): String(localized: "Usage limit reached") + "\n" + String(localized: "Review your plan or this app's limit in \(provider.title) settings.")
        case let .temporarilyUnavailable(provider): String(localized: "\(provider.title) is temporarily unavailable. Try again later.")
        case let .requestRefused(message): message
        }
    }
}
