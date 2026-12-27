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
        case .openCodeZen: .tokenPlan(provider: self, icon: .providerOpencode, serviceName: "OpenCode", consoleName: "OpenCode Console")
        case .fireworksNexus: .tokenPlan(provider: self, icon: Self.symbol("flame"), serviceName: "Fireworks", consoleName: "Fireworks Nexus")
        case .claude: .oauthPlan(provider: self, icon: Self.symbol("sparkles"), serviceName: "Anthropic", extraPoint: nil)
        case .githubCopilot: .deviceCodePlan(provider: self, icon: Self.symbol("chevron.left.forwardslash.chevron.right"), serviceName: "GitHub")
        case .cursor: .oauthPlan(provider: self, icon: Self.symbol("cursorarrow.rays"), serviceName: "Cursor", extraPoint: nil)
        case .devin: .oauthPlan(provider: self, icon: Self.symbol("terminal"), serviceName: "Devin", extraPoint: nil)
        case .kiro: .oauthPlan(provider: self, icon: Self.symbol("bolt.horizontal"), serviceName: "Kiro", extraPoint: nil)
        case .qoder: .oauthPlan(provider: self, icon: Self.symbol("cpu"), serviceName: "Qoder", extraPoint: nil)
        case .workBuddy: .oauthPlan(provider: self, icon: Self.symbol("briefcase"), serviceName: "WorkBuddy", extraPoint: nil)
        case .trae: .oauthPlan(provider: self, icon: Self.symbol("hammer"), serviceName: "Trae", extraPoint: nil)
        case .raccoon: .oauthPlan(provider: self, icon: Self.symbol("pawprint"), serviceName: "Raccoon", extraPoint: nil)
        case .xai: .deviceCodePlan(provider: self, icon: Self.symbol("wand.and.stars"), serviceName: "xAI")
        case .googleAIUltra:
            .oauthPlan(
                provider: self,
                icon: Self.symbol("globe"),
                serviceName: "Google",
                extraPoint: .init(
                    icon: "info.circle",
                    title: "Google Unpaid Services Terms",
                    description: "Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: Google may log and review prompts and responses.",
                ),
            )
        case .zai: .oauthPlan(provider: self, icon: Self.symbol("square.grid.2x2"), serviceName: "Z.AI", extraPoint: nil)
        }
    }

    private static func symbol(_ name: String) -> UIImage {
        UIImage(systemName: name)?.withRenderingMode(.alwaysTemplate) ?? UIImage(systemName: "person.crop.circle")!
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
        signInSummary: "Chat with the models included in your \(SubscriptionProvider.kimiCode.title) subscription.",
        signInPoints: [
            .init(icon: "lock", title: "Sign In on Kimi's Page", description: "FlowDown never sees your password."),
            .init(icon: "paperplane", title: "Messages Go to Kimi", description: "Your messages, and any pictures and files you attach, are sent to Kimi."),
            .init(icon: "key", title: "Sign-In Stays on This Device", description: "If iCloud Sync is on, your account name and model choices appear on your other devices, where you sign in again."),
        ],
        signInButton: .plain("Continue with \(SubscriptionProvider.kimiCode.title)"),
        manageUsageDescription: "View your quota or manage authorization tokens in the Kimi Code Console.",
        modelsFooter: "Models you turn off don't appear in the model menu.",
        signOutRowDescription: "Sign out on this device. The account and its models are kept.",
        signOutConfirmMessage: "You'll need to sign in again to use these models on this device.",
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

    static func oauthPlan(
        provider: SubscriptionProvider,
        icon: UIImage,
        serviceName: String,
        extraPoint: Point?,
    ) -> SubscriptionProviderPage {
        let title = provider.title
        var points: [Point] = [
            .init(icon: "lock", title: "Sign In on \(serviceName)'s Page", description: "FlowDown never sees your password."),
            .init(icon: "paperplane", title: "Messages Go to \(serviceName)", description: "Your messages, and any pictures and files you attach, are sent to \(serviceName)."),
            .init(icon: "key", title: "Sign-In Stays on This Device", description: "If iCloud Sync is on, your account name and model choices appear on your other devices, where you sign in again."),
        ]
        if let extraPoint { points.append(extraPoint) }
        return SubscriptionProviderPage(
            icon: icon,
            signInTitle: "Use Your \(title) Plan",
            signInSummary: "Chat with the models included in your \(title) subscription.",
            signInPoints: points,
            signInButton: .plain("Continue with \(title)"),
            manageUsageDescription: "View your usage or manage your subscription in \(title) settings.",
            modelsFooter: "Models you turn off don't appear in the model menu.",
            signOutRowDescription: "Sign out on this device. The account and its models are kept.",
            signOutConfirmMessage: "You'll need to sign in again to use these models on this device.",
        )
    }

    static func deviceCodePlan(
        provider: SubscriptionProvider,
        icon: UIImage,
        serviceName: String,
    ) -> SubscriptionProviderPage {
        let title = provider.title
        return SubscriptionProviderPage(
            icon: icon,
            signInTitle: "Use Your \(title) Plan",
            signInSummary: "Chat with the models included in your \(title) subscription.",
            signInPoints: [
                .init(icon: "lock", title: "Sign In on \(serviceName)'s Page", description: "FlowDown never sees your password."),
                .init(icon: "paperplane", title: "Messages Go to \(serviceName)", description: "Your messages, and any pictures and files you attach, are sent to \(serviceName)."),
                .init(icon: "key", title: "Sign-In Stays on This Device", description: "If iCloud Sync is on, your account name and model choices appear on your other devices, where you sign in again."),
            ],
            signInButton: .plain("Continue with \(title)"),
            manageUsageDescription: "View your usage or manage your subscription in \(title) settings.",
            modelsFooter: "Models you turn off don't appear in the model menu.",
            signOutRowDescription: "Sign out on this device. The account and its models are kept.",
            signOutConfirmMessage: "You'll need to sign in again to use these models on this device.",
        )
    }

    static func tokenPlan(
        provider: SubscriptionProvider,
        icon: UIImage,
        serviceName: String,
        consoleName: String,
    ) -> SubscriptionProviderPage {
        let title = provider.title
        return SubscriptionProviderPage(
            icon: icon,
            signInTitle: "Use Your \(title) Plan",
            signInSummary: "Connect your \(title) subscription with an authorization token from \(consoleName).",
            signInPoints: [
                .init(icon: "lock", title: "Create a Token in \(consoleName)", description: "Generate an authorization token in \(consoleName) and paste it above."),
                .init(icon: "paperplane", title: "Messages Go to \(serviceName)", description: "Your messages, and any pictures and files you attach, are sent to \(serviceName)."),
                .init(icon: "key", title: "Token Stays on This Device", description: "If iCloud Sync is on, your account and model choices appear on your other devices, where you enter the token again."),
            ],
            signInButton: .plain("Continue"),
            manageUsageDescription: "View your usage or manage authorization tokens in \(consoleName).",
            modelsFooter: "Models you turn off don't appear in the model menu.",
            signOutRowDescription: "Sign out on this device. The account and its models are kept.",
            signOutConfirmMessage: "You'll need to enter your authorization token again to use these models on this device.",
        )
    }
}
