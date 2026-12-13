import Foundation
import Storage

/// `flowdown://conversation/<id>` links that open a saved conversation, used in tool results and rendered replies.
/// An optional `?message=<id>` query points at one message inside it.
enum ConversationLink {
    static let scheme = "flowdown"
    static let host = "conversation"
    static let messageQueryName = "message"

    struct Target: Equatable {
        let conversationID: Conversation.ID
        let messageID: Message.ID?

        init(conversationID: Conversation.ID, messageID: Message.ID? = nil) {
            self.conversationID = conversationID
            self.messageID = messageID
        }
    }

    static func url(for conversationID: Conversation.ID, messageID: Message.ID? = nil) -> URL? {
        guard !conversationID.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = "/" + conversationID
        if let messageID = messageID?.trimmingCharacters(in: .whitespacesAndNewlines), !messageID.isEmpty {
            components.queryItems = [URLQueryItem(name: messageQueryName, value: messageID)]
        }
        return components.url
    }

    static func target(from url: URL) -> Target? {
        guard url.scheme?.lowercased() == scheme, url.host()?.lowercased() == host else { return nil }
        let pathComponents = url.pathComponents.filter { $0 != "/" }
        guard pathComponents.count == 1, let identifier = pathComponents.first?.trimmingCharacters(in: .whitespacesAndNewlines), !identifier.isEmpty else { return nil }
        let messageID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == messageQueryName }?
            .value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Target(conversationID: identifier, messageID: messageID?.isEmpty == false ? messageID : nil)
    }

    static func conversationID(from url: URL) -> Conversation.ID? { target(from: url)?.conversationID }

    /// Accepts a bare conversation id, a conversation link, or text holding one such as a pasted Markdown link, as models may pass any of them.
    static func conversationID(fromArgument value: String) -> Conversation.ID? {
        if value.range(of: "\(scheme)://", options: .caseInsensitive) != nil {
            guard let range = value.range(of: #"flowdown://conversation/[^\s()<>\[\]"'`]+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
            return URL(string: String(value[range])).flatMap(conversationID(from:))
        }
        let trimmed = value.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'`").union(.whitespacesAndNewlines))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A Markdown link whose text is the conversation title with link syntax escaped.
    static func markdown(title: String, conversationID: Conversation.ID, messageID: Message.ID? = nil) -> String {
        let text = displayTitle(title)
        let escaped = text.reduce(into: "") { result, character in
            if "[]\\".contains(character) { result.append("\\") }
            result.append(character == "\n" ? " " : character)
        }
        guard let url = url(for: conversationID, messageID: messageID) else { return escaped }
        return "[\(escaped)](\(url.absoluteString))"
    }

    static func displayTitle(_ title: String) -> String {
        title.nilIfEmpty ?? String(localized: "Untitled")
    }
}
