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
    let manageUsageDescription: String.LocalizationValue
    let modelsFooter: String.LocalizationValue
    let signOutRowDescription: String.LocalizationValue
    let signOutConfirmMessage: String.LocalizationValue
}

extension SubscriptionProvider {
    var page: SubscriptionProviderPage {
        switch self {
        case .chatGPT: .chatGPT
        case .openRouter: .openRouter
        case .kimiCode: .kimiCode
        case .openCodeGo: .openCodeGo
        }
    }
}

private extension SubscriptionProviderPage {
    private static let chatGPTName = SubscriptionProvider.chatGPT.title
    private static let openCodeName = "OpenCode"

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
        manageUsageDescription: "View your usage or adjust FlowDown's limit in \(chatGPTName) settings.",
        modelsFooter: "Models you turn off don't appear in the model menu. The model list comes from \(chatGPTName) and updates automatically.",
        signOutRowDescription: "Sign out on this device. The account and its models are kept.",
        signOutConfirmMessage: "You'll need to sign in again to use these models on this device.",
    )

    static let openRouter = SubscriptionProviderPage(
        icon: .providerOpenrouter,
        signInTitle: "Use Your OpenRouter Account",
        signInSummary: "Sign in to OpenRouter to chat using your own balance.",
        signInPoints: [
            .init(icon: "lock", title: "Sign In on OpenRouter's Page", description: "FlowDown never sees your password."),
            .init(icon: "paperplane", title: "Messages Go to OpenRouter", description: "Your messages, and any pictures and files you attach, are sent to OpenRouter."),
            .init(icon: "key", title: "Token Stays on This Device", description: "If iCloud Sync is on, your account and model choices appear on your other devices, where you sign in again."),
        ],
        signInButton: .plain("Continue with OpenRouter"),
        manageUsageDescription: "View your balance, adjust limits, or revoke this authorization token in OpenRouter.",
        modelsFooter: "Models you turn off don't appear in the model menu.",
        signOutRowDescription: "Sign out on this device. Your account and model choices are kept. You can also revoke this authorization token in OpenRouter settings.",
        signOutConfirmMessage: "You'll need to sign in again to use these models on this device. You can also revoke this authorization token in OpenRouter settings.",
    )

    static let kimiCode = SubscriptionProviderPage(
        icon: .providerKimi,
        signInTitle: "Use Your Kimi Code Plan",
        signInSummary: "Connect your Kimi Code membership with an authorization token from the Kimi Code Console.",
        signInPoints: [
            .init(icon: "lock", title: "Create a Token in Kimi Code Console", description: "Generate an authorization token in your Kimi Code Console and paste it above."),
            .init(icon: "paperplane", title: "Messages Go to Kimi", description: "Your messages, and any pictures and files you attach, are sent to Kimi."),
            .init(icon: "key", title: "Token Stays on This Device", description: "If iCloud Sync is on, your account and model choices appear on your other devices, where you enter the token again."),
        ],
        signInButton: .plain("Continue"),
        manageUsageDescription: "View your quota or manage authorization tokens in the Kimi Code Console.",
        modelsFooter: "Models you turn off don't appear in the model menu.",
        signOutRowDescription: "Sign out on this device. The account and its models are kept.",
        signOutConfirmMessage: "You'll need to enter your authorization token again to use these models on this device.",
    )

    static let openCodeGo = SubscriptionProviderPage(
        icon: .providerOpencode,
        signInTitle: "Use Your OpenCode Go Plan",
        signInSummary: "Connect your OpenCode Go subscription with an authorization token from the OpenCode Console.",
        signInPoints: [
            .init(icon: "lock", title: "Create a Token in OpenCode Console", description: "Use the default Models only permission in the OpenCode Console and paste the token above."),
            .init(icon: "paperplane", title: "Messages Go to OpenCode", description: "Your messages, and any pictures and files you attach, are sent to OpenCode."),
            .init(icon: "key", title: "Token Stays on This Device", description: "If iCloud Sync is on, your account and model choices appear on your other devices, where you enter the token again."),
        ],
        signInButton: .plain("Continue"),
        manageUsageDescription: "View your quota or manage authorization tokens in the OpenCode Console.",
        modelsFooter: "Models you turn off don't appear in the model menu. The model list comes from \(openCodeName) and updates automatically.",
        signOutRowDescription: "Sign out on this device. The account and its models are kept.",
        signOutConfirmMessage: "You'll need to enter your authorization token again to use these models on this device.",
    )
}
