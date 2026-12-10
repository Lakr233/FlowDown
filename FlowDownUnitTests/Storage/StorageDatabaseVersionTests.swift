import Foundation
@testable import Storage
import class Storage.Attachment
import Testing

@Suite(.serialized)
struct StorageDatabaseVersionTests {
    private typealias VersionFixture = (conversation: String, pair: RemovedContentFixture.Pair)
    static let latestVersion = DBVersion.latest.rawValue

    @Test
    func shrink_keepsTheVersionAndTheDatabaseOpensAgainWithItsRows() async throws {
        let env = try RecoveryEnv()
        defer { env.tearDown() }
        let fixture: VersionFixture
        do {
            let storage = try Storage.makeForTesting(databaseDir: env.documents)
            fixture = makeFixture(in: storage, removing: true)
            await storage.clearDeletedRecords().value
            var policy = Storage.ShrinkPolicy()
            policy.minimumReclaimableBytes = 64 * 1024
            policy.minimumReclaimableFraction = 0
            if case .shrunk = storage.shrinkIfWorthwhile(policy: policy, defaults: env.defaults) {} else { Issue.record("the shrink did not run") }
        }
        #expect(try SQLiteProbe.userVersion(ofCopyOf: env.documents) == Self.latestVersion)
        expectFixture(fixture, in: try Storage.makeForTesting(name: "Reopened", databaseDir: env.documents))
        #expect(try SQLiteProbe.userVersion(ofCopyOf: env.documents) == Self.latestVersion)
    }

    @Test(arguments: [true, false])
    func open_latestSchemaWithVersion0_restoresVersionAndKeepsRows(runFailedMigrationFirst: Bool) throws {
        let (dir, fixture) = try makeLatestDatabaseWithVersion0()
        defer { try? FileManager.default.removeItem(at: dir) }
        if runFailedMigrationFirst {
            let before = try SQLiteProbe.schema(ofCopyOf: dir)
            #expect(Storage.runMigrationsFromVersion0ForTesting(databaseDir: dir) != nil)
            let after = try SQLiteProbe.schema(ofCopyOf: dir)
            #expect(try after.subtracting(before).isEmpty && before.subtracting(after).isEmpty && SQLiteProbe.userVersion(ofCopyOf: dir) == 0)
        }
        let storage = try Storage.makeForTesting(name: runFailedMigrationFirst ? "AfterFailedMigration" : "Version0", databaseDir: dir)
        expectFixture(fixture, in: storage)
        #expect(try storage.readUserVersion() == Self.latestVersion && SQLiteProbe.userVersion(ofCopyOf: dir) == Self.latestVersion)
    }

