import UIKit

/// What the pages say about a provider and how they look. One more provider means one more of these.
struct SubscriptionProviderPage {
    struct Point {
        let icon: String
        let title: String.LocalizationValue
        let description: String.LocalizationValue
    }

    enum SignInButton {
        /// The provider prescribes it: its own words, never translated, with its logo, black on light and white on dark.
        case branded(String)
        case plain(String.LocalizationValue)
    }

    let icon: UIImage
    let signInTitle: String.LocalizationValue
    let signInSummary: String.LocalizationValue
    let signInPoints: [Point]
    let signInButton: SignInButton
}

extension SubscriptionProvider {
    var page: SubscriptionProviderPage {
        switch self {
        case .chatGPT: .chatGPT
        }
    }
}

private extension SubscriptionProviderPage {
    static let chatGPT = SubscriptionProviderPage(
        icon: .providerChatgpt,
        signInTitle: "Use Your ChatGPT Plan",
        signInSummary: "Chat with the models included in your ChatGPT plan.",
        signInPoints: [
            .init(icon: "lock", title: "Sign In on OpenAI's Page", description: "FlowDown never sees your password."),
            .init(icon: "paperplane", title: "Messages Go to OpenAI", description: "Your messages, and any pictures and files you attach, are sent to OpenAI."),
            .init(icon: "key", title: "Sign-In Stays on This Device", description: "If iCloud Sync is on, your account name and model choices appear on your other devices, where you sign in again."),
        ],
        signInButton: .branded("Continue with ChatGPT"),
    )
}
