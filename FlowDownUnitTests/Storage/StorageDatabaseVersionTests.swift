//
//  StorageDatabaseVersionTests.swift
//  FlowDownUnitTests
//

import Foundation
import SQLite3
@testable import Storage
// Testing has an Attachment of its own
import class Storage.Attachment
import Testing

/// Covers the version of the database, kept in `PRAGMA user_version`, across a shrink of the file
/// and across an open that finds it reset to 0.
@Suite(.serialized)
struct StorageDatabaseVersionTests {
    static let latestVersion = DBVersion.allCases.last!.rawValue

    // MARK: - Shrink

    @Test
    func shrink_keepsTheVersionAndTheDatabaseOpensAgainWithItsRows() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "StorageDatabaseVersionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixture: Fixture
        do {
            let storage = try Storage.makeForTesting(databaseDir: directory)
            fixture = makeFixture(in: storage, removing: true)
            await storage.clearDeletedRecords().value

            var policy = Storage.ShrinkPolicy()
            policy.minimumReclaimableBytes = 64 * 1024
            policy.minimumReclaimableFraction = 0
            let result = storage.shrinkIfWorthwhile(policy: policy, defaults: defaults)
            guard case .shrunk = result else {
                Issue.record("the shrink did not run: \(result)")
                return
            }
        }

        let version = try userVersion(ofCopyOf: directory)
        print("[StorageDatabaseVersionTests] user_version after the shrink: \(version)")
        #expect(version == Self.latestVersion, "user_version after the shrink is \(version)")