    @Test
    func open_version7SchemaWithVersion0_migratesToTheLatestAndKeepsTheRows() throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageDatabaseVersionTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let conv = try Storage.makeShrunkVersion7DatabaseForTesting(databaseDir: dir, title: "Version 7")
        let storage = try Storage.makeForTesting(name: "Version7", databaseDir: dir)
        #expect(storage.conversationList().map(\.id) == [conv] && storage.listMessages(within: conv).map(\.document) == ["Version 7 document"])
        #expect(try storage.readUserVersion() == Self.latestVersion && !storage.databaseSchema().hasTable(Memory.tableName))
    }

    @Test
    func inferredVersion_legacyVersion1Tables_isNil() throws {
        let dir = try StorageUnitTestSupport.makeTempDir("StorageDatabaseVersionTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(Storage.runMigrationsFromVersion0ForTesting(databaseDir: dir, upTo: 1) == nil)
        let schema = try ReadOnlyDatabase(file: dir.appendingPathComponent("database.db")).schema()
        #expect(schema.hasTable(Conversation.tableName) && schema.inferredVersion == nil)
    }

    @Test
    func recovery_listsTheFoldersNewestFirstWithTheirDateAndSize() throws {
        let env = try RecoveryEnv()
        defer { env.tearDown() }
        try StorageUnitTestSupport.writeFiles([
            "Objects+Recovery+1000.5.db/database.db": Data(count: 100), "Objects+Recovery+1000.5.db/database.db-wal": Data(count: 20),
            "Objects+Recovery+1000.5.db/database.db-shm": Data(count: 7), "Objects+Recovery+1000.5.db/other": Data(count: 1000),
            "Objects+Recovery+3000.db/database.db": Data(count: 50), "Objects+Recovery+2000.db/database.db": Data(count: 10),
            "Objects+Recovery+2000.db/database.db-wal": Data(count: 5), "Objects+Recovery+4000.db/database.db-wal": Data(count: 5),
            "Objects+Recovery+later.db/database.db": Data(count: 5), "Objects+Replaced+5000.db/database.db": Data(count: 5),
            "Other+Recovery+6000.db/database.db": Data(count: 5), "Objects.db/database.db": Data(count: 5),
        ], in: env.documents)
        let candidates = env.recovery.candidates()
        #expect(candidates.map(\.id) == ["Objects+Recovery+3000.db", "Objects+Recovery+2000.db", "Objects+Recovery+1000.5.db"])
        #expect(candidates.map(\.date) == [3000, 2000, 1000.5].map { Date(timeIntervalSince1970: $0) } && candidates.map(\.size) == [50, 15, 127])
    }

    @Test
    func recovery_otherBaseName_listsItsFoldersAndThoseNamedAsBefore() throws {
        let env = try RecoveryEnv()
        defer { env.tearDown() }
        try StorageUnitTestSupport.writeFiles([
            "Objects+Debug+Recovery+2000.db/database.db": Data(count: 10),
            "Objects+Recovery+1000.db/database.db": Data(count: 10),
            "Other+Recovery+3000.db/database.db": Data(count: 10),
        ], in: env.documents)
        let debug = DatabaseRecovery(documentsDirectory: env.documents, baseName: "Objects+Debug", defaults: .standard)
        #expect(debug.candidates().map(\.id) == ["Objects+Debug+Recovery+2000.db", "Objects+Recovery+1000.db"] && env.recovery.candidates().map(\.id) == ["Objects+Recovery+1000.db"])
    }

    @Test(arguments: ["corrupt", "legacy", "newer"])
    func recovery_probe_rejectsADatabaseItCannotRecoverAndChangesNothing(kind: String) throws {
        let env = try RecoveryEnv()
        defer { env.tearDown() }
        let current = try env.makeCurrentDatabase()
        let dir: URL
        if kind == "newer" {
            dir = try makeRecoveryFolder(in: env.documents).0
            try SQLiteProbe.setUserVersion(Self.latestVersion + 1, in: dir)
        } else {
            dir = env.documents.appendingPathComponent("Objects+Recovery+\(Date().timeIntervalSince1970).db")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if kind == "corrupt" {
                try StorageUnitTestSupport.randomBytes(64 * 1024).write(to: dir.appendingPathComponent("database.db"))
            } else {
                #expect(Storage.runMigrationsFromVersion0ForTesting(databaseDir: dir, upTo: 1) == nil)
                try SQLiteProbe.setUserVersion(0, in: dir)
            }
        }
        let before = try SQLiteProbe.databaseFiles(in: dir)
        #expect(throws: DatabaseRecovery.ProbeError.self) { try env.recovery.probe(#require(env.recovery.candidates().first)) }
        #expect(try SQLiteProbe.databaseFiles(in: dir) == before && env.recovery.scheduledName == nil)
        #expect(try env.openCurrent().conversationList().map(\.id) == [current] && SQLiteProbe.databaseFiles(in: dir) == before && env.folders(named: "+Replaced+").isEmpty)
    }

    @Test
    func recovery_validFolder_passesTheProbeAndIsSwappedInAtTheNextOpen() throws {
        let env = try RecoveryEnv()
        defer { env.tearDown() }
        let current = try env.makeCurrentDatabase()
        let (recoveryDir, fixture) = try makeRecoveryFolder(in: env.documents)
        let candidate = try #require(env.recovery.candidates().first)
        #expect(try env.recovery.probe(candidate) == .init(userVersion: 0, schemaVersion: Self.latestVersion, conversations: 1))
        env.recovery.schedule(candidate)
        #expect(env.recovery.scheduledName == recoveryDir.lastPathComponent)

        let storage = try env.openCurrent(name: "Recovered")
        expectFixture(fixture, in: storage)
        #expect(try storage.readUserVersion() == Self.latestVersion && !FileManager.default.fileExists(atPath: recoveryDir.path) && env.recovery.scheduledName == nil && env.recovery.candidates().isEmpty)
        let replaced = env.folders(named: "Objects+Replaced+")
        #expect(replaced.count == 1)
        if let dir = replaced.first { #expect(try ReadOnlyDatabase(file: dir.appendingPathComponent("database.db")).rows("SELECT objectId FROM Conversation") == [[current]]) }
    }

    @Test(arguments: ["unscheduled", "missing", "moveFailed", "corruptedAfterProbe"])
    func recovery_fallbackCases_keepCurrentDatabaseAndNeverReplaceIt(scenario: String) throws {
        let env = try RecoveryEnv()
        defer { env.tearDown() }
        let current = try env.makeCurrentDatabase(withUserMessage: scenario != "unscheduled")
        let dir = scenario == "missing" ? nil : try makeRecoveryFolder(in: env.documents).0
        let expectedFiles = try dir.map { try SQLiteProbe.databaseFiles(in: $0) }
        var damaged: Data?
        switch scenario {
        case "missing": env.defaults.set("Objects+Recovery+1000.db", forKey: DatabaseRecovery.scheduledKey)
        case "moveFailed": try env.recovery.schedule(#require(env.recovery.candidates().first))
        case "corruptedAfterProbe":
            let candidate = try #require(env.recovery.candidates().first)
            try env.recovery.probe(candidate)
            env.recovery.schedule(candidate)
            try? FileManager.default.removeItem(at: dir!.appendingPathComponent("database.db-wal"))
            let bytes = StorageUnitTestSupport.randomBytes(64 * 1024)
            try bytes.write(to: dir!.appendingPathComponent("database.db"))
            damaged = bytes
        default: break
        }
        let fm: FileManager = scenario == "moveFailed" ? RecoveryMoveFailingFileManager() : .default
        #expect(try env.openCurrent(fileManager: fm).conversationList().map(\.id) == [current] && env.folders(named: "+Replaced+").isEmpty && env.recovery.scheduledName == nil)
        if let dir, let damaged {
            #expect(try Data(contentsOf: dir.appendingPathComponent("database.db")) == damaged && env.folders(named: "+Recovery+").map(\.lastPathComponent) == [dir.lastPathComponent])
        } else if let dir, let expectedFiles {
            #expect(try SQLiteProbe.databaseFiles(in: dir) == expectedFiles)
        }
    }

    private struct RecoveryEnv {
        let documents: URL
        let defaults: UserDefaults
        let suite: String
        var recovery: DatabaseRecovery { DatabaseRecovery(documentsDirectory: documents, baseName: "Objects", defaults: defaults) }
        init() throws {
            documents = try StorageUnitTestSupport.makeTempDir("StorageDatabaseVersionTests")
            (defaults, suite) = try StorageUnitTestSupport.makeDefaults("StorageDatabaseVersionTests")
        }
        func tearDown() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: documents)
        }
        func openCurrent(name: String = "Current", fileManager: FileManager = .default) throws -> Storage { try Storage(name: name, documentsDirectory: documents, baseName: "Objects", defaults: defaults, fileManager: fileManager) }
        func makeCurrentDatabase(withUserMessage: Bool = true) throws -> String {
            let storage = try openCurrent()
            defer { storage.closeForTesting() }
            let conv = storage.conversationMake { $0.update(\.title, to: "Conversation") }
            for (role, doc) in withUserMessage ? [(Message.Role.assistant, "Welcome"), (.user, "Hello")] : [(.assistant, "Welcome")] {
                _ = storage.makeMessage(with: conv.id) {
                    $0.update(\.role, to: role)
                    $0.update(\.document, to: doc)
                }
            }
            return conv.id
        }
        func folders(named part: String) -> [URL] { ((try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.contains(part) } }
    }

    private func makeFixture(in storage: Storage, removing: Bool = false) -> VersionFixture {
        let conv = storage.conversationMake { $0.update(\.title, to: "Kept") }.id
        let pair = StorageUnitTestSupport.addBlobMessage(to: conv, title: "Kept", in: storage).0
        if removing { storage.delete(messageIdentifier: StorageUnitTestSupport.addBlobMessage(to: conv, title: "Removed", document: "Removed", in: storage).0.message) }
        return (conv, pair)
    }

    private func expectFixture(_ fixture: VersionFixture, in storage: Storage) {
        let (convs, msgs, atts) = (storage.conversationList(), storage.listMessages(within: fixture.conversation), storage.attachment(for: fixture.pair.message))
        #expect(convs.map(\.id) == [fixture.conversation] && convs.map(\.title) == ["Kept"] && msgs.map(\.id) == [fixture.pair.message] && msgs.map(\.document) == ["Kept document"])
        #expect(atts.map(\.id) == [fixture.pair.attachment] && atts.map { [$0.data, $0.previewImageData, $0.imageRepresentation] } == [fixture.pair.blobs])
    }

    private func makeLatestDatabaseWithVersion0() throws -> (URL, VersionFixture) {
        let source = try StorageUnitTestSupport.makeTempDir("StorageDatabaseVersionTests")
        defer { try? FileManager.default.removeItem(at: source) }
        let fixture = try { makeFixture(in: try Storage.makeForTesting(databaseDir: source)) }()
        let dir = try SQLiteProbe.copyDatabase(of: source)
        try SQLiteProbe.setUserVersion(0, in: dir)
        #expect(try SQLiteProbe.userVersion(ofCopyOf: dir) == 0)
        return (dir, fixture)
    }

    private func makeRecoveryFolder(in documents: URL) throws -> (URL, VersionFixture) {
        let (dir, fixture) = try makeLatestDatabaseWithVersion0()
        let recovery = documents.appendingPathComponent("Objects+Recovery+\(Date().timeIntervalSince1970 - 1).db", isDirectory: true)
        try FileManager.default.moveItem(at: dir, to: recovery)
        return (recovery, fixture)
    }
}

final class RecoveryMoveFailingFileManager: FileManager, @unchecked Sendable {
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if srcURL.lastPathComponent.contains("+Recovery+") { throw CocoaError(.fileWriteNoPermission) }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}
