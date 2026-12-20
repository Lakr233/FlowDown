import Foundation

/// Text columns of one message, read without decoding heavier rendering and tool blobs.
public struct MessageTextRecord: Sendable, Equatable {
    public let id: Message.ID
    public let conversationId: Conversation.ID
    public let role: Message.Role
    public let creation: Date
    public let document: String
    public let reasoningContent: String

    public init(id: Message.ID, conversationId: Conversation.ID, role: Message.Role, creation: Date, document: String, reasoningContent: String = "") {
        self.id = id
        self.conversationId = conversationId
        self.role = role
        self.creation = creation
        self.document = document
        self.reasoningContent = reasoningContent
    }
}

/// Id, title, creation time, and favorite flag of one active conversation, read without its icon.
public struct ConversationOutline: Sendable, Equatable {
    public let id: Conversation.ID
    public let title: String
    public let creation: Date
    public let isFavorite: Bool

    public init(id: Conversation.ID, title: String, creation: Date, isFavorite: Bool) {
        self.id = id
        self.title = title
        self.creation = creation
        self.isFavorite = isFavorite
    }
}

/// Message count and latest message time of one conversation.
public struct ConversationMessageActivity: Sendable, Equatable {
    public var messageCount: Int
    public var latestMessage: Date

    public init(messageCount: Int, latestMessage: Date) {
        self.messageCount = messageCount
        self.latestMessage = latestMessage
    }
}

/// Assistant replies a reader can leave out: failed replies, and replies with nothing to show.
public struct HiddenReplyFilter: Sendable, Equatable {
    /// A reply whose document starts with this is a failed reply and is always left out.
    public var failurePrefix: String
    /// Documents that only stand in for a reply with no text. Like a blank document, they read back as empty text.
    public var placeholders: Set<String>

    public init(failurePrefix: String, placeholders: Set<String>) {
        self.failurePrefix = failurePrefix
        self.placeholders = placeholders
    }

    /// Trimmed from both ends of a document before it is compared, the same way in Swift and in SQL.
    public static let blankCharacters = " \t\r\n"

    /// Whether an assistant document has no text of its own: blank, or only a placeholder.
    public func isEmptyReply(_ document: String) -> Bool {
        let trimmed = document.trimmingCharacters(in: CharacterSet(charactersIn: Self.blankCharacters))
        return trimmed.isEmpty || placeholders.contains(trimmed)
    }

    /// Whether an assistant message is hidden under this filter.
    public func hidesAssistantReply(document: String, reasoningContent: String, hasAttachments: Bool, showingReasoning: Bool) -> Bool {
        if !failurePrefix.isEmpty, document.hasPrefix(failurePrefix) {
            return true
        }
        guard isEmptyReply(document) else { return false }
        if showingReasoning, !reasoningContent.trimmingCharacters(in: CharacterSet(charactersIn: Self.blankCharacters)).isEmpty {
            return false
        }
        return !hasAttachments
    }
}
