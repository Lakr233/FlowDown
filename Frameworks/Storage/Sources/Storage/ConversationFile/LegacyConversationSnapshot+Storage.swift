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
    init(_ attachment: Attachment) {
        self.init(
            objectId: attachment.objectId, messageId: attachment.messageId, type: attachment.type, name: attachment.name,
            storageSuffix: attachment.storageSuffix, previewImageData: attachment.previewImageData,
            imageRepresentation: attachment.imageRepresentation, representedDocument: attachment.representedDocument,
            removed: attachment.removed, creation: attachment.creation, modified: attachment.modified,
        )
    }
}

public extension Storage {
    /// Every conversation id in the database, removed conversations included.
    func legacyConversationIdentifiers() -> [Conversation.ID] {
        let ids = try? db.getColumn(on: Conversation.Properties.objectId, fromTable: Conversation.tableName)
        return ids?.map(\.stringValue) ?? []
    }

    /// One conversation with all its message and attachment rows, removed rows included, for the converter.
    func legacyConversationSnapshot(identifier: Conversation.ID) -> LegacyConversationSnapshot? {
        guard let conversation: Conversation = try? db.getObject(fromTable: Conversation.tableName, where: Conversation.Properties.objectId == identifier) else {
            return nil
        }
        let messages = legacyMessageRows(conversationId: identifier)
        var attachments: [LegacyAttachmentRow] = []
        let ids = messages.map(\.objectId)
        for start in stride(from: 0, to: ids.count, by: 500) {
            attachments.append(contentsOf: legacyAttachmentRows(messageIds: Array(ids[start ..< min(start + 500, ids.count)])))
        }
        return LegacyConversationSnapshot(conversation: LegacyConversationRow(conversation), messages: messages, attachments: attachments)
    }

    // The rows are read as plain columns, not decoded as `Message` / `Attachment`: WCDB traps when a table object is
    // decoded from a partial column list, and the columns the file does not keep (`documentNodes`, `Attachment.data`)
    // are the large ones.

    private func legacyMessageRows(conversationId: Conversation.ID) -> [LegacyMessageRow] {
        let m = Message.Properties.self
        let select = StatementSelect()
            .select(
                m.objectId, m.creation, m.modified, m.role, m.thinkingDuration, m.reasoningContent,
                m.isThinkingFold, m.document, m.webSearchStatus, m.toolStatus, m.removed, m.metadata,
            )
            .from(Message.tableName)
            .where(m.conversationId == conversationId)
        guard let rows = try? db.getRows(from: select) else { return [] }
        return rows.compactMap { row -> LegacyMessageRow? in
            guard let creation = Date(with: row[1]), let modified = Date(with: row[2]) else { return nil }
            let metadata = row[11].dataValue
            return LegacyMessageRow(
                objectId: row[0].stringValue, creation: creation, modified: modified, role: row[3].stringValue,
                thinkingDuration: row[4].doubleValue, reasoningContent: row[5].stringValue, isThinkingFold: row[6].int64Value != 0,
                document: row[7].stringValue, webSearchStatus: Message.WebSearchStatus(with: row[8]) ?? .init(),
                toolStatus: Message.ToolStatus(with: row[9]) ?? .init(), removed: row[10].int64Value != 0,
                metadata: metadata.isEmpty ? nil : metadata,
            )
        }
    }

    private func legacyAttachmentRows(messageIds: [Message.ID]) -> [LegacyAttachmentRow] {
        let a = Attachment.Properties.self
        let select = StatementSelect()
            .select(
                a.objectId, a.messageId, a.type, a.name, a.storageSuffix, a.previewImageData, a.imageRepresentation,
                a.representedDocument, a.removed, a.creation, a.modified,
            )
            .from(Attachment.tableName)
            .where(a.messageId.in(messageIds))
        guard let rows = try? db.getRows(from: select) else { return [] }
        return rows.compactMap { row -> LegacyAttachmentRow? in
            guard let creation = Date(with: row[9]), let modified = Date(with: row[10]) else { return nil }
            return LegacyAttachmentRow(
                objectId: row[0].stringValue, messageId: row[1].stringValue, type: row[2].stringValue, name: row[3].stringValue,
                storageSuffix: row[4].stringValue, previewImageData: row[5].dataValue, imageRepresentation: row[6].dataValue,
                representedDocument: row[7].stringValue, removed: row[8].int64Value != 0, creation: creation, modified: modified,
            )
        }
    }

    /// Resolves `model_id` metadata through the CloudModel table (name, endpoint host and API style only, never the
    /// token). `localModels` maps on-device model ids (MLX, Apple) to their names.
    func legacyModelLookup(localModels: [String: String] = [:]) -> LegacyConversationConverter.ModelLookup {
        var table: [String: LegacyModelInfo] = [:]
        let c = CloudModel.Properties.self
        // Only the columns named here are read; `token`, headers and body fields stay in the database.
        let select = StatementSelect().select(c.objectId, c.model_identifier, c.endpoint, c.response_format).from(CloudModel.tableName)
        for row in (try? db.getRows(from: select)) ?? [] {
            let host = URL(string: row[2].stringValue)?.host ?? ""
            let api = CloudModel.ResponseFormat(rawValue: row[3].stringValue) == .responses ? "openai-responses" : "openai-completions"
            table[row[0].stringValue] = LegacyModelInfo(model: row[1].stringValue, provider: host, api: api)
        }
        for (id, name) in localModels { table[id] = LegacyModelInfo(model: name, provider: LegacyModelInfo.localProvider, api: "") }
        return { table[$0] }
    }
}
