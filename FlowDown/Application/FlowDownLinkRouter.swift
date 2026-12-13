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
    @discardableResult
    static func openInApp(_ url: URL, referencingView: UIView?) -> Bool {
        switch FlowDownURLRouting.action(for: url, source: .inApp) {
        case let .openConversation(target):
            open(target, referencingView: referencingView)
            return true
        case .newConversation, .refused:
            Logger.ui.infoFile("ignored in-app flowdown link that does not open a conversation")
            Indicator.present(title: "Link Not Supported", preset: .error, referencingView: referencingView)
            return true
        case nil:
            return false
        }
    }

    static func open(_ target: ConversationLink.Target, referencingView: UIView?) {
        let conversationID = target.conversationID
        guard AppEnvironment.isBootstrapped, sdb.conversationWith(identifier: conversationID) != nil else {
            Logger.ui.infoFile("conversation link target is unavailable: \(conversationID)")
            Indicator.present(title: "Conversation Not Found", message: "It may have been deleted.", preset: .error, referencingView: referencingView)
            return
        }
        var focusedMessage: Message.ID?
        if let messageID = target.messageID {
            let session = ConversationSessionManager.shared.session(for: conversationID)
            if session.messages.contains(where: { $0.objectId == messageID }) {
                focusedMessage = messageID
            } else {
                Logger.ui.infoFile("message link target is unavailable: \(messageID) in \(conversationID)")
                Indicator.present(title: "Message Not Found", message: "It may have been deleted.", preset: .error, referencingView: referencingView)
            }
        }
        Logger.ui.infoFile("opening conversation from link: \(conversationID)")
        pendingFocus = focusedMessage.map { (conversationID, $0) }
        ChatSelection.shared.select(conversationID, options: [.collapseSidebar])
    }

    /// The message a conversation link asked to show, held until the chat view switches to that conversation.
    private static var pendingFocus: (conversationID: Conversation.ID, messageID: Message.ID)?

    static func takePendingFocus(for conversationID: Conversation.ID) -> Message.ID? {
        guard let pendingFocus, pendingFocus.conversationID == conversationID else { return nil }
        self.pendingFocus = nil
        return pendingFocus.messageID
    }
}
