import ConfigurableKit
import UIKit

extension SettingController.SettingContent {
    class SupportController: SettingPageController {
        init() { super.init(title: "Contact Us") }

        override func setupContentViews() {
            super.setupContentViews()
            addSeparator()

            let sections: [(String.LocalizationValue, [ConfigurableObject])] = [
                ("Read Documents", [
                    .init(icon: "safari", title: "Open Documentation", explain: "We provided a comprehensive documentation to help you understand how to use this app effectively.", ephemeralAnnotation: .link(title: "Open...", url: URL(string: "https://flowdown.ai/docs/")!)),
                    .init(icon: "hand.wave", title: "Show Welcome Screen", explain: "See the welcome screen again. Your settings won't change.", ephemeralAnnotation: .action { Self.showWelcomeScreen(from: $0) }),
                ]),
                ("Contact Us", [
                    .init(icon: "envelope", title: "Email", explain: "Send us an email.", ephemeralAnnotation: .link(title: "Open...", url: URL(string: "mailto:flowdownapp@qaq.wiki")!)),
                    .init(icon: "safari", title: "\("GitHub")", explain: "Leave a message on GitHub issue.", ephemeralAnnotation: .link(title: "Open...", url: URL(string: "https://github.com/Lakr233/FlowDown/issues")!)),
                    .init(icon: "bubble.left", title: "\("Discord")", explain: "Join our Discord server.", ephemeralAnnotation: .link(title: "Open...", url: URL(string: "https://discord.gg/UHKMRyJcgc")!)),
                    .init(icon: "doc.richtext", title: "View Logs", explain: "Inspect recent application logs for troubleshooting.", ephemeralAnnotation: .page { LogViewerController() }),
                ]),
                ("Agreements", [
                    .init(icon: "lock", title: "Privacy Policy", explain: "Tells you how we handle your data.", ephemeralAnnotation: .page { Self.bundledMarkdownController(resource: "PrivacyPolicy", title: "Privacy Policy", wrap: true) }),
                ]),
                ("Software Resources", [
                    .init(icon: "flag.filled.and.flag.crossed", title: "Open Source Licenses", explain: "These are the open-source licenses for the frameworks used in this app.", ephemeralAnnotation: .page { Self.bundledMarkdownController(resource: "OpenSourceLicenses", title: "Open Source Licenses", wrap: false) }),
                ]),
            ]

            for (title, objects) in sections {
                addHeader(title)
                addRows(objects)
            }
        }

        private static func bundledMarkdownController(resource: String, title: String.LocalizationValue, wrap: Bool) -> CodeEditorController {
            let text = Bundle.main.url(forResource: resource, withExtension: "md").flatMap { try? String(contentsOf: $0) }
                ?? String(localized: "Resource not found, please check your installation.")
            let controller = CodeEditorController(language: "markdown", text: text)
            controller.title = String(localized: title)
            controller.textView.isLineWrappingEnabled = wrap
            controller.textView.isEditable = false
            return controller
        }

        static func showWelcomeScreen(from controller: UIViewController) {
            guard let root = controller.view.window?.rootViewController else { return }
            root.dismiss(animated: true) {
                guard root.presentedViewController == nil else { return }
                WelcomeFlow.present(from: root)
            }
        }
    }
}
