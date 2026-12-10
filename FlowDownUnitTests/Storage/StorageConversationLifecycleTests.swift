import Foundation
@testable import Storage
import class Storage.Attachment
import Testing

@Suite(.serialized)
struct StorageConversationLifecycleTests {
    @Test
    func duplicateConversation_keepsCreationOrderSoDeleteAfterKeepsHistory() throws {
        try StorageUnitTestSupport.withStorage { storage in
            let conv = storage.conversationMake { $0.update(\.title, to: "Original") }
            insertMessages([.user, .assistant, .user, .assistant], into: conv.id, storage: storage)
            let dupID = try #require(storage.conversationDuplicate(identifier: conv.id) { _ in })
            let dup = storage.listMessages(within: dupID)
            try #require(dup.count == 4)
            #expect(Set(dup.map(\.creation)).count == dup.count && dup.map(\.document) == ["Message 0", "Message 1", "Message 2", "Message 3"])
            storage.deleteAfter(messageIdentifier: dup[1].id)
            #expect(storage.listMessages(within: dupID).map(\.id) == [dup[0].id, dup[1].id])
        }
    }

    @Test
    func duplicateConversation_copiesAndQueuesOnlyRowsInUse() throws {
        try StorageUnitTestSupport.withStorage { storage in
            let conv = storage.conversationMake { $0.update(\.title, to: "Original") }
            let msgs = insertMessages([.user, .assistant, .user, .assistant], into: conv.id, storage: storage)
            func attach(_ name: String, to msg: Message) {
                _ = storage.attachmentMake(with: msg.id) {
                    $0.name = name
                    $0.data = Data("\(name) data".utf8)
                    $0.representedDocument = "\(name) document"
                }
            }
            attach("removed", to: msgs[0])
            try storage.attachmentsMarkDelete(messageIds: [msgs[0].id])
            attach("kept", to: msgs[0])
            attach("cascaded", to: msgs[1])
            storage.delete(messageIdentifier: msgs[1].id)
            attach("orphan", to: msgs[1])

            let tables = StorageUnitTestSupport.coreTables
            let queuedBefore = Set(storage.pendingUploadList(tables: tables).map(\.id))
            let dupID = try #require(storage.conversationDuplicate(identifier: conv.id) { _ in })
            let dup = storage.listMessages(within: dupID)
            try #require(dup.count == 3)
            #expect(dup.map(\.document) == ["Message 0", "Message 2", "Message 3"] && dup.map(\.role) == [.user, .user, .assistant])
            #expect(dup.map(\.creation) == [msgs[0], msgs[2], msgs[3]].map(\.creation) && Set(dup.map(\.id)).isDisjoint(with: msgs.map(\.id)))

            let copied = dup.flatMap { storage.attachment(for: $0.id) }
            try #require(copied.count == 1)
            #expect(copied[0].messageId == dup[0].id && copied[0].name == "kept" && copied[0].data == Data("kept data".utf8) && copied[0].representedDocument == "kept document")

            let queued = storage.pendingUploadList(tables: tables).filter { !queuedBefore.contains($0.id) }
            #expect(queued.allSatisfy { $0.changes == .insert } && queued.count == 5)
            #expect(Set(queued.map { "\($0.tableName) \($0.objectId)" }) == Set(
                ["\(Conversation.tableName) \(dupID)"] + dup.map { "\(Message.tableName) \($0.id)" } + copied.map { "\(Attachment.tableName) \($0.id)" },
            ))
        }
    }

    @Test
    func deleteSupplementMessage_removesOnlyTheRowsDirectlyBefore() throws {
        try StorageUnitTestSupport.withStorage { storage in
            let conv = storage.conversationMake { $0.update(\.title, to: "Supplements") }
            let ids = insertMessages([.user, .hint, .webSearch, .assistant, .user, .webSearch, .hint, .assistant], into: conv.id, storage: storage).map(\.id)
            let remaining = [ids[0], ids[1], ids[2], ids[3], ids[4], ids[7]]
            storage.deleteSupplementMessage(nextTo: ids[7])
            #expect(storage.listMessages(within: conv.id).map(\.id) == remaining)
            storage.deleteSupplementMessage(nextTo: ids[4])
            #expect(storage.listMessages(within: conv.id).map(\.id) == remaining)
        }
    }

    @Test
    func eraseAllData_removesConversationSummaries() throws {
        try StorageUnitTestSupport.withStorage { storage in
            let conv = storage.conversationMake { $0.update(\.title, to: "Summarized") }
            let summary = ConversationSummary(deviceId: Storage.deviceId, conversationId: conv.id)
            try storage.insertOrUpdateSummary(summary)
            #expect(try storage.getRecentSummaries().count == 1)
            try storage.eraseAllData()
            #expect(try storage.getRecentSummaries().isEmpty && storage.getSummary(forConversation: conv.id) == nil)
            #expect(storage.pendingUploadList(tables: [ConversationSummary.tableName]).contains { $0.objectId == summary.id && $0.changes == .delete })
        }
    }
}

