import Foundation
import WCDBSwift

// MARK: - Generic Syncable CRUD Helpers

extension Storage {
    func listActive<T: Syncable>(
        _: T.Type,
        where extra: WCDBSwift.Expression? = nil,
        orderBy: [any OrderingTermConvertible]? = nil,
    ) -> [T] {
        guard hasBackingDatabase else { return [] }
        let condition: WCDBSwift.Expression = if let extra { extra && SyncColumn.removed == false } else { SyncColumn.removed == false }
        return (try? db.getObjects(fromTable: T.tableName, where: condition, orderBy: orderBy)) ?? []
    }

    func activeObject<T: Syncable>(_: T.Type, id: String) -> T? {
        guard hasBackingDatabase else { return nil }
        return try? db.getObject(fromTable: T.tableName, where: SyncColumn.objectId == id && SyncColumn.removed == false)
    }

    func insertSyncable<T: Syncable>(_ object: T, skipSave: Bool = false, configure: ((T) -> Void)? = nil) -> T {
        configure?(object)
        object.creation = .now
        object.modified = object.creation
        guard !skipSave else { return object }
        try? runTransaction { handle in
            try handle.insert([object], intoTable: T.tableName)
            try self.pendingUploadEnqueue(sources: [(object, .insert)], handle: handle)
        }
        return object
    }

    func putAndSync<T: Syncable>(_ objects: [T]) {
        guard !objects.isEmpty else { return }
        try? putSyncable(objects)
        if !isReadOnly { Task { try? await syncEngine?.sendChanges() } }
    }

    func editSyncable<T: Syncable>(_: T.Type, id: String, restoreInsertModified: Bool = true, skipSync: Bool = false, _ block: (inout T) -> Void) {
        guard var object: T = try? db.getObject(fromTable: T.tableName, where: SyncColumn.objectId == id) else { return }
        block(&object)
        try? putSyncable([object], restoreInsertModified: restoreInsertModified, skipSync: skipSync)
    }

    func execMarkRemoved(table: String, modified: Date, where condition: WCDBSwift.Expression, handle: Handle? = nil) throws {
        let update = StatementUpdate().update(table: table)
            .set(SyncColumn.removed).to(true)
            .set(SyncColumn.modified).to(modified)
            .where(condition)
        if let handle { try handle.exec(update) } else { try db.exec(update) }
    }

    func markRemoved<T: Syncable>(
        _: T.Type,
        where fetchCondition: WCDBSwift.Expression,
        updateWhere: WCDBSwift.Expression? = nil,
        orderBy: [any OrderingTermConvertible]? = nil,
        handle: Handle? = nil,
    ) throws {
        try runTransaction(handle: handle) { [self] handle in
            let objects: [T] = try handle.getObjects(fromTable: T.tableName, where: fetchCondition, orderBy: orderBy)
            guard !objects.isEmpty else { return }
            let modified = Date.now
            for object in objects {
                object.removed = true
                object.markModified(modified)
            }
            let target = updateWhere ?? SyncColumn.objectId.in(objects.map(\.objectId))
            try execMarkRemoved(table: T.tableName, modified: modified, where: target, handle: handle)
            try pendingUploadEnqueue(sources: objects.map { ($0, .delete) }, handle: handle)
        }
    }
}

// MARK: - Attachment

public extension Storage {
    typealias AttachmentMakeInitDataBlock = (Attachment) -> Void

    func attachment(for messageID: String) -> [Attachment] {
        listActive(Attachment.self, where: Attachment.Properties.messageId == messageID, orderBy: [Attachment.Properties.creation.order(.ascending)])
    }

    func attachmentMake(with messageID: String, skipSave: Bool = false, block: AttachmentMakeInitDataBlock? = nil) -> Attachment {
        let attachment = Attachment(deviceId: Self.deviceId)
        attachment.messageId = messageID
        return insertSyncable(attachment, skipSave: skipSave, configure: block)
    }

