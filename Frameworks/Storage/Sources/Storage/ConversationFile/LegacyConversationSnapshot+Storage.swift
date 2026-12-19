import Foundation
import WCDBSwift

// Read-only adapters from the WCDB tables to the converter's value rows. Nothing here writes to the database.

public extension LegacyConversationRow {
    init(_ conversation: Conversation) {
        self.init(
            objectId: conversation.objectId, title: conversation.title, creation: conversation.creation, icon: conversation.icon,
            isFavorite: conversation.isFavorite, shouldAutoRename: conversation.shouldAutoRename, removed: conversation.removed,
            modified: conversation.modified,
        )
    }
}

public extension LegacyMessageRow {
    init(_ message: Message) {
        self.init(
            objectId: message.objectId, creation: message.creation, modified: message.modified, role: message.role.rawValue,
            thinkingDuration: message.thinkingDuration, reasoningContent: message.reasoningContent, isThinkingFold: message.isThinkingFold,
            document: message.document, webSearchStatus: message.webSearchStatus, toolStatus: message.toolStatus, removed: message.removed,
            metadata: message.metadata,
        )
    }
}

public extension LegacyAttachmentRow {
    /// `rowId`: the row's SQLite rowid, which `Attachment` does not carry (it orders attachments with the same time).
    init(_ attachment: Attachment, rowId: Int64) {
        self.init(
            objectId: attachment.objectId, messageId: attachment.messageId, type: attachment.type, name: attachment.name,
            storageSuffix: attachment.storageSuffix, previewImageData: attachment.previewImageData,
            imageRepresentation: attachment.imageRepresentation, representedDocument: attachment.representedDocument,
            removed: attachment.removed, creation: attachment.creation, modified: attachment.modified, rowId: rowId,
        )
    }
}

/// A legacy row the snapshot cannot read completely. The snapshot throws instead of leaving the row (or the field) out:
/// a conversation converted from partial rows would still be a valid file, and the missing messages would be lost.
public enum LegacySnapshotError: Error, Equatable, CustomStringConvertible {
    case unreadableDate(table: String, objectId: String, column: String)
    case undecodableColumn(table: String, objectId: String, column: String)

    public var description: String {
        switch self {
        case let .unreadableDate(table, objectId, column): "\(table) \(objectId): \(column) is not a date"
        case let .undecodableColumn(table, objectId, column): "\(table) \(objectId): \(column) does not decode"
        }
    }
}

public extension Storage {
    /// Every conversation id in the database, removed conversations included. Throws when the table cannot be read.
    func legacyConversationIdentifiers() throws -> [Conversation.ID] {
        guard hasBackingDatabase, try db.isTableExists(Conversation.tableName) else { return [] }
        return try db.getColumn(on: Conversation.Properties.objectId, fromTable: Conversation.tableName).map(\.stringValue)
    }

    /// One conversation with all its message and attachment rows, removed rows included, for the converter. Nil when
    /// the conversation does not exist; throws when any of its rows cannot be read (the migration of that conversation
    /// stops instead of writing a file with rows missing).
    /// Performs an exact primary lookup first and falls back to case-insensitive matching so canonical lowercase 6.0
    /// conversation ids resolve uppercase 5.x UUID rows and all of their messages/attachments (Ato 5824 H1).
    func legacyConversationSnapshot(identifier: Conversation.ID) throws -> LegacyConversationSnapshot? {
        guard hasBackingDatabase, try db.isTableExists(Conversation.tableName) else { return nil }
        let resolvedConversation: Conversation?
        if let exact: Conversation = try db.getObject(
            fromTable: Conversation.tableName,
            where: Conversation.Properties.objectId == identifier,
        ) {
            resolvedConversation = exact
        } else {
            let lower = identifier.lowercased()
            let allIds = try legacyConversationIdentifiers()
            if let matchedId = allIds.first(where: { $0.lowercased() == lower }) {
                resolvedConversation = try db.getObject(
                    fromTable: Conversation.tableName,
                    where: Conversation.Properties.objectId == matchedId,
                )
            } else {
                resolvedConversation = nil
            }
        }
        guard let conversation = resolvedConversation else { return nil }
        let dbConversationId = conversation.objectId
        let messages = try legacyMessageRows(conversationId: dbConversationId)
        var attachments: [LegacyAttachmentRow] = []
        let ids = messages.map(\.objectId)
        for start in stride(from: 0, to: ids.count, by: 500) {
            attachments.append(contentsOf: try legacyAttachmentRows(messageIds: Array(ids[start ..< min(start + 500, ids.count)])))
        }
        return LegacyConversationSnapshot(conversation: LegacyConversationRow(conversation), messages: messages, attachments: attachments)
    }

    // The rows are read as plain columns, not decoded as `Message` / `Attachment`: WCDB traps when a table object is
    // decoded from a partial column list, and the columns the file does not keep (`documentNodes`, `Attachment.data`)
    // are the large ones.