@Suite(.serialized)
struct StorageDatabaseTransferTests {
    @Test
    func exportDatabase_includesModelContextServers() throws {
        try StorageUnitTestSupport.withStorage { storage in
            _ = storage.modelContextServerMake {
                $0.update(\.name, to: "Example")
                $0.update(\.endpoint, to: "https://example.com/mcp")
            }
            let exportDir = try storage.exportDatabase().get()
            defer { try? FileManager.default.removeItem(at: exportDir) }
            #expect(try Storage.makeForTesting(name: "Exported", databaseDir: exportDir).modelContextServerList().map(\.endpoint) == ["https://example.com/mcp"])
        }
    }

    @Test(arguments: [(498, 3), (500, 1)])
    func reinitializeUploadQueue_creationTieAtPageBoundary_queuesEachRowOnce(firstCount: Int, secondCount: Int) throws {
        try StorageUnitTestSupport.withStorage { storage in
            let conv = storage.conversationMake { $0.update(\.title, to: "Shared Creation") }
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let creations = Array(repeating: base, count: firstCount) + Array(repeating: base.addingTimeInterval(1), count: secondCount)
            let msgs = insertMessages(Array(repeating: .user, count: creations.count), creations: creations, into: conv.id, storage: storage)
            try #require(storage.listMessages(within: conv.id).count == msgs.count)
            try storage.reinitializeUploadQueue()
            let lastID = try #require(storage.pendingUploadList(tables: [Message.tableName]).map(\.id).max())
            let queued = storage.pendingUploadList(queueIds: Array(0 ... lastID)).filter { $0.tableName == Message.tableName }
            #expect(queued.count == msgs.count && Set(queued.map(\.objectId)) == Set(msgs.map(\.id)))
        }
    }

    @Test
    func reopeningStorage_reschedulesUploadsLeftUploading() throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageDatabaseTransferTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = try Storage.makeForTesting(databaseDir: dir)
        let conv = storage.conversationMake { $0.update(\.title, to: "Upload") }
        _ = storage.makeMessage(with: conv.id) { $0.update(\.document, to: "Hello") }
        let queued = storage.pendingUploadList(tables: [Message.tableName])
        #expect(!queued.isEmpty)
        try storage.pendingUploadChangeState(by: queued.map { ($0.id, .uploading) })
        #expect(storage.pendingUploadList(tables: [Message.tableName]).isEmpty)
        #expect(try Storage.makeForTesting(databaseDir: dir).pendingUploadList(tables: [Message.tableName]).map(\.id) == queued.map(\.id))
    }
}

@discardableResult
private func insertMessages(_ roles: [Message.Role], creations: [Date]? = nil, into convID: Conversation.ID, storage: Storage) -> [Message] {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let messages: [Message] = roles.enumerated().map { index, role in
        let msg = storage.makeMessage(with: convID, skipSave: true) {
            $0.update(\.role, to: role)
            $0.update(\.document, to: "Message \(index)")
        }
        msg.creation = creations?[index] ?? base.addingTimeInterval(TimeInterval(index))
        return msg
    }
    storage.messagePut(messages: messages)
    return messages
}