    func attachmentsUpdate(_ attachments: [Attachment]) {
        guard !attachments.isEmpty else { return }
        try? putSyncable(attachments)
    }

    func attachmentsMarkDelete(messageIds: [Message.ID], handle: Handle? = nil) throws {
        guard !messageIds.isEmpty else { return }
        try markRemoved(
            Attachment.self,
            where: Attachment.Properties.messageId.in(messageIds) && Attachment.Properties.removed == false,
            updateWhere: Attachment.Properties.messageId.in(messageIds),
            handle: handle,
        )
    }

    func attachmentsMarkDelete(handle: Handle) throws {
        try markRemoved(Attachment.self, where: Attachment.Properties.removed == false, updateWhere: Attachment.Properties.removed == false, handle: handle)
    }
}

// MARK: - ChatTemplateRecord

public extension Storage {
    func templateList() -> [ChatTemplateRecord] {
        listActive(ChatTemplateRecord.self, orderBy: [
            ChatTemplateRecord.Properties.sortIndex.order(.ascending),
            ChatTemplateRecord.Properties.creation.order(.ascending),
        ])
    }

    func template(with identifier: ChatTemplateRecord.ID) -> ChatTemplateRecord? { activeObject(ChatTemplateRecord.self, id: identifier) }
    func templateSave(record: ChatTemplateRecord) { templateSave(records: [record]) }
    func templateSave(records: [ChatTemplateRecord]) { putAndSync(records) }

    func templateMarkDelete(identifier: ChatTemplateRecord.ID) {
        guard !identifier.isEmpty else { return }
        try? markRemoved(ChatTemplateRecord.self, where: ChatTemplateRecord.Properties.objectId == identifier)
    }

    func templateReorder(_ orderedIDs: [ChatTemplateRecord.ID]) {
        guard !orderedIDs.isEmpty else { return }
        try? runTransaction { [self] handle in
            let templates: [ChatTemplateRecord] = try handle.getObjects(
                fromTable: ChatTemplateRecord.tableName,
                where: ChatTemplateRecord.Properties.objectId.in(orderedIDs) && ChatTemplateRecord.Properties.removed == false,
            )
            let byID = Dictionary(uniqueKeysWithValues: templates.map { ($0.objectId, $0) })
            let now = Date.now
            var updates: [ChatTemplateRecord] = []
            for (index, id) in orderedIDs.enumerated() {
                guard let item = byID[id], item.sortIndex != Double(index) else { continue }
                item.sortIndex = Double(index)
                item.markModified(now)
                updates.append(item)
            }
            guard !updates.isEmpty else { return }
            try handle.insertOrReplace(updates, intoTable: ChatTemplateRecord.tableName)
            try pendingUploadEnqueue(sources: updates.map { ($0, .update) }, handle: handle)
        }
        if !isReadOnly { Task { try? await syncEngine?.sendChanges() } }
    }

    func templateNextSortIndex() -> Double {
        guard hasBackingDatabase else { return 0 }
        let select = StatementSelect().select(ChatTemplateRecord.Properties.sortIndex.max())
            .from(ChatTemplateRecord.tableName)
            .where(ChatTemplateRecord.Properties.removed == false)
        return ((try? db.getRow(from: select))?[0].doubleValue ?? -1) + 1
    }
}

// MARK: - CloudModel

public extension Storage {
    func cloudModelList() -> [CloudModel] {
        listActive(CloudModel.self, orderBy: [CloudModel.Properties.model_identifier.order(.ascending)])
    }

    func cloudModelPut(_ object: CloudModel) throws { try cloudModelPut(objects: [object]) }
    func cloudModelPut(objects: [CloudModel]) throws { if !objects.isEmpty { try putSyncable(objects) } }
    func cloudModel(with identifier: CloudModel.ID) -> CloudModel? { activeObject(CloudModel.self, id: identifier) }
    func cloudModelEdit(identifier: CloudModel.ID, _ block: @escaping (inout CloudModel) -> Void) { editSyncable(CloudModel.self, id: identifier, block) }
    func cloudModelRemove(identifier: CloudModel.ID) { try? markRemoved(CloudModel.self, where: CloudModel.Properties.objectId == identifier) }
}

