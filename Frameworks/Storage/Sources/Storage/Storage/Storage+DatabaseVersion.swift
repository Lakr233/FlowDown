//
//  Storage+DatabaseVersion.swift
//  Storage
//

import Foundation
import OSLog
import WCDBSwift

// The version of the database is kept in `PRAGMA user_version`, which only the migrations write.
// A shrink used to leave it at 0: WCDB's vacuum builds the new file from the tables alone and
// never copies it. An open then took the database for one from before version 1, ran the
// migration from version 0, which threw, and moved the whole database aside.
//
// When the version reads 0, the tables tell which migrations already ran.

extension DBVersion {
    static var latest: DBVersion {
        allCases.last!
    }
}

/// The tables a database has that tell its version, with their columns.
struct DatabaseSchema: Equatable {
    /// The columns of each inspected table that exists.
    var columns: [String: Set<String>]

    static let inspectedTables = [
        Conversation.tableName,
        Message.tableName,
        Attachment.tableName,
        CloudModel.tableName,
        ModelContextServer.tableName,
        SyncMetadata.tableName,
        UploadQueue.tableName,
        ChatTemplateRecord.tableName,
        ConversationSummary.tableName,
        SyncDeferredDeletion.tableName,
        Memory.tableName,
    ]

    func hasTable(_ name: String) -> Bool {
        columns[name] != nil
    }

    /// The version the tables show, or nil when they are not those of version 2 or later. A
    /// database from before version 1, whose version is 0 for real, has the tables of version 1,
    /// keyed by an integer `id`, so it gets nil and is migrated from version 0 as it always was.
    ///
    /// A version lower than the real one is safe: every migration from version 2 on only adds
    /// what is missing, and the one to version 8 only drops what is left of Memory. So a version
    /// is only taken when a table that its migration alone creates is there.
    var inferredVersion: DBVersion? {
        // MigrationV1ToV2 gave each synced table these columns, and added the sync tables.
        let syncedColumns: Set<String> = ["objectId", "deviceId", "removed", "modified"]
        let syncedTables = [
            Conversation.tableName,
            Message.tableName,
            Attachment.tableName,
            CloudModel.tableName,
            ModelContextServer.tableName,
        ]
        guard syncedTables.allSatisfy({ columns[$0]?.isSuperset(of: syncedColumns) == true }),
              hasTable(SyncMetadata.tableName),
              hasTable(UploadQueue.tableName)
        else { return nil }

        // MigrationV2ToV3 and MigrationV3ToV4 add columns that a database made since version 2
        // already has, so they leave no trace of their own: they run again from version 2.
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
            throw NSError(
                domain: "Storage",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No value for pragma user_version"],
            )
        }
        return Int(value.int64Value)
    }

    func writeUserVersion(_ version: Int) throws {
        try db.exec(StatementPragma().pragma(.userVersion).to(version))
    }

    func databaseSchema() throws -> DatabaseSchema {
        var columns: [String: Set<String>] = [:]
        for table in DatabaseSchema.inspectedTables {
            guard try db.isTableExists(table) else { continue }
            // table_info has a row per column, its name second
            let rows = try db.getRows(from: StatementPragma().pragma(.tableInfo).with(table))
            columns[table] = Set(rows.map { $0[1].stringValue })
        }
        return DatabaseSchema(columns: columns)
    }

    /// For a database whose version reads 0: the version its tables show, written back to it.
    /// Nil when the tables are not those of version 2 or later, or cannot be read.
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
            // the migrations run from the version in use all the same, and write it when there is one to run
            Logger.database.errorFile("[*] user_version is 0 but the tables are those of version \(version.rawValue), unable to write it: \(error.localizedDescription)")
        }
        return version
    }
}
