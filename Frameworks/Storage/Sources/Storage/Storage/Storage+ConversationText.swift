import Foundation
import WCDBSwift

/// Text columns of one message, read without decoding the heavier rendering and tool blobs.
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
/// The database applies it, so the messages a reader gets and the counts it returns always agree.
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

    /// Whether an assistant message is hidden under this filter (Swift mirror of `hiddenRows(showingReasoning:)`).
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

    /// Assistant rows to leave out. A reply with no text stays when it has attachments, or reasoning that will be shown.
    func hiddenRows(showingReasoning: Bool) -> WCDBSwift.Expression {
        let m = Message.Properties.self
        func trimmed(_ column: Message.Properties) -> WCDBSwift.Expression {
            WCDBSwift.Expression.function("TRIM").invoke().arguments(column, Self.blankCharacters)
        }
        let failed = m.document.substr(start: 1, length: failurePrefix.unicodeScalars.count) == failurePrefix
        var empty = trimmed(m.document).in([""] + placeholders.sorted())
        if showingReasoning { empty = empty && trimmed(m.reasoningContent) == "" }
        let a = Attachment.Properties.self
        let attachments = StatementSelect()
            .select(a.objectId.in(table: Attachment.tableName))
            .from(Attachment.tableName)
            .where(
                a.messageId.in(table: Attachment.tableName) == m.objectId.in(table: Message.tableName)
                    && a.removed.in(table: Attachment.tableName) == false,
            )
        return m.role == Message.Role.assistant.rawValue && (failed || (empty && WCDBSwift.Expression.notExists(attachments)))
    }
}

// MARK: - Read-only conversation text queries

public extension Storage {
    /// Active conversations, reading only the columns that describe them.
    func conversationOutlines() -> [ConversationOutline] {
        guard hasBackingDatabase else { return [] }
        let select = StatementSelect()
            .select(Conversation.Properties.objectId, Conversation.Properties.title, Conversation.Properties.creation, Conversation.Properties.isFavorite)
            .from(Conversation.tableName)
            .where(Conversation.Properties.removed == false)
        guard let rows = try? db.getRows(from: select) else { return [] }
        return rows.compactMap { row -> ConversationOutline? in
            guard let creation = Date(with: row[2]) else { return nil }
            return ConversationOutline(id: row[0].stringValue, title: row[1].stringValue, creation: creation, isFavorite: row[3].int64Value != 0)
        }
    }

    /// Active messages of a conversation with the given roles, oldest first, reading only their text columns.
    /// Without `includesReasoning` the reasoning column is not read and comes back empty.
    /// With a `hiding` filter, the replies it describes are left out and placeholder documents come back empty.
    func listMessageTexts(
        within conversationID: Conversation.ID, roles: Set<Message.Role>, includesReasoning: Bool = true, hiding filter: HiddenReplyFilter? = nil,
    ) -> [MessageTextRecord] {
        guard hasBackingDatabase, !conversationID.isEmpty, !roles.isEmpty else { return [] }
        let select = includesReasoning
            ? StatementSelect().select(
                Message.Properties.objectId, Message.Properties.role, Message.Properties.creation,
                Message.Properties.document, Message.Properties.reasoningContent,
            )
            : StatementSelect().select(Message.Properties.objectId, Message.Properties.role, Message.Properties.creation, Message.Properties.document)
        var condition = Message.Properties.conversationId == conversationID
            && Message.Properties.removed == false
            && Message.Properties.role.in(roles.map(\.rawValue))
        if let filter { condition = condition && !filter.hiddenRows(showingReasoning: includesReasoning) }
        select
            .from(Message.tableName)
            .where(condition)
            .order(by: Message.Properties.creation.order(.ascending))
        guard let rows = try? db.getRows(from: select) else { return [] }
        return rows.compactMap { row -> MessageTextRecord? in
            guard let role = Message.Role(rawValue: row[1].stringValue), roles.contains(role), let creation = Date(with: row[2]) else { return nil }
            var document = row[3].stringValue
            if role == .assistant, let filter, filter.isEmptyReply(document) { document = "" }
            return MessageTextRecord(
                id: row[0].stringValue, conversationId: conversationID, role: role, creation: creation,
                document: document, reasoningContent: includesReasoning ? row[4].stringValue : "",
            )
        }
    }

    /// Count and latest creation time of active messages with the given roles, per conversation, counted by the database.
    /// With a `hiding` filter, the replies it describes are not counted, as when they are read without reasoning.
    func messageActivity(roles: Set<Message.Role>, hiding filter: HiddenReplyFilter? = nil) -> [Conversation.ID: ConversationMessageActivity] {
        guard hasBackingDatabase, !roles.isEmpty else { return [:] }
        var condition = Message.Properties.removed == false && Message.Properties.role.in(roles.map(\.rawValue))
        if let filter { condition = condition && !filter.hiddenRows(showingReasoning: false) }
        let select = StatementSelect()
            .select(Message.Properties.conversationId, Message.Properties.objectId.count(), Message.Properties.creation.max())
            .from(Message.tableName)
            .where(condition)
            .group(by: Message.Properties.conversationId)
        guard let rows = try? db.getRows(from: select) else { return [:] }
        var result: [Conversation.ID: ConversationMessageActivity] = [:]
        for row in rows {
            let count = Int(row[1].int64Value)
            guard count > 0, let latest = Date(with: row[2]) else { continue }
            result[row[0].stringValue] = ConversationMessageActivity(messageCount: count, latestMessage: latest)
        }
        return result
    }

    /// File names of the active attachments of the given messages, in the order they were added.
    func attachmentNames(forMessages messageIDs: [Message.ID]) -> [Message.ID: [String]] {
        guard hasBackingDatabase, !messageIDs.isEmpty else { return [:] }
        let select = StatementSelect()
            .select(Attachment.Properties.messageId, Attachment.Properties.name, Attachment.Properties.type)
            .from(Attachment.tableName)
            .where(Attachment.Properties.messageId.in(messageIDs) && Attachment.Properties.removed == false)
            .order(by: Attachment.Properties.creation.order(.ascending))
        guard let rows = try? db.getRows(from: select) else { return [:] }
        var result: [Message.ID: [String]] = [:]
        for row in rows {
            let name = row[1].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let type = row[2].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            result[row[0].stringValue, default: []].append(name.isEmpty ? type : name)
        }
        return result
    }
}