// MARK: - Conversation

public extension Storage {
    typealias ConversationMakeInitDataBlock = (Conversation) -> Void

    func conversationList() -> [Conversation] {
        listActive(Conversation.self, orderBy: [Conversation.Properties.creation.order(.descending)])
    }

    func conversationListAllIdentifiers() -> Set<Conversation.ID> {
        guard hasBackingDatabase else { return [] }
        let ids = try? db.getColumn(on: Conversation.Properties.objectId, fromTable: Conversation.tableName, where: Conversation.Properties.removed == false)
        return Set(ids?.map(\.stringValue) ?? [])
    }

    /// The ids of the conversations that are not deleted; throws when the database cannot be read (unlike
    /// `conversationListAllIdentifiers`, whose empty set cannot be told from a failed read).
    func conversationActiveIdentifiers() throws -> Set<Conversation.ID> {
        guard hasBackingDatabase, try db.isTableExists(Conversation.tableName) else { return [] }
        let ids = try db.getColumn(on: Conversation.Properties.objectId, fromTable: Conversation.tableName, where: Conversation.Properties.removed == false)
        return Set(ids.map(\.stringValue))
    }

    /// The ids of the conversation rows, those not deleted and those marked deleted (`removed`), read at once; throws
    /// when the database cannot be read. A conversation in neither has no row.
    func conversationIdentifiersByRemoval() throws -> (active: Set<Conversation.ID>, removed: Set<Conversation.ID>) {
        guard hasBackingDatabase, try db.isTableExists(Conversation.tableName) else { return ([], []) }
        let select = StatementSelect().select(Conversation.Properties.objectId, Conversation.Properties.removed).from(Conversation.tableName)
        var active: Set<Conversation.ID> = []
        var removed: Set<Conversation.ID> = []
        for row in try db.getRows(from: select) {
            if row[1].int64Value != 0 { removed.insert(row[0].stringValue) } else { active.insert(row[0].stringValue) }
        }
        return (active, removed)
    }

    func conversationMake(skipSave: Bool = false, _ block: ConversationMakeInitDataBlock?) -> Conversation {
        insertSyncable(Conversation(deviceId: Self.deviceId), skipSave: skipSave, configure: block)
    }

    func conversationUpdate(object: Conversation) { conversationUpdate(objects: [object]) }
    func conversationUpdate(objects: [Conversation]) { putAndSync(objects) }
    func conversationWith(identifier: Conversation.ID) -> Conversation? { activeObject(Conversation.self, id: identifier) }

    func conversationIds(by messageIds: [Message.ID]) -> [Conversation.ID: [Message.ID]] {
        guard hasBackingDatabase, !messageIds.isEmpty else { return [:] }
        let select = StatementSelect().select(Message.Properties.conversationId, Message.Properties.objectId)
            .from(Message.tableName)
            .where(Message.Properties.objectId.in(messageIds))
        guard let rows = try? db.getRows(from: select), !rows.isEmpty else { return [:] }
        var result: [Conversation.ID: [Message.ID]] = [:]
        for row in rows { result[row[0].stringValue, default: []].append(row[1].stringValue) }
        return result
    }

    func conversationRemove(conversationWith identifier: Conversation.ID) {
        try? conversationMarkRemoved(conversationWith: identifier)
    }

    /// `conversationRemove` that throws when the row cannot be marked deleted: the 6.0 path then keeps the conversation's
    /// file (review of commit 8, L4).
    func conversationMarkRemoved(conversationWith identifier: Conversation.ID) throws {
        guard !identifier.isEmpty else { return }
        try runTransaction { [self] in try conversationMarkDelete(conversationId: identifier, handle: $0) }
    }

