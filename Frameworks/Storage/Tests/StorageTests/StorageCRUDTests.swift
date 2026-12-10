import Foundation
@testable import Storage
import class Storage.Attachment
import Testing
import WCDBSwift

enum StorageTestSupport {
    static func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("StorageTests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    static func withTemporaryStorage(_ body: (Storage) throws -> Void) throws {
        try withTemporaryDirectory { dir in
            let storage = try Storage.makeForTesting(databaseDir: dir)
            defer { storage.db.close() }
            try body(storage)
        }
    }

    static func userVersion(_ db: Database) throws -> Int? {
        try db.getValue(from: StatementPragma().pragma(.userVersion))?.intValue
    }
}

struct CloudModelMCPTests {
    @Test
    func `cloud models and model context servers support CRUD and pending upload tracking`() throws {
        try StorageTestSupport.withTemporaryStorage { storage in
            let model = CloudModel(deviceId: Storage.deviceId, model_identifier: "unit-model", endpoint: "https://example.com/v1/chat/completions", token: "token")
            try storage.cloudModelPut(model)
            #expect(try #require(storage.cloudModel(with: model.id)).model_identifier == "unit-model" && storage.pendingUploadList(tables: [CloudModel.tableName]).first?.changes == .insert)
            storage.cloudModelEdit(identifier: model.id) { $0.update(\.name, to: "Renamed Model") }
            #expect(storage.cloudModel(with: model.id)?.name == "Renamed Model" && storage.pendingUploadList(tables: [CloudModel.tableName]).first?.changes == .update)

            let server = storage.modelContextServerMake {
                $0.update(\.name, to: "Unit MCP")
                $0.update(\.endpoint, to: "https://example.com/mcp")
            }
            #expect(storage.modelContextServerList().map(\.id) == [server.id] && storage.pendingUploadList(tables: [ModelContextServer.tableName]).first?.changes == .insert)
            storage.modelContextServerEdit(identifier: server.id) { $0.update(\.comment, to: "Updated") }
            #expect(storage.modelContextServerWith(server.id)?.comment == "Updated" && storage.pendingUploadList(tables: [ModelContextServer.tableName]).first?.changes == .update)

            storage.cloudModelRemove(identifier: model.id)
            storage.modelContextServerRemove(identifier: server.id)
            #expect(storage.cloudModel(with: model.id) == nil && storage.modelContextServerWith(server.id) == nil)
            #expect(storage.pendingUploadList(tables: [CloudModel.tableName]).first?.changes == .delete && storage.pendingUploadList(tables: [ModelContextServer.tableName]).first?.changes == .delete)
        }
    }
}

struct ConversationStorageTests {
    @Test
    func `conversation create update duplicate remove and upload queue lifecycle`() throws {
        try StorageTestSupport.withTemporaryStorage { storage in
            let conv = storage.conversationMake {
                $0.update(\.title, to: "Original")
                $0.update(\.shouldAutoRename, to: false)
            }
            #expect(storage.conversationList().map(\.id) == [conv.id] && storage.conversationListAllIdentifiers() == Set([conv.id]) && storage.pendingUploadList(tables: [Conversation.tableName]).map(\.changes) == [.insert])
            conv.update(\.title, to: "Updated")
            storage.conversationUpdate(object: conv)
            #expect(storage.conversationWith(identifier: conv.id)?.title == "Updated" && storage.pendingUploadList(tables: [Conversation.tableName]).map(\.changes) == [.update])

            let msg = storage.makeMessage(with: conv.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Hello")
            }
            let att = storage.attachmentMake(with: msg.id) {
                $0.update(\.name, to: "note.txt")
                $0.update(\.type, to: "text/plain")
                $0.update(\.representedDocument, to: "Attachment Body")
            }
            let dupID = try #require(storage.conversationDuplicate(identifier: conv.id) { $0.update(\.title, to: "Copy") })
            let dupMsgs = storage.listMessages(within: dupID)
            let dupMsg = try #require(dupMsgs.first)
            let dupAtt = try #require(storage.attachment(for: dupMsg.id).first)
            #expect(try #require(storage.conversationWith(identifier: dupID)).title == "Copy" && dupMsgs.count == 1 && dupMsg.id != msg.id && dupAtt.id != att.id)

            let queues = storage.pendingUploadList(tables: [Conversation.tableName])
            #expect(queues.count == 2 && queues.contains { $0.objectId == conv.id && $0.changes == .update } && queues.contains { $0.objectId == dupID && $0.changes == .insert })
            storage.conversationRemove(conversationWith: conv.id)
            #expect(storage.conversationWith(identifier: conv.id) == nil && storage.conversationListAllIdentifiers() == Set([dupID]))
            let removed = storage.pendingUploadList(tables: [Conversation.tableName])
            #expect(removed.count == 2 && removed.contains { $0.objectId == conv.id && $0.changes == .delete } && removed.contains { $0.objectId == dupID && $0.changes == .insert })
        }
    }
}

struct MessageStorageTests {
    @Test
    func `message lookup and deleteAfter remove later messages and attachments`() throws {
        try StorageTestSupport.withTemporaryStorage { storage in
            let conv = storage.conversationMake { $0.update(\.title, to: "Thread") }
            let msgs = [(Message.Role.user, "First"), (.assistant, "Second"), (.assistant, "Third")].map { role, doc in
                storage.makeMessage(with: conv.id) {
                    $0.update(\.role, to: role)
                    $0.update(\.document, to: doc)
                }
            }
            for (msg, name) in [(msgs[1], "second.txt"), (msgs[2], "third.txt")] {
                _ = storage.attachmentMake(with: msg.id) {
                    $0.update(\.name, to: name)
                    $0.update(\.type, to: "text/plain")
                }
            }
            #expect(storage.conversationIdentifierLookup(identifier: msgs[1].id) == conv.id && storage.listMessages(within: conv.id).map(\.id) == msgs.map(\.id))
            #expect(storage.attachment(for: msgs[1].id).count == 1 && storage.attachment(for: msgs[2].id).count == 1)
            storage.deleteAfter(messageIdentifier: msgs[0].id)
            #expect(storage.listMessages(within: conv.id).map(\.id) == [msgs[0].id] && storage.attachment(for: msgs[1].id).isEmpty && storage.attachment(for: msgs[2].id).isEmpty)
            let queues = storage.pendingUploadList(tables: [Message.tableName])
            #expect(queues.count == 3 && queues.contains { $0.objectId == msgs[0].id && $0.changes == .insert } && queues.contains { $0.objectId == msgs[1].id && $0.changes == .delete } && queues.contains { $0.objectId == msgs[2].id && $0.changes == .delete })
        }
    }
}