        let reopened: Storage
        do {
            reopened = try Storage.makeForTesting(name: "Reopened", databaseDir: directory)
        } catch {
            print("[StorageDatabaseVersionTests] reopening after the shrink threw: \(error)")
            Issue.record("reopening after the shrink threw: \(error)")
            return
        }
        expectFixture(fixture, in: reopened)
        #expect(try userVersion(ofCopyOf: directory) == Self.latestVersion)
    }

    // MARK: - A version read as 0

    /// The open before the fix ran the migrations from version 0 on a database already at the
    /// latest schema. This runs them the same way and compares the schema before and after.
    @Test
    func migrationsFromVersion0_onTheLatestSchema_throwAndLeaveTheSchemaAsItWas() async throws {
        let (directory, fixture) = try await makeLatestDatabaseWithVersion0()
        defer { try? FileManager.default.removeItem(at: directory) }

        let schemaBefore = try schema(ofCopyOf: directory)
        let error = Storage.runMigrationsFromVersion0ForTesting(databaseDir: directory)
        print("[StorageDatabaseVersionTests] migrations from version 0 on the latest schema: \(String(describing: error))")
        #expect(error != nil, "the migrations from version 0 ran through on the latest schema")

        let schemaAfter = try schema(ofCopyOf: directory)
        let added = schemaAfter.subtracting(schemaBefore).sorted()
        let removed = schemaBefore.subtracting(schemaAfter).sorted()
        print("[StorageDatabaseVersionTests] schema added by the failed migration: \(added)")
        print("[StorageDatabaseVersionTests] schema removed by the failed migration: \(removed)")
        #expect(added.isEmpty, "added: \(added)")
        #expect(removed.isEmpty, "removed: \(removed)")
        #expect(try userVersion(ofCopyOf: directory) == 0)

        // what the failed open left behind opens with its rows
        let storage = try Storage.makeForTesting(name: "AfterFailedMigration", databaseDir: directory)
        expectFixture(fixture, in: storage)
        #expect(try storage.readUserVersion() == Self.latestVersion)
    }

    /// A database at the latest schema whose version reads 0, as a shrink before the fix left it,
    /// and as a recovery folder copied back holds it.
    @Test
    func open_latestSchemaWithVersion0_restoresTheVersionAndKeepsTheRows() async throws {
        let (directory, fixture) = try await makeLatestDatabaseWithVersion0()
        defer { try? FileManager.default.removeItem(at: directory) }

        let storage: Storage
        do {
            storage = try Storage.makeForTesting(name: "Version0", databaseDir: directory)
        } catch {
            print("[StorageDatabaseVersionTests] opening the latest schema with version 0 threw: \(error)")
            Issue.record("opening the latest schema with version 0 threw: \(error)")
            return
        }
        expectFixture(fixture, in: storage)
        #expect(try userVersion(ofCopyOf: directory) == Self.latestVersion)
    }

    /// 5.3.0 was at version 7, with the Memory table.
    @Test
    func open_version7SchemaWithVersion0_migratesToTheLatestAndKeepsTheRows() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let conversation = try Storage.makeShrunkVersion7DatabaseForTesting(databaseDir: directory, title: "Version 7")

        let storage = try Storage.makeForTesting(name: "Version7", databaseDir: directory)
        #expect(storage.conversationList().map(\.id) == [conversation])
        #expect(storage.listMessages(within: conversation).map(\.document) == ["Version 7 document"])
        #expect(try storage.readUserVersion() == Self.latestVersion)
        #expect(try !storage.databaseSchema().hasTable(Memory.tableName))
    }

    @Test
    func inferredVersion_legacyVersion1Tables_isNil() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Storage.runMigrationsFromVersion0ForTesting(databaseDir: directory, upTo: 1) == nil)
        let schema = try ReadOnlyDatabase(file: directory.appendingPathComponent("database.db")).schema()
        #expect(schema.hasTable(Conversation.tableName))
        #expect(schema.inferredVersion == nil)
    }

    // MARK: - Restoring a recovery folder at launch

    @Test
    func restore_emptyDatabaseAndARecoveryFolder_swapsThemAndKeepsTheEmptyOne() async throws {
        let documents = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: documents) }
        let current = try makeCurrentDatabase(in: documents, withUserMessage: false)
        let (recovery, fixture) = try await makeRecoveryFolder(in: documents, secondsAgo: 1)

        let storage = try Storage(name: "Restored", documentsDirectory: documents, baseName: Self.baseName)
        expectFixture(fixture, in: storage)
        #expect(try storage.readUserVersion() == Self.latestVersion)
        #expect(!FileManager.default.fileExists(atPath: recovery.path))

        let replaced = folders(in: documents, named: "+Replaced+")
        #expect(replaced.count == 1)
        if let replaced = replaced.first {
            let database = try ReadOnlyDatabase(file: replaced.appendingPathComponent("database.db"))
            #expect(try database.rows("SELECT objectId FROM Conversation") == [[current]])
        }
    }

    @Test
    func restore_databaseWithAUserMessage_isLeftAloneWithTheRecoveryFolder() async throws {
        let documents = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: documents) }
        let current = try makeCurrentDatabase(in: documents, withUserMessage: true)
        let (recovery, _) = try await makeRecoveryFolder(in: documents, secondsAgo: 1)

        let storage = try Storage(name: "Current", documentsDirectory: documents, baseName: Self.baseName)
        #expect(storage.conversationList().map(\.id) == [current])
        #expect(try ReadOnlyDatabase(file: recovery.appendingPathComponent("database.db")).userVersion() == 0)
        #expect(folders(in: documents, named: "+Replaced+").isEmpty)
    }

    @Test(arguments: ["corrupt", "legacy"])
    func restore_recoveryFolderNotAtTheLatestSchema_isLeftAlone(kind: String) throws {
        let documents = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: documents) }
        let current = try makeCurrentDatabase(in: documents, withUserMessage: false)
        let recovery = documents.appendingPathComponent(
            "\(Self.baseName)+Recovery+\(Date().timeIntervalSince1970 - 1).db", isDirectory: true,
        )
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        let file = recovery.appendingPathComponent("database.db")
        switch kind {
        case "corrupt":
            try Data((0 ..< 64 * 1024).map { _ in UInt8.random(in: .min ... .max) }).write(to: file)
        default:
            // the tables of version 1, with the version a shrink would have left
            #expect(Storage.runMigrationsFromVersion0ForTesting(databaseDir: recovery, upTo: 1) == nil)
            try setUserVersion(0, in: recovery)
        }
        let bytes = try Data(contentsOf: file)

        let storage = try Storage(name: "Current", documentsDirectory: documents, baseName: Self.baseName)
        #expect(storage.conversationList().map(\.id) == [current])
        #expect(try Data(contentsOf: file) == bytes)
        #expect(folders(in: documents, named: "+Replaced+").isEmpty)
    }

    @Test
    func restore_twoRecoveryFolders_restoresTheNewest() async throws {
        let documents = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: documents) }
        _ = try makeCurrentDatabase(in: documents, withUserMessage: false)
        let (older, _) = try await makeRecoveryFolder(in: documents, secondsAgo: 30, title: "Older")
        let (newer, fixture) = try await makeRecoveryFolder(in: documents, secondsAgo: 1, title: "Newer")

        let storage = try Storage(name: "Restored", documentsDirectory: documents, baseName: Self.baseName)
        expectFixture(fixture, in: storage)
        #expect(!FileManager.default.fileExists(atPath: newer.path))
        #expect(FileManager.default.fileExists(atPath: older.appendingPathComponent("database.db").path))
        #expect(folders(in: documents, named: "+Replaced+").count == 1)
    }

    /// A folder moved aside long before the database in use was made, as after a reset, stays.
    @Test
    func restore_recoveryFolderOlderThanTheDatabaseInUse_isLeftAlone() async throws {
        let documents = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: documents) }
        let current = try makeCurrentDatabase(in: documents, withUserMessage: false)
        let (recovery, _) = try await makeRecoveryFolder(in: documents, secondsAgo: 3600)

        let storage = try Storage(name: "Current", documentsDirectory: documents, baseName: Self.baseName)
        #expect(storage.conversationList().map(\.id) == [current])
        #expect(FileManager.default.fileExists(atPath: recovery.appendingPathComponent("database.db").path))
        #expect(folders(in: documents, named: "+Replaced+").isEmpty)
    }
}