    @discardableResult
    func conversationDuplicate(identifier: Conversation.ID, customize: @escaping (Conversation) -> Void) -> Conversation.ID? {
        guard !identifier.isEmpty else { return nil }
        var duplicateID: Conversation.ID?
        try? db.run { handler -> Bool in
            do {
                duplicateID = try self.executeDuplicationTransaction(identifier: identifier, handle: handler, customize: customize)
                return true
            } catch {
                assertionFailure(error.localizedDescription)
                return false
            }
        }
        return duplicateID
    }

    private func executeDuplicationTransaction(identifier: Conversation.ID, handle: Handle, customize: (Conversation) -> Void) throws -> Conversation.ID {
        guard let conv: Conversation = try handle.getObject(fromTable: Conversation.tableName, where: Conversation.Properties.objectId == identifier)
        else { throw NSError() }

        let now = Date.now
        conv.objectId = UUID().uuidString
        customize(conv)
        conv.creation = now
        conv.modified = now
        guard conv.objectId != identifier else {
            assertionFailure()
            throw NSError()
        }
        try handle.insert([conv], intoTable: Conversation.tableName)

        let newConvId = conv.objectId
        var pendingUpload: [(source: any Syncable, changes: UploadQueue.Changes)] = [(conv, .insert)]

        // Only copy active rows; a copied removed row would upload as an insert without a follow-up delete.
        let messages: [Message] = try handle.getObjects(
            fromTable: Message.tableName,
            where: Message.Properties.conversationId == identifier && Message.Properties.removed == false,
            orderBy: [Message.Properties.creation.order(.ascending)],
        )
        for message in messages {
            let oldMessageId = message.objectId
            // Copies keep original creation timestamps so ordering and deleteAfter remain intact.
            message.objectId = UUID().uuidString
            message.conversationId = newConvId
            message.modified = now
            guard message.objectId != oldMessageId else {
                assertionFailure()
                throw NSError()
            }
            try handle.insert(message, intoTable: Message.tableName)
            pendingUpload.append((message, .insert))

            let attachments: [Attachment] = try handle.getObjects(
                fromTable: Attachment.tableName,
                where: Attachment.Properties.messageId == oldMessageId && Attachment.Properties.removed == false,
            )
            for attachment in attachments {
                let oldAttachmentId = attachment.objectId
                attachment.objectId = UUID().uuidString
                attachment.messageId = message.objectId
                attachment.modified = now
                guard attachment.objectId != oldAttachmentId else {
                    assertionFailure()
                    throw NSError()
                }
                try handle.insert(attachment, intoTable: Attachment.tableName)
                pendingUpload.append((attachment, .insert))
            }
        }

        try pendingUploadEnqueue(sources: pendingUpload, handle: handle)
        return newConvId
    }

    func conversationMarkDelete(conversationId: Conversation.ID, handle: Handle) throws {
        guard !conversationId.isEmpty,
              let conv: Conversation = try handle.getObject(fromTable: Conversation.tableName, where: Conversation.Properties.objectId == conversationId)
        else { return }
        conv.removed = true
        conv.markModified()
        try messageMarkDelete(conversationID: conversationId, handle: handle)
        try execMarkRemoved(table: Conversation.tableName, modified: conv.modified, where: Conversation.Properties.objectId == conversationId, handle: handle)
        try pendingUploadEnqueue(sources: [(conv, .delete)], handle: handle)
    }

    func conversationMarkDelete(handle: Handle) throws {
        try markRemoved(Conversation.self, where: Conversation.Properties.removed == false, orderBy: [Conversation.Properties.modified.order(.ascending)], handle: handle)
    }
}

// MARK: - ConversationSummary