    private func legacyMessageRows(conversationId: Conversation.ID) throws -> [LegacyMessageRow] {
        guard try db.isTableExists(Message.tableName) else { return [] }
        let m = Message.Properties.self
        let select = StatementSelect()
            .select(
                m.objectId, m.creation, m.modified, m.role, m.thinkingDuration, m.reasoningContent,
                m.isThinkingFold, m.document, m.webSearchStatus, m.toolStatus, m.removed, m.metadata,
            )
            .from(Message.tableName)
            .where(m.conversationId == conversationId)
        return try db.getRows(from: select).map { row -> LegacyMessageRow in
            let objectId = row[0].stringValue
            let metadata = row[11].dataValue
            return try LegacyMessageRow(
                objectId: objectId,
                creation: Self.legacyDate(row[1], table: Message.tableName, objectId: objectId, column: "creation"),
                modified: Self.legacyDate(row[2], table: Message.tableName, objectId: objectId, column: "modified"),
                role: row[3].stringValue,
                thinkingDuration: row[4].doubleValue, reasoningContent: row[5].stringValue, isThinkingFold: row[6].int64Value != 0,
                document: row[7].stringValue,
                webSearchStatus: Self.legacyBlob(row[8], empty: Self.emptyWebSearchStatus, table: Message.tableName, objectId: objectId, column: "webSearchStatus"),
                toolStatus: Self.legacyBlob(row[9], empty: Self.emptyToolStatus, table: Message.tableName, objectId: objectId, column: "toolStatus"),
                removed: row[10].int64Value != 0,
                metadata: metadata.isEmpty ? nil : metadata,
            )
        }
    }

    private static func legacyDate(_ value: WCDBSwift.Value, table: String, objectId: String, column: String) throws -> Date {
        guard let date = Date(with: value) else { throw LegacySnapshotError.unreadableDate(table: table, objectId: objectId, column: column) }
        return date
    }

    /// A JSON status column. Empty means the column's default (`defaultTo:` in the table binding); bytes that do not
    /// decode throw rather than turning into an empty status (a web search would lose its results).
    private static func legacyBlob<T: JSONBlobColumnCodable>(_ value: WCDBSwift.Value, empty: T, table: String, objectId: String, column: String) throws -> T {
        if value.dataValue.isEmpty { return empty }
        guard let decoded = T(with: value) else { throw LegacySnapshotError.undecodableColumn(table: table, objectId: objectId, column: column) }
        return decoded
    }

    /// Defaults for an empty status column with a fixed id (`init()` makes a random one), so converting the same row
    /// twice, or on two devices, writes the same bytes.
    private static let emptyStatusId = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private static var emptyWebSearchStatus: Message.WebSearchStatus {
        var status = Message.WebSearchStatus()
        status.id = emptyStatusId
        return status
    }

    private static var emptyToolStatus: Message.ToolStatus {
        var status = Message.ToolStatus()
        status.id = emptyStatusId
        return status
    }

    private func legacyAttachmentRows(messageIds: [Message.ID]) throws -> [LegacyAttachmentRow] {
        guard try db.isTableExists(Attachment.tableName) else { return [] }
        let a = Attachment.Properties.self
        // `rowid` as well: attachments with the same creation time come out of `attachment(for:)` in rowid order today.
        let select = StatementSelect()
            .select(
                a.objectId, a.messageId, a.type, a.name, a.storageSuffix, a.previewImageData, a.imageRepresentation,
                a.representedDocument, a.removed, a.creation, a.modified, Column(named: "rowid"),
            )
            .from(Attachment.tableName)
            .where(a.messageId.in(messageIds))
        return try db.getRows(from: select).map { row -> LegacyAttachmentRow in
            let objectId = row[0].stringValue
            return try LegacyAttachmentRow(
                objectId: objectId, messageId: row[1].stringValue, type: row[2].stringValue, name: row[3].stringValue,
                storageSuffix: row[4].stringValue, previewImageData: row[5].dataValue, imageRepresentation: row[6].dataValue,
                representedDocument: row[7].stringValue, removed: row[8].int64Value != 0,
                creation: Self.legacyDate(row[9], table: Attachment.tableName, objectId: objectId, column: "creation"),
                modified: Self.legacyDate(row[10], table: Attachment.tableName, objectId: objectId, column: "modified"),
                rowId: row[11].int64Value,
            )
        }
    }

    /// Resolves `model_id` metadata through the CloudModel table (name, endpoint host and API style only, never the
    /// token). `localModels` maps on-device model ids (MLX, Apple) to their names. Throws when the table cannot be read
    /// (every assistant would lose its model otherwise).
    func legacyModelLookup(localModels: [String: String] = [:]) throws -> LegacyConversationConverter.ModelLookup {
        var table: [String: LegacyModelInfo] = [:]
        var lowerTable: [String: LegacyModelInfo] = [:]
        if hasBackingDatabase, try db.isTableExists(CloudModel.tableName) {
            let c = CloudModel.Properties.self
            // Only the columns named here are read; `token`, headers and body fields stay in the database.
            let select = StatementSelect().select(c.objectId, c.model_identifier, c.endpoint, c.response_format).from(CloudModel.tableName)
            for row in try db.getRows(from: select) {
                let id = row[0].stringValue
                let host = URL(string: row[2].stringValue)?.host ?? ""
                let api = CloudModel.ResponseFormat(rawValue: row[3].stringValue) == .responses ? "openai-responses" : "openai-completions"
                let info = LegacyModelInfo(model: row[1].stringValue, provider: host, api: api)
                table[id] = info
                lowerTable[id.lowercased()] = info
            }
        }
        for (id, name) in localModels {
            let info = LegacyModelInfo(model: name, provider: LegacyModelInfo.localProvider, api: "")
            table[id] = info
            lowerTable[id.lowercased()] = info
        }
        return { table[$0] ?? lowerTable[$0.lowercased()] }
    }
}