// MARK: - Fixture

extension StorageDatabaseVersionTests {
    struct Fixture {
        static let blobSize = 128 * 1024

        var conversation = ""
        var title = ""
        var message = ""
        var attachment = ""
        var blobs: [Data] = []
    }

    /// A conversation with a message and an attachment. With `removing`, a second message with an
    /// attachment as large is added and removed, so the cleanup frees its pages for a shrink.
    func makeFixture(in storage: Storage, title: String = "Kept", removing: Bool = false) -> Fixture {
        func blobs() -> [Data] {
            (0 ..< 3).map { _ in Data((0 ..< Fixture.blobSize).map { _ in UInt8.random(in: .min ... .max) }) }
        }
        func addMessage(to conversation: String, document: String, blobs: [Data]) -> (String, String) {
            let message = storage.makeMessage(with: conversation) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: document)
            }
            let attachment = storage.attachmentMake(with: message.id) {
                $0.update(\.type, to: "image")
                $0.update(\.name, to: document)
                $0.update(\.data, to: blobs[0])
                $0.update(\.previewImageData, to: blobs[1])
                $0.update(\.imageRepresentation, to: blobs[2])
            }
            return (message.id, attachment.id)
        }

        var fixture = Fixture()
        fixture.title = title
        fixture.conversation = storage.conversationMake { $0.update(\.title, to: title) }.id
        fixture.blobs = blobs()
        (fixture.message, fixture.attachment) = addMessage(
            to: fixture.conversation, document: "\(title) document", blobs: fixture.blobs,
        )
        if removing {
            let (removed, _) = addMessage(to: fixture.conversation, document: "Removed", blobs: blobs())
            storage.delete(messageIdentifier: removed)
        }
        return fixture
    }

    func expectFixture(_ fixture: Fixture, in storage: Storage) {
        #expect(storage.conversationList().map(\.id) == [fixture.conversation])
        #expect(storage.conversationList().map(\.title) == [fixture.title])
        let messages = storage.listMessages(within: fixture.conversation)
        #expect(messages.map(\.id) == [fixture.message])
        #expect(messages.map(\.document) == ["\(fixture.title) document"])
        let attachments = storage.attachment(for: fixture.message)
        #expect(attachments.map(\.id) == [fixture.attachment])
        #expect(attachments.map { [$0.data, $0.previewImageData, $0.imageRepresentation] } == [fixture.blobs])
    }

    /// A database at the latest schema with the fixture, in a directory no `Storage` of this
    /// process opened, with its version set to 0.
    func makeLatestDatabaseWithVersion0(title: String = "Kept") async throws -> (URL, Fixture) {
        let source = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: source) }
        let fixture: Fixture
        do {
            let storage = try Storage.makeForTesting(databaseDir: source)
            fixture = makeFixture(in: storage, title: title)
        }
        let directory = try copy(of: source)
        try setUserVersion(0, in: directory)
        #expect(try userVersion(ofCopyOf: directory) == 0)
        return (directory, fixture)
    }

    static let baseName = "Objects"

    /// The database in use, as a launch after its predecessor was moved aside makes it: a
    /// conversation made at launch, with the welcome from the app, and with `withUserMessage`, a
    /// message from the user. Returns the identifier of the conversation.
    func makeCurrentDatabase(in documents: URL, withUserMessage: Bool) throws -> String {
        let storage = try Storage(name: "Current", documentsDirectory: documents, baseName: Self.baseName)
        defer { storage.closeForTesting() }
        let conversation = storage.conversationMake { $0.update(\.title, to: "Conversation") }
        _ = storage.makeMessage(with: conversation.id) {
            $0.update(\.role, to: .assistant)
            $0.update(\.document, to: "Welcome")
        }
        if withUserMessage {
            _ = storage.makeMessage(with: conversation.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Hello")
            }
        }
        return conversation.id
    }

    /// A database at the latest schema with the fixture and its version reset to 0, moved to a
    /// recovery folder named as if it was moved aside that many seconds ago.
    func makeRecoveryFolder(
        in documents: URL,
        secondsAgo: TimeInterval,
        title: String = "Kept",
    ) async throws -> (URL, Fixture) {
        let (directory, fixture) = try await makeLatestDatabaseWithVersion0(title: title)
        let timestamp = Date().timeIntervalSince1970 - secondsAgo
        let recovery = documents.appendingPathComponent("\(Self.baseName)+Recovery+\(timestamp).db", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: recovery)
        return (recovery, fixture)
    }

    func folders(in documents: URL, named part: String) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []
        return contents.filter { $0.lastPathComponent.contains(part) }
    }

    func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StorageDatabaseVersionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

