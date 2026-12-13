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

/// Message count and latest message time of one conversation.
public struct ConversationMessageActivity: Sendable, Equatable {
    public var messageCount: Int
    public var latestMessage: Date

    public init(messageCount: Int, latestMessage: Date) {
        self.messageCount = messageCount
        self.latestMessage = latestMessage
    }
}

// MARK: - Read-only conversation text queries

public extension Storage {
    /// Active messages of a conversation with the given roles, oldest first, reading only their text columns.
    func listMessageTexts(within conversationID: Conversation.ID, roles: Set<Message.Role>) -> [MessageTextRecord] {
        guard !conversationID.isEmpty else { return [] }
        let select = StatementSelect()
            .select(
                Message.Properties.objectId, Message.Properties.role, Message.Properties.creation,
                Message.Properties.document, Message.Properties.reasoningContent,
            )
            .from(Message.tableName)
            .where(Message.Properties.conversationId == conversationID && Message.Properties.removed == false)
            .order(by: Message.Properties.creation.order(.ascending))
        guard let rows = try? db.getRows(from: select) else { return [] }
        return rows.compactMap { row -> MessageTextRecord? in
            guard let role = Message.Role(rawValue: row[1].stringValue), roles.contains(role), let creation = Date(with: row[2]) else { return nil }
            return MessageTextRecord(
                id: row[0].stringValue, conversationId: conversationID, role: role, creation: creation,
                document: row[3].stringValue, reasoningContent: row[4].stringValue,
            )
        }
    }

    /// Count and latest creation time of active messages with the given roles, per conversation.
    func messageActivity(roles: Set<Message.Role>) -> [Conversation.ID: ConversationMessageActivity] {
        let select = StatementSelect()
            .select(Message.Properties.conversationId, Message.Properties.role, Message.Properties.creation)
            .from(Message.tableName)
            .where(Message.Properties.removed == false)
        guard let rows = try? db.getRows(from: select) else { return [:] }
        var result: [Conversation.ID: ConversationMessageActivity] = [:]
        for row in rows {
            guard let role = Message.Role(rawValue: row[1].stringValue), roles.contains(role), let creation = Date(with: row[2]) else { continue }
            let conversationID = row[0].stringValue
            if var existing = result[conversationID] {
                existing.messageCount += 1
                existing.latestMessage = max(existing.latestMessage, creation)
                result[conversationID] = existing
            } else {
                result[conversationID] = ConversationMessageActivity(messageCount: 1, latestMessage: creation)
            }
        }
        return result
    }

    /// File names of the active attachments of the given messages, in the order they were added.
    func attachmentNames(forMessages messageIDs: [Message.ID]) -> [Message.ID: [String]] {
        guard !messageIDs.isEmpty else { return [:] }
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
