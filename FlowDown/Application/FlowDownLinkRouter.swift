import Storage
import UIKit

/// Where a `flowdown://` URL came from.
enum FlowDownURLSource: Equatable {
    /// Handed over by the system (another app, Safari, Shortcuts) through the scene.
    case external
    /// Tapped inside the app, such as a link in a rendered reply; such links may only open an existing conversation.
    case inApp
}

enum FlowDownURLAction: Equatable {
    case openConversation(ConversationLink.Target)
    case newConversation(text: String, sendsImmediately: Bool)
    /// A `flowdown://` link tapped inside the app that would do more than open a conversation; it is ignored.
    case refused
}

@MainActor
enum FlowDownURLRouting {
    /// Decides what a `flowdown://` URL does, or returns nil when another handler (model exchange) or nobody owns it.
    /// Links tapped inside the app come from replies and tools, so they may only open an existing conversation;
    /// creating conversations and sending stay with URLs the system hands over.
    static func action(for url: URL, source: FlowDownURLSource) -> FlowDownURLAction? {
        guard url.scheme?.lowercased() == ConversationLink.scheme else { return nil }
        if let target = ConversationLink.target(from: url) { return .openConversation(target) }
        guard source == .external else { return .refused }
        guard url.host() == "new", let message = SceneDelegate.newConversationMessage(from: url) else { return nil }
        return .newConversation(text: message, sendsImmediately: !message.isEmpty)
    }
}

/// Opens conversation links, and turns away in-app links that would do anything else.
@MainActor
enum FlowDownLinkRouter {
    /// Handles a link tapped inside the app; returns false when the caller should keep its usual handling.
    /// - Parameter sheet: a sheet to close first when the link opens a conversation underneath it.
    @discardableResult
    static func openInApp(_ url: URL, referencingView: UIView?, dismissingOnOpen sheet: UIViewController? = nil) -> Bool {
        switch FlowDownURLRouting.action(for: url, source: .inApp) {
        case let .openConversation(target):
            if let sheet, sheet.presentingViewController != nil, conversationExists(target.conversationID) {
                let window = referencingView?.window
                sheet.dismiss(animated: true) { open(target, referencingView: window) }
            } else {
                open(target, referencingView: referencingView)
            }
            return true
        case .newConversation, .refused:
            Logger.ui.infoFile("ignored in-app flowdown link that does not open a conversation")
            Indicator.present(title: "Link Not Supported", preset: .error, referencingView: referencingView)
            return true
        case nil:
            return false
        }
    }

    static func conversationExists(_ conversationID: Conversation.ID) -> Bool {
        AppEnvironment.isBootstrapped && ConversationManager.shared.conversationExists(conversationID)
    }

    static func open(_ target: ConversationLink.Target, referencingView: UIView?) {
        var conversationID = target.conversationID
        // The 6.0 path in a data area (step 3, commit 3.5): a link that comes while the launch lists the conversation
        // files waits for them, rather than not finding a conversation that has no row.
        if AppEnvironment.isBootstrapped, ConversationManager.shared.isListingConversationFiles {
            Logger.ui.infoFile("conversation link waits for the conversation files to be listed: \(conversationID)")
            return ConversationManager.shared.whenConversationFilesListed { open(target, referencingView: referencingView) }
        }
        guard conversationExists(conversationID) else {
            Logger.ui.infoFile("conversation link target is unavailable: \(conversationID)")
            Indicator.present(title: "Conversation Not Found", message: "It may have been deleted.", preset: .error, referencingView: referencingView)
            return
        }
        // A link from 5.x has the id in capitals. The conversation opens under the one it has here, in the session it may have.
        conversationID = ConversationManager.shared.conversation(identifier: conversationID)?.id ?? conversationID
        if target.messageID != nil, let engine = ConversationSessionManager.shared.session(for: conversationID).engine, engine.isOpening {
            // Its file opens off the main thread: the message is looked for once it is open.
            Logger.ui.infoFile("message link waits for the conversation's file to open: \(conversationID)")
            Task { @MainActor in
                await engine.waitUntilOpen()
                open(target, referencingView: referencingView)
            }
            return
        }
        var focusedMessage: Message.ID?
        if let messageID = target.messageID {
            let session = ConversationSessionManager.shared.session(for: conversationID)
            if let engine = session.engine, let openError = engine.openError {
                if engine.isWaitingForDownload {
                    Logger.ui.infoFile("message link target is still downloading: \(messageID) in \(conversationID)")
                    Indicator.present(
                        title: "Downloading Conversation",
                        message: "This conversation is downloading from iCloud. Please try again shortly.",
                        preset: .error,
                        referencingView: referencingView,
                    )
                } else {
                    Logger.ui.infoFile("message link target cannot be opened: \(messageID) in \(conversationID): \(openError.logCode)")
                    Indicator.present(
                        title: "Unable to Open Conversation",
                        message: "This conversation's file cannot be opened: \(String(describing: openError))",
                        preset: .error,
                        referencingView: referencingView,
                    )
                }
            } else if session.messages.contains(where: { $0.objectId == messageID }) {
                focusedMessage = messageID
            } else {
                Logger.ui.infoFile("message link target is unavailable: \(messageID) in \(conversationID)")
                Indicator.present(title: "Message Not Found", message: "It may have been deleted.", preset: .error, referencingView: referencingView)
            }
        }
        Logger.ui.infoFile("opening conversation from link: \(conversationID)")
        pendingFocus = focusedMessage.map { PendingFocus(conversationID: conversationID, messageID: $0) }
        ChatSelection.shared.select(conversationID, options: [.collapseSidebar])
    }

    /// The message a conversation link asked to show, held until the chat view switches to that conversation.
    private static var pendingFocus: PendingFocus?

    struct PendingFocus: Equatable {
        let conversationID: Conversation.ID
        let messageID: Message.ID
    }

    /// Called whenever the chat view shows a conversation; returns the message to scroll to, if a link asked for one there.
    static func takePendingFocus(for conversationID: Conversation.ID) -> Message.ID? {
        let resolved = resolve(pendingFocus, shown: conversationID, latestSelection: ChatSelection.shared.latestSelection.identifier)
        pendingFocus = resolved.remaining
        return resolved.message
    }

    /// Showing the linked conversation uses up the pending message. Showing any other conversation drops it,
    /// unless the link's own switch is still on its way, so opening that conversation later by hand does not jump.
    nonisolated static func resolve(
        _ pending: PendingFocus?, shown conversationID: Conversation.ID, latestSelection: Conversation.ID?,
    ) -> (message: Message.ID?, remaining: PendingFocus?) {
        guard let pending else { return (nil, nil) }
        if pending.conversationID == conversationID { return (pending.messageID, nil) }
        return (nil, latestSelection == pending.conversationID ? pending : nil)
    }
}

extension FlowDownURLSource {
    /// A URL the app handed to the system itself counts as in-app, so a link from a reply can never come back in as external.
    init(sourceApplication: String?, ownBundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        self = sourceApplication != nil && sourceApplication == ownBundleIdentifier ? .inApp : .external
    }
}
