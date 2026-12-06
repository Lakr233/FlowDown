//
//  Storage+Instance.swift
//  Conversation
//
//  Created by 秋星桥 on 1/21/25.
//

import Foundation
import WCDBSwift

public extension Storage {
    static func db() throws -> Storage {
        if let instance { return instance }
        let new = try Storage(name: "Main")
        instance = new
        return new
    }

    #if DEBUG
        package static func makeForTesting(
            name: String = "Test",
            databaseDir: URL,
        ) throws -> Storage {
            try Storage(name: name, databaseDir: databaseDir)
        }

        /// Runs the migrations that an open before the version check ran on a database whose
        /// `user_version` read 0: from version 0, one after the other, until one throws.
        /// Returns the error of the migration that threw, or nil when all of them ran.
        package static func runMigrationsFromVersion0ForTesting(
            databaseDir: URL,
            upTo lastVersion: Int = DBVersion.latest.rawValue,
        ) -> Error? {
            let database = Database(at: databaseDir.appendingPathComponent("database.db").path)
            defer { database.close() }
            let migrations: [DBMigration] = [
                MigrationV0ToV1(),
                MigrationV1ToV2(deviceId: Storage.deviceId, requiresDataMigration: true),
                MigrationV2ToV3(),
                MigrationV3ToV4(),
                MigrationV4ToV5(),
                MigrationV5ToV6(),
                MigrationV6ToV7(),
                MigrationV7ToV8(),
            ]
            for migration in migrations where migration.toVersion.rawValue <= lastVersion {
                do {
                    try migration.migrate(db: database)
                } catch {
                    return error
                }
            }
            return nil
        }

        /// Makes a database as 5.3.0 left it after a shrink: the tables of version 7, Memory
        /// among them, with a conversation and a message from the user, and `user_version` 0.
        /// Returns the identifier of the conversation.
        package static func makeShrunkVersion7DatabaseForTesting(
            databaseDir: URL,
            title: String,
        ) throws -> Conversation.ID {
            if let error = runMigrationsFromVersion0ForTesting(
                databaseDir: databaseDir,
                upTo: DBVersion.Version7.rawValue,
            ) {
                throw error
            }
            let database = Database(at: databaseDir.appendingPathComponent("database.db").path)
            defer { database.close() }
            let conversation = Conversation(deviceId: deviceId)
            conversation.title = title
            try database.insert(conversation, intoTable: Conversation.tableName)
            let message = Message(deviceId: deviceId)
            message.conversationId = conversation.objectId
            message.role = .user
            message.document = "\(title) document"
            try database.insert(message, intoTable: Message.tableName)
            try database.exec(StatementPragma().pragma(.userVersion).to(0))
            return conversation.objectId
        }
    #endif

    #if DEBUG
        /// Closes the database files, so a test can move them.
        package func closeForTesting() {
            db.close()
        }

        static func resetForTesting() {
            instance = nil
        }
    #endif

    static func setSyncEngine(_ syncEngine: SyncEngine) {
        instance?.syncEngine = syncEngine
    }

    private static var instance: Storage?
}
