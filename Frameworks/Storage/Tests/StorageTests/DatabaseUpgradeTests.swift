import Foundation
@testable import Storage
import class Storage.Attachment
import Testing
import WCDBSwift

struct DatabaseUpgradeTests {
    @Test
    func `legacy V1 database upgrades to the latest version without losing rows`() throws {
        try StorageTestSupport.withTemporaryDirectory { dir in
            try seedLegacyDatabase(at: dir.appendingPathComponent("database.db"))
            for _ in 0 ..< 2 {
                let storage = try Storage.makeForTesting(databaseDir: dir)
                defer { storage.db.close() }
                #expect(try StorageTestSupport.userVersion(storage.db) == DBVersion.latest.rawValue)
                let conv = try #require(storage.conversationList().first)
                #expect(storage.conversationList().count == 1 && conv.title == "Legacy Thread" && conv.isFavorite)
                let msgs = storage.listMessages(within: conv.id)
                #expect(msgs.map(\.document) == ["Hello", "World"] && msgs.map(\.role) == [.user, .assistant])
                #expect(try !storage.db.isTableExists(Memory.tableName) && storage.pendingUploadList(tables: [Memory.tableName]).isEmpty && storage.cloudModelList().map(\.model_identifier) == ["legacy-model"])
            }
        }
    }

    @Test
    func `fresh install creates the latest schema and survives a relaunch`() throws {
        try StorageTestSupport.withTemporaryDirectory { dir in
            let convID: Conversation.ID = try {
                let storage = try Storage.makeForTesting(databaseDir: dir)
                defer { storage.db.close() }
                #expect(try StorageTestSupport.userVersion(storage.db) == DBVersion.latest.rawValue)
                for table in [
                    Conversation.tableName, Message.tableName, Attachment.tableName, CloudModel.tableName,
                    ModelContextServer.tableName, ChatTemplateRecord.tableName, ConversationSummary.tableName, UploadQueue.tableName,
                ] { #expect(try storage.db.isTableExists(table), "missing table \(table)") }
                #expect(try !storage.db.isTableExists(Memory.tableName))
                return storage.conversationMake { $0.update(\.title, to: "Fresh") }.id
            }()
            let reopened = try Storage.makeForTesting(databaseDir: dir)
            defer { reopened.db.close() }
            #expect(try StorageTestSupport.userVersion(reopened.db) == DBVersion.latest.rawValue && reopened.conversationList().map(\.id) == [convID])
        }
    }

    private func seedLegacyDatabase(at url: URL) throws {
        let legacy = Database(at: url.path)
        defer { legacy.close() }
        try MigrationV0ToV1().migrate(db: legacy)
        let conv = ConversationV1()
        conv.id = 1
        conv.title = "Legacy Thread"
        conv.isFavorite = true
        try legacy.insert(conv, intoTable: ConversationV1.tableName)
        try legacy.insert([(1, Message.Role.user, "Hello"), (2, .assistant, "World")].map { id, role, doc -> MessageV1 in
            let msg = MessageV1()
            msg.id = Int64(id)
            msg.conversationId = conv.id
            msg.role = role
            msg.document = doc
            return msg
        }, intoTable: MessageV1.tableName)
        try legacy.insert(MemoryV1(content: "Prefers metric units"), intoTable: MemoryV1.tableName)
        try legacy.insert(CloudModelV1(model_identifier: "legacy-model", endpoint: "https://example.com/v1/chat/completions"), intoTable: CloudModelV1.tableName)
    }
}

struct TemplateMigrationTests {
    @Test
    func `V4 -> V5 creates ChatTemplate table and bumps userVersion`() throws {
        try expectStepMigration(MigrationV4ToV5(), creates: ChatTemplateRecord.tableName)
    }
}

struct ConversationSummaryMigrationTests {
    @Test
    func `ConversationSummary uses a deterministic sync object id`() {
        #expect(ConversationSummary(deviceId: "device-id", conversationId: "conversation-id").id == ConversationSummary.objectId(forConversationID: "conversation-id"))
    }

    @Test
    func `V5 -> V6 creates ConversationSummary table and bumps userVersion`() throws {
        try expectStepMigration(MigrationV5ToV6(), creates: ConversationSummary.tableName)
    }
}

private func expectStepMigration(_ migration: some DBMigration, creates table: String) throws {
    try StorageTestSupport.withTemporaryDirectory { dir in
        let db = Database(at: dir.appendingPathComponent("migration.db").path)
        defer { db.close() }
        try db.exec(StatementPragma().pragma(.userVersion).to(migration.fromVersion.rawValue))
        try migration.migrate(db: db)
        #expect(try db.isTableExists(table) && StorageTestSupport.userVersion(db) == migration.toVersion.rawValue)
    }
}
