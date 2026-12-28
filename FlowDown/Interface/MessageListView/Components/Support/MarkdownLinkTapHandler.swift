import MarkdownView
import UIKit

/// What a tap on a link in rendered Markdown does anywhere in the app.
/// Conversation and Settings links open inside the app, other `flowdown://` links are turned away with a notice,
/// web links ask before opening in the browser, and anything else offers to copy the link text.
@MainActor
enum MarkdownLinkTapHandler {
    /// - Parameter sheet: a sheet to close first when the link opens a conversation underneath it.
    static func handle(_ payload: LinkPayload, from view: UIView, dismissingOnOpen sheet: UIViewController? = nil) {
        guard view.parentViewController?.presentedViewController == nil else { return }
        let (link, rawValue) = resolve(payload)
        if let link, FlowDownLinkRouter.openInApp(link, referencingView: view, dismissingOnOpen: sheet) { return }
        if let link, link.isWebLink {
            view.parentViewController?.presentSimpleAlert(
                title: "Open Link", message: "Do you want to open this link in your default browser?\n\n\(link.absoluteString)",
                cancel: "Cancel", confirm: "Open",
            ) { UIApplication.shared.open(link) }
        } else {
            view.parentViewController?.presentSimpleAlert(
                title: "Unable to open link.", message: "We are unable to process the link you tapped, either it is invalid or not supported.",
                cancel: "Dismiss", confirm: "Copy Content",
            ) { UIPasteboard.general.string = rawValue }
        }
    }

    /// The tapped URL, with bare string links cleaned of surrounding quotes and their path percent-encoded.
    static func resolve(_ payload: LinkPayload) -> (url: URL?, rawValue: String) {
        switch payload {
        case let .url(url):
            return (url, url.absoluteString)
        case let .string(string):
            var candidate = string.trimmingCharacters(in: CharacterSet(charactersIn: #""'“”"#).union(.whitespacesAndNewlines))
            if var components = URLComponents(string: candidate) {
                components.path = components.path.urlEncoded
                if let url = components.url { candidate = url.absoluteString }
            }
            return (URL(string: candidate), string)
        }
    }
}

extension URL {
    /// Whether the URL is safe to hand to the browser; other schemes could route back into this or another app.
    var isWebLink: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") }
}
