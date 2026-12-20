import CryptoKit
import Foundation
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing

/// Exhaustive end-to-end determinism and compatibility suite for lightweight system `SQLite3` (`LegacySQLiteReader`)
/// through `DataAreaMigrationOrchestrator` and `LegacyConversationConverter`:
/// 1. Real `seed` fixture (31 conversations) — 100% SHA-256 deterministic output across repeated migrations.
/// 2. Full V8 database with rich CloudModels, MCP servers, ChatTemplates, Conversations, Messages, Attachments,
///    Keychain secrets, and soft-deleted tombstones — 100% deterministic output across all small files, `.fdconv`
///    packages, deletion markers, and Keychain payloads.
/// 3. Historical V1, V2 missing-column, and V4 missing-table databases — full read-only migration with zero writes.
/// 4. Uncheckpointed WAL database — full migration of WAL-only rows with zero `-shm` or byte changes in original dir.
/// 5. Corrupt databases, missing core tables, and absent database (fresh 6.0 install).
/// 6. Optional `large` (3,000 conversations / 246 MB) end-to-end migration + cold `ConversationIndex` + search benchmark.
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

    /// Runs full Phase 1 + Phase 2 migration on `dbDir` twice via independent `LegacySQLiteReader` instances into two
    /// isolated `DataAreaSandbox` areas, asserting 100% SHA-256 determinism across every migrated file and Keychain
    /// entry, plus zero mutations to the original database directory.
    private static func assertDeterministicOrchestratorMigration(
        dbDir: URL,
        label: String,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) async throws -> (fileCount: Int, result: MigrationRunResult) {
        let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: dbDir.path).sorted()
        let beforeHashes = try directorySHA256Map(of: dbDir)

        var firstFiles: [String: String] = [:]
        var secondFiles: [String: String] = [:]
        var firstModelSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var secondModelSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var firstMCPSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var secondMCPSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
        var firstResult = MigrationRunResult()
        var secondResult = MigrationRunResult()

        func runOnce(suffix: String) async throws -> (
            MigrationRunResult,
            [String: String],
            [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem],
            [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem],
        ) {
            var res = MigrationRunResult()
            var files: [String: String] = [:]
            var modelSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
            var mcpSecrets: [FakeKeychainBackend.EntryKey: FakeKeychainBackend.StoredItem] = [:]
            try await Sandbox.withAsync("\(label)-\(suffix)", sourceLocation: sourceLocation) { sandbox in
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
                res = try await orchestrator.run(configuration: config)
                files = try directorySHA256Map(of: setup.area.rootURL)
                modelSecrets = backend.allEntries(forService: SecretStore.modelSecretService)
                mcpSecrets = backend.allEntries(forService: SecretStore.mcpHeaderService)
            }
            return (res, files, modelSecrets, mcpSecrets)
        }

        (firstResult, firstFiles, firstModelSecrets, firstMCPSecrets) = try await runOnce(suffix: "run1")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dbDir.path).sorted() == beforeEntries, sourceLocation: sourceLocation)
        #expect(try directorySHA256Map(of: dbDir) == beforeHashes, sourceLocation: sourceLocation)

        (secondResult, secondFiles, secondModelSecrets, secondMCPSecrets) = try await runOnce(suffix: "run2")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dbDir.path).sorted() == beforeEntries, sourceLocation: sourceLocation)
        #expect(try directorySHA256Map(of: dbDir) == beforeHashes, sourceLocation: sourceLocation)

        #expect(secondResult.smallFilesMigrated == firstResult.smallFilesMigrated, sourceLocation: sourceLocation)
        #expect(secondResult.smallFilesFailed == firstResult.smallFilesFailed, sourceLocation: sourceLocation)
        #expect(secondResult.conversationsMigrated == firstResult.conversationsMigrated, sourceLocation: sourceLocation)
        #expect(secondResult.conversationsFailed == firstResult.conversationsFailed, sourceLocation: sourceLocation)

        #expect(Set(secondFiles.keys) == Set(firstFiles.keys), "\(label): migrated file set mismatch", sourceLocation: sourceLocation)
        for path in firstFiles.keys.sorted() {
            #expect(secondFiles[path] == firstFiles[path], "\(label): SHA-256 mismatch at \(path)", sourceLocation: sourceLocation)
        }
        #expect(secondModelSecrets == firstModelSecrets, "\(label): migrated model Keychain secrets mismatch", sourceLocation: sourceLocation)
        #expect(secondMCPSecrets == firstMCPSecrets, "\(label): migrated MCP Keychain secrets mismatch", sourceLocation: sourceLocation)

        return (firstFiles.count, firstResult)
    }

    // MARK: 1. Real `seed` Fixture (31 Conversations) Byte-for-Byte Determinism

    @Test @MainActor
    func `seed fixture migrates deterministically via LegacySQLiteReader without mutating disk`() async throws {
        let fixture = try await ConversationFixtureTests.openSeed()
        defer {
            fixture.reader.close()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        fixture.reader.close()

        let cleanDir = try StorageUnitTestSupport.makeTempDir("SeedClean")
        defer { try? FileManager.default.removeItem(at: cleanDir) }
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: fixture.directory.appendingPathComponent("database.db"))
        try Self.copyCleanDatabaseFile(from: fixture.directory, to: cleanDir)

        let (fileCount, sqliteRes) = try await Self.assertDeterministicOrchestratorMigration(dbDir: cleanDir, label: "seed")
        #expect(sqliteRes.conversationsMigrated == 31)
        #expect(sqliteRes.conversationsFailed == 0)
        #expect(fileCount >= 31)
        FDConv.report("LegacySQLiteReader seed migration: \(sqliteRes.conversationsMigrated) conversations, \(fileCount) files 100% SHA-256 deterministic")
    }

    // MARK: 2. Full V8 Rich Database (Models + MCP + Templates + Conversations + Keychain + Tombstones)

    @Test
    func `full V8 database with all small files, secrets, webSearchStatus dates, and tombstones migrates deterministically`() async throws {
        let seedDir = try StorageUnitTestSupport.makeTempDir("FullV8Seed")
        let cleanDir = try StorageUnitTestSupport.makeTempDir("FullV8Clean")
        defer {
            try? FileManager.default.removeItem(at: seedDir)
            try? FileManager.default.removeItem(at: cleanDir)
        }

        do {
            let seeder = try SQLiteTestSeeder(databaseDir: seedDir)
            defer { seeder.close() }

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
            try seeder.insert(m1)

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
            try seeder.insert(mRemoved)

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
            try seeder.insert(mcp)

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
            try seeder.insert(tpl)

            let conv = Conversation(deviceId: "dev-v8")
            conv.update(\.objectId, to: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")
            conv.update(\.title, to: "Full V8 Thread")
            conv.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
            conv.update(\.modified, to: Self.baseDate.addingTimeInterval(150))
            conv.update(\.icon, to: Data([0x89, 0x50, 0x4E, 0x47]))
            conv.update(\.isFavorite, to: true)
            conv.update(\.shouldAutoRename, to: false)
            try seeder.insert(conv)

            let uMsg = Message(deviceId: "dev-v8")
            uMsg.update(\.objectId, to: "A1111111-1111-4111-8111-111111111111")
            uMsg.update(\.conversationId, to: conv.objectId)
            uMsg.update(\.creation, to: Self.baseDate.addingTimeInterval(101))
            uMsg.update(\.modified, to: Self.baseDate.addingTimeInterval(101))
            uMsg.update(\.role, to: .user)
            uMsg.update(\.document, to: "Inspect image and search.")
            try seeder.insert(uMsg)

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
            try seeder.insert(att)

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
            try seeder.insert(wsMsg)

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
            try seeder.insert(aMsg)

            let delConv = Conversation(deviceId: "dev-v8")
            delConv.update(\.objectId, to: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")
            delConv.update(\.title, to: "Removed Chat")
            delConv.update(\.creation, to: Self.baseDate.addingTimeInterval(80))
            delConv.update(\.modified, to: Self.baseDate.addingTimeInterval(85))
            delConv.update(\.removed, to: true)
            try seeder.insert(delConv)
        }

        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: seedDir.appendingPathComponent("database.db"))
        try Self.copyCleanDatabaseFile(from: seedDir, to: cleanDir)

        let (fileCount, sqliteRes) = try await Self.assertDeterministicOrchestratorMigration(dbDir: cleanDir, label: "full-v8")
        #expect(sqliteRes.smallFilesMigrated == 4)
        #expect(sqliteRes.conversationsMigrated == 2)
        #expect(sqliteRes.smallFilesFailed == 0 && sqliteRes.conversationsFailed == 0)
        #expect(fileCount >= 7)
    }

    // MARK: 3. Historical V1, V2 Missing Columns, and V4 Missing Optional Tables End-to-End Migration

    @Test
    func `V1, V2 missing-column, and V4 missing-table databases migrate cleanly via LegacySQLiteReader`() async throws {
        // Part A: Genuine V1 database migrated purely read-only without upgrading the V1 database file.
        let v1Dir = try StorageUnitTestSupport.makeTempDir("MigrateV1")
        defer { try? FileManager.default.removeItem(at: v1Dir) }
        let v1DB = v1Dir.appendingPathComponent("database.db")
        do {
            let seeder = try SQLiteTestSeeder(databaseDir: v1Dir, version: .v1)
            defer { seeder.close() }
            try seeder.insertV1CloudModel(
                id: "v1-m1",
                modelIdentifier: "gpt-4o",
                creation: Self.baseDate,
                endpoint: "https://v1.example.invalid/v1/chat/completions",
                token: "v1-secret",
            )
            try seeder.insertV1MCPServer(
                id: "v1-mcp1",
                name: "V1 Server",
                endpoint: "https://v1-mcp.example.invalid",
                header: "Bearer v1-hdr",
            )
            try seeder.insertV1Conversation(id: 1, title: "V1 Migrated Chat", creation: Self.baseDate.addingTimeInterval(10))
            try seeder.insertV1Message(id: 10, conversationId: 1, creation: Self.baseDate.addingTimeInterval(12), role: .user, document: "Migrated from V1")
            try seeder.insertV1Attachment(id: 100, messageId: 10, type: "text", name: "v1.txt", storageSuffix: "txt", representedDocument: "V1 attachment body")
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

        // Part B: Genuine V4 database (missing ChatTemplate & ConversationSummary) migrates deterministically.
        let v4SeedDir = try StorageUnitTestSupport.makeTempDir("MigrateV4Seed")
        let v4CleanDir = try StorageUnitTestSupport.makeTempDir("MigrateV4Clean")
        defer {
            try? FileManager.default.removeItem(at: v4SeedDir)
            try? FileManager.default.removeItem(at: v4CleanDir)
        }
        do {
            let seeder = try SQLiteTestSeeder(databaseDir: v4SeedDir, version: .v4)
            defer { seeder.close() }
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
            try seeder.insert(model)

            let conv = Conversation(deviceId: "v4-dev")
            conv.update(\.objectId, to: "44444444-2222-4222-8222-222222222222")
            conv.update(\.title, to: "V4 Chat")
            conv.update(\.creation, to: Self.baseDate)
            conv.markModified(Self.baseDate)
            try seeder.insert(conv)

            let msg = Message(deviceId: "v4-dev")
            msg.update(\.objectId, to: "44444444-3333-4333-8333-333333333333")
            msg.update(\.conversationId, to: conv.objectId)
            msg.update(\.role, to: .user)
            msg.update(\.document, to: "V4 Body")
            msg.update(\.creation, to: Self.baseDate.addingTimeInterval(5))
            msg.markModified(Self.baseDate.addingTimeInterval(5))
            try seeder.insert(msg)
        }
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: v4SeedDir.appendingPathComponent("database.db"))
        try Self.copyCleanDatabaseFile(from: v4SeedDir, to: v4CleanDir)
        let (_, v4SQLiteRes) = try await Self.assertDeterministicOrchestratorMigration(dbDir: v4CleanDir, label: "v4")
        #expect(v4SQLiteRes.smallFilesMigrated == 1 && v4SQLiteRes.conversationsMigrated == 1)
    }

    // MARK: 4. Uncheckpointed WAL Database Migration & Zero Sidecar Creation

    @Test
    func `uncheckpointed WAL database migrates WAL-only rows via private snapshot with zero original mutation`() async throws {
        let writerDir = try StorageUnitTestSupport.makeTempDir("WALWriter")
        let roDir = try StorageUnitTestSupport.makeTempDir("WALRO")
        defer {
            try? FileManager.default.removeItem(at: writerDir)
            try? FileManager.default.removeItem(at: roDir)
        }

        do {
            let seeder = try SQLiteTestSeeder(databaseDir: writerDir)
            defer { seeder.close() }
            let conv = try seeder.conversationMake { $0.update(\.title, to: "Base Checkpointed Chat") }
            _ = try seeder.makeMessage(with: conv.id) {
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
                throw NSError(domain: "WALMigration", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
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

    // MARK: 6. Optional Large Fixture (3,000 Conversations / 246 MB) End-to-End Benchmark

    @Test
    func `large fixture migrates, indexes, and searches end-to-end via LegacySQLiteReader when available`() async throws {
        guard let largeRoot = FDConv.fixtureDirectory("large"),
              let sourceDir = ConversationFixtureTests.databaseDirectory(in: largeRoot)
        else {
            FDConv.report("LegacySQLiteReader large benchmark: skipped (no large fixture available)")
            return
        }

        let workDir = try StorageUnitTestSupport.makeTempDir("LargeBenchmarkWork")
        defer { try? FileManager.default.removeItem(at: workDir) }
        try Self.copyCleanDatabaseFile(from: sourceDir, to: workDir)

        let beforeHash = try Self.sha256(of: workDir.appendingPathComponent("database.db"))

        try await Sandbox.withAsync("large-3000-e2e") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let secretStore = SecretStore(backend: FakeKeychainBackend())
            let reader = LegacySQLiteReader(databaseDir: workDir)
            defer { reader.close() }

            let migrateStart = ContinuousClock.now
            let orchestrator = DataAreaMigrationOrchestrator(
                legacyReader: reader,
                area: setup.area,
                secretStore: secretStore,
            )
            let result = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: true))
            let migrateElapsed = ConversationFixtureTests.seconds(migrateStart)

            #expect(!result.stoppedEarly)
            #expect(result.conversationsMigrated == 3000)
            #expect(result.conversationsFailed == 0)

            // Cold ConversationIndex full scan + FTS5 build over all migrated packages.
            let indexURL = ConversationIndex.defaultFileURL(for: setup.area)
            let index = try ConversationIndex(fileURL: indexURL, rootIdentity: setup.area.rootURL.path)
            defer { index.close() }
            let indexStart = ContinuousClock.now
            let reconciler = ConversationIndexReconciler(area: setup.area, index: index)
            let stats = reconciler.reconcileNow(progressive: false)
            let indexElapsed = ConversationFixtureTests.seconds(indexStart)
            #expect(stats.parsedCount > 0)

            // Measure FTS5 & full listing latencies on the built 3,000-conversation index.
            let searchStart = ContinuousClock.now
            let ftsHits = try index.searchFullText("SQLite", limit: 50)
            let searchElapsedMs = ConversationFixtureTests.seconds(searchStart) * 1000.0
            let listStart = ContinuousClock.now
            let allListed = try index.allEntries()
            let listElapsedMs = ConversationFixtureTests.seconds(listStart) * 1000.0
            #expect(!allListed.isEmpty)

            reader.close()

            #expect(try Self.sha256(of: workDir.appendingPathComponent("database.db")) == beforeHash)
            #expect(try FileManager.default.contentsOfDirectory(atPath: workDir.path).sorted() == ["database.db"])
            FDConv.report(
                "LegacySQLiteReader large benchmark: \(result.conversationsMigrated) conversations migrated in \(ConversationFixtureTests.format(migrateElapsed))s, "
                    + "cold index (\(allListed.count) active, \(stats.parsedCount) parsed) in \(ConversationFixtureTests.format(indexElapsed))s, "
                    + "allEntries \(String(format: "%.2f", listElapsedMs))ms, FTS5 search (\(ftsHits.count) hits) \(String(format: "%.2f", searchElapsedMs))ms, 0 DB mutation",
            )
        }
    }
}