// MARK: - Reading the database files

extension StorageDatabaseVersionTests {
    struct SQLiteError: Error, CustomStringConvertible {
        let description: String
    }

    /// A copy of the database files, which the tests read and write with the system SQLite.
    func copy(of directory: URL) throws -> URL {
        let destination = try makeDirectory()
        for name in ["database.db", "database.db-wal"] {
            let file = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            try FileManager.default.copyItem(at: file, to: destination.appendingPathComponent(name))
        }
        return destination
    }

    func withSQLite<T>(in directory: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let path = directory.appendingPathComponent("database.db").path
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw SQLiteError(description: "unable to open \(path)")
        }
        defer { sqlite3_close(handle) }
        return try body(handle)
    }

    func rows(_ sql: String, in handle: OpaquePointer) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteError(description: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw SQLiteError(description: String(cString: sqlite3_errmsg(handle))) }
            result.append((0 ..< sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "NULL"
            })
        }
        return result
    }

    func userVersion(ofCopyOf directory: URL) throws -> Int {
        let copy = try copy(of: directory)
        defer { try? FileManager.default.removeItem(at: copy) }
        return try withSQLite(in: copy) { try Int(rows("PRAGMA user_version", in: $0)[0][0]) ?? -1 }
    }

    /// Only for a directory that no `Storage` of this process opened.
    func setUserVersion(_ version: Int, in directory: URL) throws {
        try withSQLite(in: directory) { _ = try rows("PRAGMA user_version = \(version)", in: $0) }
    }

    /// Every table, index and column, one line each.
    func schema(ofCopyOf directory: URL) throws -> Set<String> {
        let copy = try copy(of: directory)
        defer { try? FileManager.default.removeItem(at: copy) }
        return try withSQLite(in: copy) { handle in
            var lines: Set<String> = []
            let objects = try rows("SELECT type, name, tbl_name, sql FROM sqlite_master", in: handle)
            for object in objects {
                lines.insert(object.joined(separator: " | "))
                guard object[0] == "table" else { continue }
                for column in try rows("PRAGMA table_info(\"\(object[1])\")", in: handle) {
                    lines.insert("column \(object[1]).\(column.dropFirst().joined(separator: " "))")
                }
            }
            return lines
        }
    }
}