public extension Storage {
    func insertOrUpdateSummary(_ summary: ConversationSummary) throws {
        try runTransaction { [self] handle in
            let existing: ConversationSummary? = try handle.getObject(
                fromTable: ConversationSummary.tableName,
                where: ConversationSummary.Properties.objectId == summary.objectId,
            )
            try handle.insertOrReplace([summary], intoTable: ConversationSummary.tableName)
            try pendingUploadEnqueue(sources: [(summary, existing != nil ? .update : .insert)], handle: handle)
        }
    }

    func getSummary(forConversation conversationId: String) throws -> ConversationSummary? {
        guard hasBackingDatabase, try db.isTableExists(ConversationSummary.tableName) else { return nil }
        return try db.getObject(
            fromTable: ConversationSummary.tableName,
            where: ConversationSummary.Properties.conversationId == conversationId && ConversationSummary.Properties.removed == false,
        )
    }

    func getRecentSummaries(limit: Int = 15) throws -> [ConversationSummary] {
        guard hasBackingDatabase, try db.isTableExists(ConversationSummary.tableName) else { return [] }
        return try db.getObjects(
            fromTable: ConversationSummary.tableName,
            where: ConversationSummary.Properties.removed == false,
            orderBy: [ConversationSummary.Properties.modified.order(.descending)],
            limit: limit,
        )
    }

    func deleteSummary(forConversation conversationId: String) throws {
        try runTransaction { [self] handle in
            let existing: ConversationSummary? = try handle.getObject(
                fromTable: ConversationSummary.tableName,
                where: ConversationSummary.Properties.conversationId == conversationId && ConversationSummary.Properties.removed == false,
            )
            let modified = Date.now
            try execMarkRemoved(table: ConversationSummary.tableName, modified: modified, where: ConversationSummary.Properties.conversationId == conversationId, handle: handle)
            if let existing {
                existing.removed = true
                existing.markModified(modified)
                try pendingUploadEnqueue(sources: [(existing, .delete)], handle: handle)
            }
        }
    }
}

// MARK: - Message

public extension Storage {
    typealias MessageMakeInitDataBlock = (Message) -> Void

    func makeMessage(with conversationID: Conversation.ID, skipSave: Bool = false, _ block: MessageMakeInitDataBlock?) -> Message {
        let message = Message(deviceId: Self.deviceId)
        message.conversationId = conversationID
        return insertSyncable(message, skipSave: skipSave, configure: block)
    }

    func listMessages(within conv: Conversation.ID) -> [Message] {
        listActive(Message.self, where: Message.Properties.conversationId == conv, orderBy: [Message.Properties.creation.order(.ascending)])
    }

    func messagePut(object: Message) { messagePut(messages: [object]) }
    func messagePut(messages: [Message]) { putAndSync(messages) }
    func delete(messageIdentifier: Message.ID) { try? messageMarkDelete(messageIds: [messageIdentifier]) }
    func deleteAfter(messageIdentifier: Message.ID) { try? messageMarkDeleteAfter(messageId: messageIdentifier) }

    func conversationIdentifierLookup(identifier: Message.ID) -> Conversation.ID? {
        guard !identifier.isEmpty else { return nil }
        guard let cid = activeObject(Message.self, id: identifier)?.conversationId else {
            assertionFailure()
            return nil
        }
        return cid
    }

    /// Deletes supplement rows (web search, hints) directly preceding `messageIdentifier`.
    func deleteSupplementMessage(nextTo messageIdentifier: Message.ID) {
        guard !messageIdentifier.isEmpty else { return }
        guard let message: Message = try? db.getObject(fromTable: Message.tableName, where: Message.Properties.objectId == messageIdentifier) else {
            assertionFailure()
            return
        }
        let preceding = listActive(
            Message.self,
            where: Message.Properties.conversationId == message.conversationId
                && Message.Properties.objectId != messageIdentifier
                && Message.Properties.creation <= message.creation,
            orderBy: [Message.Properties.creation.order(.descending)],
        )
        let toDelete = preceding.prefix(while: \.role.isSupplementKind).map(\.objectId)
        if !toDelete.isEmpty { try? messageMarkDelete(messageIds: toDelete) }
    }

