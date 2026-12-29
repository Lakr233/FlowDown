import ConfigurableKit
import MarkdownView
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
                    .init(icon: "lock", title: "Privacy Policy", explain: "Tells you how we handle your data.", ephemeralAnnotation: .page { PrivacyPolicyController() }),
                ]),
                ("Software Resources", [
                    .init(icon: "scroll", title: "Open Source Licenses", explain: "These are the open-source licenses for the frameworks used in this app.", ephemeralAnnotation: .page { Self.bundledMarkdownController(resource: "OpenSourceLicenses", title: "Open Source Licenses") }),
                ]),
            ]

            for (title, objects) in sections {
                addHeader(title)
                addRows(objects)
            }
        }

        fileprivate static func bundledMarkdown(_ resource: String) -> String {
            Bundle.main.url(forResource: resource, withExtension: "md").flatMap { try? String(contentsOf: $0) }
                ?? String(localized: "Resource not found, please check your installation.")
        }

        private static func bundledMarkdownController(resource: String, title: String.LocalizationValue) -> CodeEditorController {
            let controller = CodeEditorController(language: "markdown", text: bundledMarkdown(resource))
            controller.title = String(localized: title)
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

    class PrivacyPolicyController: MarkdownPageController {
        init() { super.init(title: "Privacy Policy") }

        override func setupContentViews() {
            super.setupContentViews()
            addRow(markdownContainerView, separator: false)
            setMarkdownContent(SupportController.bundledMarkdown("PrivacyPolicy"))
        }

        override func open(_ link: LinkPayload) {
            guard let url = MarkdownLinkTapHandler.resolve(link).url, url.scheme == "mailto" else { return super.open(link) }
            UIApplication.shared.open(url)
        }
    }
}
