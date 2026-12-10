import Foundation
import OSLog
import WCDBSwift

// WCDB's vacuum rebuilds the file from tables alone and leaves `PRAGMA user_version` at 0.
// When an open sees version 0 on an existing database, inspect the schema to infer the real version.

struct DatabaseSchema: Equatable {
    var columns: [String: Set<String>]

    static let inspectedTables = [
        Conversation.tableName, Message.tableName, Attachment.tableName,
        CloudModel.tableName, ModelContextServer.tableName,
        SyncMetadata.tableName, UploadQueue.tableName,
        ChatTemplateRecord.tableName, ConversationSummary.tableName,
        SyncDeferredDeletion.tableName, Memory.tableName,
    ]

    func hasTable(_ name: String) -> Bool { columns[name] != nil }

    /// Inferred version for V2+ databases, or `nil` for legacy V1 tables.
    /// Lower-than-actual estimates are safe because V2..V7 migrations are idempotent additive checks.
    var inferredVersion: DBVersion? {
        let syncedColumns: Set<String> = ["objectId", "deviceId", "removed", "modified"]
        let v2Tables = [
            Conversation.tableName, Message.tableName, Attachment.tableName,
            CloudModel.tableName, ModelContextServer.tableName,
        ]
        guard v2Tables.allSatisfy({ columns[$0]?.isSuperset(of: syncedColumns) == true }),
              hasTable(SyncMetadata.tableName),
              hasTable(UploadQueue.tableName)
        else { return nil }

        guard hasTable(ChatTemplateRecord.tableName) else { return .Version2 }
        guard hasTable(ConversationSummary.tableName) else { return .Version5 }
        guard hasTable(SyncDeferredDeletion.tableName) else { return .Version6 }
        guard !hasTable(Memory.tableName) else { return .Version7 }
        return .Version8
    }
}

extension Storage {
    func readUserVersion() throws -> Int {
        guard let value = try db.getValue(from: StatementPragma().pragma(.userVersion)) else {
            throw NSError(domain: "Storage", code: -1, userInfo: [NSLocalizedDescriptionKey: "No value for pragma user_version"])
        }
        return Int(value.int64Value)
    }

    func writeUserVersion(_ version: Int) throws {
        try db.exec(StatementPragma().pragma(.userVersion).to(version))
    }

    func databaseSchema() throws -> DatabaseSchema {
        var columns: [String: Set<String>] = [:]
        for table in DatabaseSchema.inspectedTables where try db.isTableExists(table) {
            let rows = try db.getRows(from: StatementPragma().pragma(.tableInfo).with(table))
            columns[table] = Set(rows.map { $0[1].stringValue })
        }
        return DatabaseSchema(columns: columns)
    }

    func restoreVersionFromSchema() -> DBVersion? {
        let schema: DatabaseSchema
        do {
            schema = try databaseSchema()
        } catch {
            Logger.database.errorFile("[*] user_version is 0 and the tables cannot be read: \(error.localizedDescription)")
            return nil
        }
        guard let version = schema.inferredVersion else {
            Logger.database.infoFile("[*] user_version is 0 and the tables are older than version 2")
            return nil
        }
        do {
            try writeUserVersion(version.rawValue)
            Logger.database.infoFile("[*] user_version is 0 but the tables are those of version \(version.rawValue), version restored")
        } catch {
            Logger.database.errorFile("[*] user_version is 0 but the tables are those of version \(version.rawValue), unable to write it: \(error.localizedDescription)")
        }
        return version
    }
}