    func messageMarkDelete(messageIds: [Message.ID]) throws {
        guard !messageIds.isEmpty else { return }
        let messages: [Message] = try db.getObjects(fromTable: Message.tableName, where: Message.Properties.objectId.in(messageIds))
        try markMessagesDeleted(messages)
    }

    func messageMarkDelete(conversationID: Conversation.ID, handle: Handle) throws {
        guard !conversationID.isEmpty else { return }
        let messages: [Message] = try handle.getObjects(
            fromTable: Message.tableName,
            where: Message.Properties.conversationId == conversationID && Message.Properties.removed == false,
        )
        try markMessagesDeleted(messages, handle: handle)
    }

    func messageMarkDeleteAfter(messageId: Message.ID) throws {
        guard !messageId.isEmpty else { return }
        guard let message: Message = try? db.getObject(fromTable: Message.tableName, where: Message.Properties.objectId == messageId) else {
            assertionFailure()
            return
        }
        let messages: [Message] = try db.getObjects(
            fromTable: Message.tableName,
            where: Message.Properties.objectId != messageId
                && Message.Properties.creation >= message.creation
                && Message.Properties.conversationId == message.conversationId,
        )
        try markMessagesDeleted(messages)
    }

    func messageMarkDelete(skipAttachment: Bool = false, handle: Handle) throws {
        let messages: [Message] = try handle.getObjects(fromTable: Message.tableName, where: Message.Properties.removed == false)
        try markMessagesDeleted(messages, skipAttachment: skipAttachment, handle: handle)
    }

    private func markMessagesDeleted(_ messages: [Message], skipAttachment: Bool = false, handle: Handle? = nil) throws {
        guard !messages.isEmpty else { return }
        let deletedIds = messages.map(\.objectId)
        let modified = Date.now
        for message in messages {
            message.removed = true
            message.markModified(modified)
        }
        try execMarkRemoved(table: Message.tableName, modified: modified, where: Message.Properties.objectId.in(deletedIds), handle: handle)
        if !skipAttachment { try attachmentsMarkDelete(messageIds: deletedIds, handle: handle) }
        try pendingUploadEnqueue(sources: messages.map { ($0, .delete) }, handle: handle)
    }
}

// MARK: - ModelContextServer

public extension Storage {
    typealias ModelContextServerMakeInitDataBlock = (ModelContextServer) -> Void

    func modelContextServerList() -> [ModelContextServer] {
        listActive(ModelContextServer.self, orderBy: [ModelContextServer.Properties.creation.order(.ascending)])
    }

    func modelContextServerMake(_ block: ModelContextServerMakeInitDataBlock? = nil) -> ModelContextServer {
        insertSyncable(ModelContextServer(), configure: block)
    }

    func modelContextServerPut(object: ModelContextServer) { modelContextServerPut(objects: [object]) }

    func modelContextServerPut(objects: [ModelContextServer], skipSync: Bool = false) {
        if !objects.isEmpty { try? putSyncable(objects, restoreInsertModified: false, skipSync: skipSync) }
    }

    func modelContextServerWith(_ identifier: ModelContextServer.ID) -> ModelContextServer? {
        activeObject(ModelContextServer.self, id: identifier)
    }

    func modelContextServerEdit(identifier: ModelContextServer.ID, skipSync: Bool = false, _ block: @escaping (inout ModelContextServer) -> Void) {
        editSyncable(ModelContextServer.self, id: identifier, restoreInsertModified: false, skipSync: skipSync, block)
    }

    func modelContextServerRemove(identifier: ModelContextServer.ID) {
        try? markRemoved(ModelContextServer.self, where: ModelContextServer.Properties.objectId == identifier)
    }
}
