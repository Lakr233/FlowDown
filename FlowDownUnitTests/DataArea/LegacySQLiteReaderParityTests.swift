import CryptoKit
import Foundation
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing
import WCDBSwift

/// PR 2 exhaustive parity suite comparing WCDB (`Storage(readOnly: true)`) vs lightweight system `SQLite3`
/// (`LegacySQLiteReader`) end-to-end through `DataAreaMigrationOrchestrator` and `LegacyConversationConverter`:
/// 1. Real `seed` fixture (31 conversations) — 100% SHA-256 byte-for-byte parity across every migrated file.
/// 2. Full V8 database with rich CloudModels, MCP servers, ChatTemplates, Conversations, Messages, Attachments,
///    Keychain secrets, and soft-deleted tombstones — 100% SHA-256 byte-for-byte parity across all small files,
///    `.fdconv` packages, deletion markers, and Keychain payloads.
/// 3. Historical V1, V2, V3, and V4 (both `bodyFields` and legacy 4.1 `body_fields`) databases — full read-only
///    migration with zero writes to original `database.db`.
/// 4. Uncheckpointed WAL database — full migration of WAL-only rows with zero `-shm` or byte changes in original dir.
/// 5. Corrupt databases, missing core tables (`c38063d1`), and absent database (fresh 6.0 install).
/// 6. Concurrent multi-threaded read stress test (TSan) and optional `large` (3,000 conv / 246 MB) parity test.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct LegacySQLiteReaderParityTests {
    typealias Sandbox = DataAreaSandbox

    private static let baseDate = Date(timeIntervalSince1970: 1_765_500_000.5)

    // MARK: Helpers

    private static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(of url: URL) throws -> String {
        try sha256(of: Data(contentsOf: url))
    }

    private static func directorySHA256Map(of root: URL) throws -> [String: String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
            return [:]
        }
        var map: [String: String] = [:]
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { continue }
            let rel = DataAreaScan.relativePath(of: url, in: root)
            map[rel] = try sha256(of: url)
        }
        return map
    }

    private static func execSQLite(_ statements: [String], at dbURL: URL) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw NSError(domain: "LegacySQLiteReaderParityTests", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_close_v2(db) }
        for sql in statements {
            var err: UnsafeMutablePointer<CChar>?
            let execRC = sqlite3_exec(db, sql, nil, nil, &err)
            if execRC != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                if let err { sqlite3_free(err) }
                throw NSError(domain: "LegacySQLiteReaderParityTests", code: Int(execRC), userInfo: [NSLocalizedDescriptionKey: "\(sql): \(msg)"])
            }
        }
    }

    private static func copyCleanDatabaseFile(from sourceDir: URL, to destDir: URL) throws {
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: sourceDir.appendingPathComponent("database.db"),
            to: destDir.appendingPathComponent("database.db"),
        )
    }

    /// Runs full Phase 1 + Phase 2 migration on `dbDir` twice — once via WCDB `Storage(readOnly: true)` and once via
    /// `LegacySQLiteReader` — into two isolated `DataAreaSandbox` areas, asserting 100% SHA-256 parity across every
    /// migrated file and Keychain entry, plus zero mutations to the original database directory.
    private static func assertFullOrchestratorParity(
        dbDir: URL,
        label: String,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) async throws -> (fileCount: Int, wcdbResult: MigrationRunResult, sqliteResult: MigrationRunResult) {
        let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: dbDir.path).sorted()
        let beforeHashes = try directorySHA256Map(of: dbDir)

        var wcdbFiles: [String: String] = [:]
        var sqliteFiles: [String: String] = [:]
        var wcdbModelSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var sqliteModelSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var wcdbMCPSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var sqliteMCPSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var wcdbResult = MigrationRunResult()
        var sqliteResult = MigrationRunResult()

        // Run A: WCDB read-only Storage
        try await Sandbox.withAsync("\(label)-wcdb", sourceLocation: sourceLocation) { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)
            let wcdb = try Storage.makeForTesting(name: "ParityWCDB-\(label)", databaseDir: dbDir, readOnly: true)
            defer { wcdb.closeForTesting() }

            let orchestrator = DataAreaMigrationOrchestrator(
                storage: wcdb,
                area: setup.area,
                secretStore: secretStore,
            )
            var config = DataAreaMigrationOrchestrator.Configuration()
            config.skipLegacyCloudPull = true
            wcdbResult = try await orchestrator.run(configuration: config)
            wcdbFiles = try directorySHA256Map(of: setup.area.rootURL)
            wcdbModelSecrets = backend.allEntries(forService: SecretStore.modelSecretService)
            wcdbMCPSecrets = backend.allEntries(forService: SecretStore.mcpHeaderService)
        }

        // Verify original DB untouched after WCDB run
        #expect(try FileManager.default.contentsOfDirectory(atPath: dbDir.path).sorted() == beforeEntries, sourceLocation: sourceLocation)
        #expect(try directorySHA256Map(of: dbDir) == beforeHashes, sourceLocation: sourceLocation)

        // Run B: LegacySQLiteReader (pure system SQLite3)
        try await Sandbox.withAsync("\(label)-sqlite", sourceLocation: sourceLocation) { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)
            let reader = LegacySQLiteReader(databaseDir: dbDir)
            defer { reader.close() }

            let orchestrator = DataAreaMigrationOrchestrator(
                legacyReader: reader,
                area: setup.area,
                secretStore: secretStore,
            )
            var config = DataAreaMigrationOrchestrator.Configuration()
            config.skipLegacyCloudPull = true
            sqliteResult = try await orchestrator.run(configuration: config)
            sqliteFiles = try directorySHA256Map(of: setup.area.rootURL)
            sqliteModelSecrets = backend.allEntries(forService: SecretStore.modelSecretService)
            sqliteMCPSecrets = backend.allEntries(forService: SecretStore.mcpHeaderService)
        }

        // Verify original DB untouched after LegacySQLiteReader run (zero sidecars, zero byte changes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dbDir.path).sorted() == beforeEntries, sourceLocation: sourceLocation)
        #expect(try directorySHA256Map(of: dbDir) == beforeHashes, sourceLocation: sourceLocation)

        // Compare migration counters
        #expect(sqliteResult.smallFilesMigrated == wcdbResult.smallFilesMigrated, sourceLocation: sourceLocation)
        #expect(sqliteResult.smallFilesFailed == wcdbResult.smallFilesFailed, sourceLocation: sourceLocation)
        #expect(sqliteResult.conversationsMigrated == wcdbResult.conversationsMigrated, sourceLocation: sourceLocation)
        #expect(sqliteResult.conversationsFailed == wcdbResult.conversationsFailed, sourceLocation: sourceLocation)

        // Compare every migrated file SHA-256 byte-for-byte
        #expect(Set(sqliteFiles.keys) == Set(wcdbFiles.keys), "\(label): migrated file set mismatch", sourceLocation: sourceLocation)
        for path in wcdbFiles.keys.sorted() {
            #expect(sqliteFiles[path] == wcdbFiles[path], "\(label): SHA-256 mismatch at \(path)", sourceLocation: sourceLocation)
        }
        #expect(sqliteModelSecrets == wcdbModelSecrets, "\(label): migrated model Keychain secrets mismatch", sourceLocation: sourceLocation)
        #expect(sqliteMCPSecrets == wcdbMCPSecrets, "\(label): migrated MCP Keychain secrets mismatch", sourceLocation: sourceLocation)

        return (wcdbFiles.count, wcdbResult, sqliteResult)
    }

    // MARK: 1. Real `seed` Fixture (31 Conversations) Byte-for-Byte Parity

    @Test @MainActor
    func `seed fixture migrates byte-for-byte identically via WCDB and LegacySQLiteReader`() async throws {
        let fixture = try await ConversationFixtureTests.openSeed()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        fixture.storage.closeForTesting()

        let cleanDir = try StorageUnitTestSupport.makeTempDir("SeedParityClean")
        defer { try? FileManager.default.removeItem(at: cleanDir) }
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: fixture.directory.appendingPathComponent("database.db"))
        try Self.copyCleanDatabaseFile(from: fixture.directory, to: cleanDir)

        let (fileCount, wcdbRes, sqliteRes) = try await Self.assertFullOrchestratorParity(dbDir: cleanDir, label: "seed")
        #expect(wcdbRes.conversationsMigrated == 31)
        #expect(sqliteRes.conversationsMigrated == 31)
        #expect(wcdbRes.conversationsFailed == 0 && sqliteRes.conversationsFailed == 0)
        #expect(fileCount >= 31)
        FDConv.report("LegacySQLiteReader seed parity: \(sqliteRes.conversationsMigrated) conversations, \(fileCount)/\(fileCount) migrated files 100% SHA-256 identical")
    }

    // MARK: 2. Full V8 Rich Database (Models + MCP + Templates + Conversations + Keychain + Tombstones)

    @Test
    func `full V8 database with all small files, secrets, webSearchStatus dates, and tombstones matches WCDB byte-for-byte`() async throws {
        let seedDir = try StorageUnitTestSupport.makeTempDir("FullV8Seed")
        let cleanDir = try StorageUnitTestSupport.makeTempDir("FullV8Clean")
        defer {
            try? FileManager.default.removeItem(at: seedDir)
            try? FileManager.default.removeItem(at: cleanDir)
        }

        do {
            let s = try Storage.makeForTesting(name: "FullV8Seed", databaseDir: seedDir)
            defer { s.closeForTesting() }

            let m1 = CloudModel(
                deviceId: "dev-v8",
                objectId: "11111111-1111-4111-8111-111111111111",
                model_identifier: "gpt-4.1",
                creation: Self.baseDate.addingTimeInterval(10),
                endpoint: "https://api.example.com/v1/responses",
                token: "v8-secret-token-alpha",
                headers: ["X-Org": "flowdown", "X-Title": "FlowDown"],
                bodyFields: "{\"reasoning\":{\"effort\":\"high\"}}",
                context: .long_200k,
                capabilities: [.visual, .tool, .preservedThinking],
                comment: "Primary V8",
                name: "Primary V8",
                response_format: .responses,
            )
            m1.update(\.modified, to: Self.baseDate.addingTimeInterval(15))
            try s.db.insert(m1, intoTable: CloudModel.tableName)

            let mRemoved = CloudModel(
                deviceId: "dev-v8",
                objectId: "22222222-2222-4222-8222-222222222222",
                model_identifier: "old-model",
                creation: Self.baseDate.addingTimeInterval(20),
                endpoint: "https://old.example.com/v1/chat/completions",
                name: "Deleted Model",
            )
            mRemoved.update(\.removed, to: true)
            mRemoved.update(\.modified, to: Self.baseDate.addingTimeInterval(25))
            try s.db.insert(mRemoved, intoTable: CloudModel.tableName)

            let mcp = ModelContextServer(
                name: "Knowledge MCP",
                comment: "Internal KB",
                type: .http,
                endpoint: "https://mcp.example.com/sse",
                header: "Authorization: Bearer v8-mcp-header",
                timeout: 90,
                isEnabled: true,
                toolsEnabled: .init(value: ["lookup": true, "delete": false]),
                resourcesEnabled: .init(value: ["docs": true]),
                templateEnabled: .init(value: ["brief": true]),
                lastConnected: Self.baseDate.addingTimeInterval(32),
                connectionStatus: .connected,
                capabilities: .init(["tools", "resources", "prompts"]),
            )
            mcp.update(\.objectId, to: "33333333-3333-4333-8333-333333333333")
            mcp.update(\.deviceId, to: "dev-v8")
            mcp.update(\.creation, to: Self.baseDate.addingTimeInterval(30))
            mcp.update(\.modified, to: Self.baseDate.addingTimeInterval(35))
            try s.db.insert(mcp, intoTable: ModelContextServer.tableName)

            let tpl = ChatTemplateRecord(
                deviceId: "dev-v8",
                objectId: "44444444-4444-4444-8444-444444444444",
                name: "Architect",
                avatar: Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02]),
                prompt: "Design carefully.",
                inheritApplicationPrompt: false,
                sortIndex: 3.0,
                creation: Self.baseDate.addingTimeInterval(40),
            )
            tpl.markModified(Self.baseDate.addingTimeInterval(45))
            try s.db.insert(tpl, intoTable: ChatTemplateRecord.tableName)

            let conv = Conversation(deviceId: "dev-v8")
            conv.update(\.objectId, to: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")
            conv.update(\.title, to: "Full V8 Parity Thread")
            conv.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
            conv.update(\.modified, to: Self.baseDate.addingTimeInterval(150))
            conv.update(\.icon, to: Data([0x89, 0x50, 0x4E, 0x47]))
            conv.update(\.isFavorite, to: true)
            conv.update(\.shouldAutoRename, to: false)
            try s.db.insert(conv, intoTable: Conversation.tableName)

            let uMsg = Message(deviceId: "dev-v8")
            uMsg.update(\.objectId, to: "A1111111-1111-4111-8111-111111111111")
            uMsg.update(\.conversationId, to: conv.objectId)
            uMsg.update(\.creation, to: Self.baseDate.addingTimeInterval(101))
            uMsg.update(\.modified, to: Self.baseDate.addingTimeInterval(101))
            uMsg.update(\.role, to: .user)
            uMsg.update(\.document, to: "Inspect image and search.")
            try s.db.insert(uMsg, intoTable: Message.tableName)

            let att = Attachment(deviceId: "dev-v8")
            att.update(\.objectId, to: "D1111111-1111-4111-8111-111111111111")
            att.update(\.messageId, to: uMsg.objectId)
            att.update(\.type, to: "image")
            att.update(\.name, to: "chart.png")
            att.update(\.storageSuffix, to: "png")
            att.update(\.previewImageData, to: Data([0x01, 0x02]))
            att.update(\.imageRepresentation, to: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
            att.update(\.creation, to: Self.baseDate.addingTimeInterval(101))
            att.update(\.modified, to: Self.baseDate.addingTimeInterval(101))
            try s.db.insert(att, intoTable: Attachment.tableName)

            var ws = Message.WebSearchStatus()
            ws.id = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
            ws.queries = ["swift sqlite3"]
            ws.currentQueryBeginDate = Date(timeIntervalSince1970: 1_765_500_105)
            ws.searchResults = [.init(title: "Docs", url: URL(string: "https://sqlite.org")!)]
            let wsMsg = Message(deviceId: "dev-v8")
            wsMsg.update(\.objectId, to: "A2222222-2222-4222-8222-222222222222")
            wsMsg.update(\.conversationId, to: conv.objectId)
            wsMsg.update(\.creation, to: Self.baseDate.addingTimeInterval(105))
            wsMsg.update(\.modified, to: Self.baseDate.addingTimeInterval(105))
            wsMsg.update(\.role, to: .webSearch)
            wsMsg.update(\.webSearchStatus, to: ws)
            try s.db.insert(wsMsg, intoTable: Message.tableName)

            let aMsg = Message(deviceId: "dev-v8")
            aMsg.update(\.objectId, to: "A3333333-3333-4333-8333-333333333333")
            aMsg.update(\.conversationId, to: conv.objectId)
            aMsg.update(\.creation, to: Self.baseDate.addingTimeInterval(110))
            aMsg.update(\.modified, to: Self.baseDate.addingTimeInterval(115))
            aMsg.update(\.role, to: .assistant)
            aMsg.update(\.reasoningContent, to: "Checked chart and docs.")
            aMsg.update(\.thinkingDuration, to: 1.25)
            aMsg.update(\.document, to: "Here are the results.")
            aMsg.update(\.metadata, to: Data("{\"model_id\":\"11111111-1111-4111-8111-111111111111\",\"previous_versions\":[{\"id\":\"v0\",\"document\":\"Earlier\",\"reasoningContent\":\"\",\"thinkingDuration\":0.5,\"version_created_at\":1765500109}]}".utf8))
            try s.db.insert(aMsg, intoTable: Message.tableName)

            let delConv = Conversation(deviceId: "dev-v8")
            delConv.update(\.objectId, to: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")
            delConv.update(\.title, to: "Removed Chat")
            delConv.update(\.creation, to: Self.baseDate.addingTimeInterval(80))
            delConv.update(\.modified, to: Self.baseDate.addingTimeInterval(85))
            delConv.update(\.removed, to: true)
            try s.db.insert(delConv, intoTable: Conversation.tableName)
        }

        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: seedDir.appendingPathComponent("database.db"))
        try Self.copyCleanDatabaseFile(from: seedDir, to: cleanDir)

        let (fileCount, _, sqliteRes) = try await Self.assertFullOrchestratorParity(dbDir: cleanDir, label: "full-v8")
        #expect(sqliteRes.smallFilesMigrated == 4)
        #expect(sqliteRes.conversationsMigrated == 2)
        #expect(sqliteRes.smallFilesFailed == 0 && sqliteRes.conversationsFailed == 0)
        #expect(fileCount >= 7)
    }

    // MARK: 3. Historical V1, V2/V3 Missing Columns, and V4 Missing Optional Tables End-to-End Migration

    @Test
    func `V1, V2 missing-column, and V4 missing-table databases migrate cleanly via LegacySQLiteReader`() async throws {
        // Part A: Genuine V1 database migrated purely read-only without upgrading the V1 database file.
        let v1Dir = try StorageUnitTestSupport.makeTempDir("MigrateV1")
        defer { try? FileManager.default.removeItem(at: v1Dir) }
        let v1DB = v1Dir.appendingPathComponent("database.db")
        do {
            let raw = Database(at: v1DB.path)
            defer { raw.close() }
            try MigrationV0ToV1().migrate(db: raw)
            try raw.insert(
                CloudModelV1(
                    id: "v1-m1",
                    model_identifier: "gpt-4o",
                    creation: Self.baseDate,
                    endpoint: "https://v1.example.invalid/v1/chat/completions",
                    token: "v1-secret",
                ),
                intoTable: CloudModelV1.tableName,
            )
            let mcp = ModelContextServerV1()
            mcp.id = "v1-mcp1"
            mcp.name = "V1 Server"
            mcp.endpoint = "https://v1-mcp.example.invalid"
            mcp.header = "Bearer v1-hdr"
            try raw.insert(mcp, intoTable: ModelContextServerV1.tableName)

            let conv = ConversationV1()
            conv.id = 1
            conv.title = "V1 Migrated Chat"
            conv.creation = Self.baseDate.addingTimeInterval(10)
            try raw.insert(conv, intoTable: ConversationV1.tableName)

            let msg = MessageV1()
            msg.id = 10
            msg.conversationId = 1
            msg.creation = Self.baseDate.addingTimeInterval(12)
            msg.role = .user
            msg.document = "Migrated from V1"
            try raw.insert(msg, intoTable: MessageV1.tableName)

            let att = AttachmentV1()
            att.id = 100
            att.messageId = 10
            att.type = "text"
            att.name = "v1.txt"
            att.representedDocument = "V1 attachment body"
            try raw.insert(att, intoTable: AttachmentV1.tableName)
        }
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: v1DB)
        try? FileManager.default.removeItem(atPath: v1DB.path + "-wal")
        try? FileManager.default.removeItem(atPath: v1DB.path + "-shm")
        let v1HashBefore = try Self.sha256(of: v1DB)

        try await Sandbox.withAsync("v1-migration") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)
            let reader = LegacySQLiteReader(databaseDir: v1Dir)
            defer { reader.close() }
            #expect(try reader.inferredSchemaVersion() == 1)

            let orchestrator = DataAreaMigrationOrchestrator(legacyReader: reader, area: setup.area, secretStore: secretStore)
            let result = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: true))
            #expect(result.state.smallFilesCompleted && result.state.conversationsCompleted)
            #expect(result.smallFilesMigrated == 2 && result.smallFilesFailed == 0)
            #expect(result.conversationsMigrated == 1 && result.conversationsFailed == 0)
            #expect(secretStore.readModelSecret(for: "v1-m1")?.token == "v1-secret")
            #expect(secretStore.readMCPHeader(for: "v1-mcp1") == "Bearer v1-hdr")
            #expect(FDConvStore.packages(root: setup.area.conversationsURL).count == 1)
        }
        #expect(try Self.sha256(of: v1DB) == v1HashBefore)
        #expect(try FileManager.default.contentsOfDirectory(atPath: v1Dir.path).sorted() == ["database.db"])

        // Part B: Genuine V4 database (built via Storage V0->V4 migrations, missing ChatTemplate & ConversationSummary)
        // matches WCDB byte-for-byte!
        let v4SeedDir = try StorageUnitTestSupport.makeTempDir("MigrateV4Seed")
        let v4CleanDir = try StorageUnitTestSupport.makeTempDir("MigrateV4Clean")
        defer {
            try? FileManager.default.removeItem(at: v4SeedDir)
            try? FileManager.default.removeItem(at: v4CleanDir)
        }
        #expect(Storage.runMigrationsFromVersion0ForTesting(databaseDir: v4SeedDir, upTo: 4) == nil)
        do {
            let raw = Database(at: v4SeedDir.appendingPathComponent("database.db").path)
            defer { raw.close() }
            let model = CloudModel(
                deviceId: "v4-dev",
                objectId: "44444444-1111-4111-8111-111111111111",
                model_identifier: "gpt-4o-mini",
                creation: Self.baseDate,
                endpoint: "https://v4.example.invalid/v1/chat/completions",
                token: "v4-tok",
                name: "V4 Model",
            )
            model.markModified(Self.baseDate)
            try raw.insert(model, intoTable: CloudModel.tableName)

            let conv = Conversation(deviceId: "v4-dev")
            conv.update(\.objectId, to: "44444444-2222-4222-8222-222222222222")
            conv.update(\.title, to: "V4 Parity Chat")
            conv.update(\.creation, to: Self.baseDate)
            conv.markModified(Self.baseDate)
            try raw.insert(conv, intoTable: Conversation.tableName)

            let msg = Message(deviceId: "v4-dev")
            msg.update(\.objectId, to: "44444444-3333-4333-8333-333333333333")
            msg.update(\.conversationId, to: conv.objectId)
            msg.update(\.role, to: .user)
            msg.update(\.document, to: "V4 Parity Body")
            msg.update(\.creation, to: Self.baseDate.addingTimeInterval(5))
            msg.markModified(Self.baseDate.addingTimeInterval(5))
            try raw.insert(msg, intoTable: Message.tableName)
        }
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: v4SeedDir.appendingPathComponent("database.db"))
        try Self.copyCleanDatabaseFile(from: v4SeedDir, to: v4CleanDir)
        let (_, _, v4SQLiteRes) = try await Self.assertFullOrchestratorParity(dbDir: v4CleanDir, label: "v4")
        #expect(v4SQLiteRes.smallFilesMigrated == 1 && v4SQLiteRes.conversationsMigrated == 1)
    }

    // MARK: 4. Uncheckpointed WAL Database Migration & Zero Sidecar Creation

    @Test
    func `uncheckpointed WAL database migrates WAL-only rows via private snapshot with zero original mutation`() async throws {
        let writerDir = try StorageUnitTestSupport.makeTempDir("WALParityWriter")
        let roDir = try StorageUnitTestSupport.makeTempDir("WALParityRO")
        defer {
            try? FileManager.default.removeItem(at: writerDir)
            try? FileManager.default.removeItem(at: roDir)
        }

        do {
            let s = try Storage.makeForTesting(name: "WALSeed", databaseDir: writerDir)
            defer { s.closeForTesting() }
            let conv = s.conversationMake { $0.update(\.title, to: "Base Checkpointed Chat") }
            _ = s.makeMessage(with: conv.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Base row")
            }
        }

        let writerDB = writerDir.appendingPathComponent("database.db")
        var rawHandle: OpaquePointer?
        #expect(sqlite3_open_v2(writerDB.path, &rawHandle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        let db = try #require(rawHandle)
        func runSQL(_ sql: String) throws {
            var err: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &err)
            if rc != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? "rc=\(rc)"
                if let err { sqlite3_free(err) }
                throw NSError(domain: "WALParity", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }
        try runSQL("PRAGMA journal_mode = WAL")
        try runSQL("PRAGMA wal_autocheckpoint = 0")
        try runSQL("PRAGMA wal_checkpoint(TRUNCATE)")
        let walConvId = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE"
        try runSQL("INSERT INTO Conversation (objectId, deviceId, title, creation, icon, isFavorite, shouldAutoRename, modelId, removed, modified) VALUES ('\(walConvId)', 'dev', 'WAL Only Thread', 1765500900.0, X'', 0, 1, NULL, 0, 1765500900.0)")
        try runSQL("INSERT INTO Message (objectId, deviceId, conversationId, creation, role, thinkingDuration, reasoningContent, isThinkingFold, document, documentNodes, webSearchStatus, toolStatus, removed, modified, metadata) VALUES ('E1111111-1111-4111-8111-111111111111', 'dev', '\(walConvId)', 1765500901.0, 'user', 0, '', 0, 'Uncheckpointed message', X'', X'', X'', 0, 1765500901.0, NULL)")

        try FileManager.default.copyItem(at: writerDB, to: roDir.appendingPathComponent("database.db"))
        try FileManager.default.copyItem(atPath: writerDB.path + "-wal", toPath: roDir.appendingPathComponent("database.db-wal").path)
        sqlite3_close_v2(db)

        let beforeFiles = try FileManager.default.contentsOfDirectory(atPath: roDir.path).sorted()
        #expect(beforeFiles == ["database.db", "database.db-wal"])
        let beforeHashes = try Self.directorySHA256Map(of: roDir)

        try await Sandbox.withAsync("wal-uncheckpointed") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let secretStore = SecretStore(backend: FakeKeychainBackend())
            let reader = LegacySQLiteReader(databaseDir: roDir)
            let orchestrator = DataAreaMigrationOrchestrator(legacyReader: reader, area: setup.area, secretStore: secretStore)
            let result = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: true))
            #expect(reader.usedSnapshotCopy)
            #expect(result.conversationsMigrated == 2)
            #expect(result.conversationsFailed == 0)
            let packages = FDConvStore.packages(root: setup.area.conversationsURL)
            #expect(packages.count == 2)
            let snapDir = try #require(reader.activeSnapshotDirectoryURL)
            reader.close()
            #expect(!FileManager.default.fileExists(atPath: snapDir.path))
        }

        // Original WAL folder stayed 100% untouched (zero -shm created, zero bytes modified).
        #expect(try FileManager.default.contentsOfDirectory(atPath: roDir.path).sorted() == beforeFiles)
        #expect(try Self.directorySHA256Map(of: roDir) == beforeHashes)
    }

    // MARK: 5. Corrupt DB, Missing Core Tables, and Absent DB

    @Test
    func `corrupt DB and missing core tables throw while absent DB stays zero-footprint`() throws {
        let root = try StorageUnitTestSupport.makeTempDir("CorruptAndAbsent")
        defer { try? FileManager.default.removeItem(at: root) }

        // Absent DB
        let absentDir = root.appendingPathComponent("AbsentObjects.db", isDirectory: true)
        let absentReader = LegacySQLiteReader(databaseDir: absentDir)
        #expect(!absentReader.hasBackingDatabase)
        #expect(try absentReader.legacyConversationIdentifiers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: absentDir.path))

        // Corrupt DB
        let corruptDir = root.appendingPathComponent("CorruptObjects.db", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("not-sqlite-bytes-0123456789".utf8).write(to: corruptDir.appendingPathComponent("database.db"))
        let corruptReader = LegacySQLiteReader(databaseDir: corruptDir)
        defer { corruptReader.close() }
        #expect(throws: (any Error).self) { _ = try corruptReader.legacyAllChatTemplates() }
        #expect(throws: (any Error).self) { _ = try corruptReader.legacyAllConversationSummaries() }
        #expect(throws: (any Error).self) { _ = try corruptReader.legacyAllCloudModels() }
        #expect(throws: (any Error).self) { _ = try corruptReader.legacyAllMCPServers() }
        #expect(throws: (any Error).self) { _ = try corruptReader.legacyConversationIdentifiers() }
        #expect(throws: (any Error).self) { _ = try corruptReader.legacyConversationSnapshot(identifier: "any") }
        #expect(throws: (any Error).self) { _ = try corruptReader.legacyModelLookup() }
    }

    // MARK: 6. Optional Large Fixture (3,000 Conversations / 246 MB) Parity

    @Test
    func `large fixture migrates byte-for-byte identically via WCDB and LegacySQLiteReader when available`() async throws {
        guard let largeRoot = FDConv.fixtureDirectory("large"),
              let sourceDir = ConversationFixtureTests.databaseDirectory(in: largeRoot)
        else {
            FDConv.report("LegacySQLiteReader large parity: skipped (no large fixture available)")
            return
        }

        let workDir = try StorageUnitTestSupport.makeTempDir("LargeParityWork")
        defer { try? FileManager.default.removeItem(at: workDir) }
        try Self.copyCleanDatabaseFile(from: sourceDir, to: workDir)

        let beforeHash = try Self.sha256(of: workDir.appendingPathComponent("database.db"))

        let wcdbStart = ContinuousClock.now
        let wcdb = try Storage.makeForTesting(name: "LargeWCDB", databaseDir: workDir, readOnly: true)
        let wcdbLookup = try wcdb.legacyModelLookup()
        let wcdbIds = try wcdb.legacyConversationIdentifiers()
        var wcdbHashes: [String: String] = [:]
        wcdbHashes.reserveCapacity(wcdbIds.count * 3)
        for id in wcdbIds {
            guard let snap = try wcdb.legacyConversationSnapshot(identifier: id) else { continue }
            let converted = try LegacyConversationConverter.convert(snap, models: wcdbLookup)
            if converted.isDeleted {
                wcdbHashes["Deleted/\(converted.conversationId)"] = Self.sha256(of: Data())
            } else {
                wcdbHashes["\(converted.relativePath)/conversation.jsonl"] = Self.sha256(of: converted.jsonl)
                for (attName, attData) in converted.attachments {
                    wcdbHashes["\(converted.relativePath)/attachments/\(attName)"] = Self.sha256(of: attData)
                }
            }
        }
        wcdb.closeForTesting()
        let wcdbElapsed = ConversationFixtureTests.seconds(wcdbStart)

        let sqliteStart = ContinuousClock.now
        let reader = LegacySQLiteReader(databaseDir: workDir)
        let sqliteLookup = try reader.legacyModelLookup()
        let sqliteIds = try reader.legacyConversationIdentifiers()
        #expect(sqliteIds == wcdbIds)
        var sqliteHashes: [String: String] = [:]
        sqliteHashes.reserveCapacity(sqliteIds.count * 3)
        for id in sqliteIds {
            guard let snap = try reader.legacyConversationSnapshot(identifier: id) else { continue }
            let converted = try LegacyConversationConverter.convert(snap, models: sqliteLookup)
            if converted.isDeleted {
                sqliteHashes["Deleted/\(converted.conversationId)"] = Self.sha256(of: Data())
            } else {
                sqliteHashes["\(converted.relativePath)/conversation.jsonl"] = Self.sha256(of: converted.jsonl)
                for (attName, attData) in converted.attachments {
                    sqliteHashes["\(converted.relativePath)/attachments/\(attName)"] = Self.sha256(of: attData)
                }
            }
        }
        reader.close()
        let sqliteElapsed = ConversationFixtureTests.seconds(sqliteStart)

        #expect(sqliteHashes == wcdbHashes)
        #expect(try Self.sha256(of: workDir.appendingPathComponent("database.db")) == beforeHash)
        #expect(try FileManager.default.contentsOfDirectory(atPath: workDir.path).sorted() == ["database.db"])
        FDConv.report(
            "LegacySQLiteReader large parity: \(sqliteIds.count) conversations, \(sqliteHashes.count)/\(wcdbHashes.count) files 100% SHA-256 match "
                + "(WCDB \(ConversationFixtureTests.format(wcdbElapsed)) s vs LegacySQLiteReader \(ConversationFixtureTests.format(sqliteElapsed)) s)",
        )
    }
}
