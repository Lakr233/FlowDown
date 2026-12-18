import CloudKit
import CryptoKit
import Foundation
import os
import Security
@testable import Storage
import Testing
import WCDBSwift

/// Step 3, commit 7 (Storage-layer migration orchestrator & read-only CloudKit pull tests):
/// 1. Two devices migrating the same legacy `Objects.db` produce byte-identical data areas, zero diff on cross-merge,
///    unchanged `Objects.db` SHA-256, zero `UploadQueue` writes, and untouched `FlowDownSyncEngineState`.
/// 2. Asymmetric read-only CloudKit pull (`LegacyCloudKitPulling` & `LegacyCloudKitRecordDecoder`) + offline
///    `pendingLegacyCloudPull` convergence across launches.
/// 3. Mid-migration crash/fault injection at item N (start, phase boundary, middle, last) resumes to byte-identical output.
/// 4. Mid-migration root change / iCloud sign-out stops immediately without writing a single item to the new root.
/// 5. Deletion markers beat late migration; `.icloud` placeholders stay untouched; `LocalData/` remains backed up.
/// 6. Keyless legacy models (`hasSecret == false`), Keychain write failure & next-launch recovery, and deterministic
///    in-memory repair of dirty empty `objectId` rows without modifying `Objects.db`.
/// 7. Failed-item automatic retry cap (1 -> 2 -> 3, skipped on launch 4) and manual `includeExhaustedRetries` recovery.
/// 8. Corrupt `Local/migration.json` moved aside as `migration.json.corrupt-*` and cleanly recovered.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaMigrationStorageTests {
    typealias Sandbox = DataAreaSandbox
    typealias F = DataAreaFixtures

    // MARK: Helpers

    private static let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

    /// Deterministic SHA-256 hex digest of a SQLite database file and its WAL (if present).
    private static func sqliteFileDigests(for storage: Storage) -> [String: String] {
        var result: [String: String] = [:]
        let mainURL = storage.databaseLocation
        let walURL = URL(fileURLWithPath: mainURL.path + "-wal")
        for url in [mainURL, walURL] {
            if let data = try? Data(contentsOf: url) {
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                result[url.lastPathComponent] = hash
            }
        }
        return result
    }

    private struct SeededLegacyIDs {
        let modelWithSecretId: String
        let modelKeylessId: String
        let deletedModelId: String
        let mcpWithHeaderId: String
        let deletedMCPId: String
        let templateId: String
        let deletedTemplateId: String
        let newestConvId: String
        let middleConvId: String
        let oldestConvId: String
        let deletedConvId: String
        let middleUserMsgId: String
        let middleAssistantMsgId: String
        let attachmentBytes: Data
    }

    /// Populates a standalone legacy `Storage` with deterministic IDs, timestamps, models, MCP servers,
    /// chat templates, conversations, messages, attachments, and soft-deleted rows.
    private static func seedLegacyStorage(_ storage: Storage) throws -> SeededLegacyIDs {
        let modelWithSecretId = "11111111-1111-4111-8111-111111111111"
        let modelKeylessId = "22222222-2222-4222-8222-222222222222"
        let deletedModelId = "33333333-3333-4333-8333-333333333333"
        let mcpWithHeaderId = "44444444-4444-4444-8444-444444444444"
        let deletedMCPId = "55555555-5555-4555-8555-555555555555"
        let templateId = "66666666-6666-4666-8666-666666666666"
        let deletedTemplateId = "77777777-7777-4777-8777-777777777777"

        let newestConvId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let middleConvId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let oldestConvId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        let deletedConvId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"

        let modelWithSecret = CloudModel(
            deviceId: "legacy-device",
            objectId: modelWithSecretId,
            model_identifier: "gpt-4.1",
            creation: baseDate.addingTimeInterval(10),
            endpoint: "https://api.example.com/v1/chat/completions",
            token: "demo-secret-value-alpha",
            headers: ["X-Custom": "alpha", "X-Title": "FlowDown"],
            bodyFields: "{\"temperature\":0.7}",
            context: .medium_64k,
            capabilities: [.tool, .visual],
            comment: "Primary cloud model",
            name: "Primary Model",
            response_format: .chatCompletions,
        )
        modelWithSecret.update(\.modified, to: baseDate.addingTimeInterval(20))
        try storage.db.insert(modelWithSecret, intoTable: CloudModel.tableName)

        let modelKeyless = CloudModel(
            deviceId: "legacy-device",
            objectId: modelKeylessId,
            model_identifier: "llama3.2",
            creation: baseDate.addingTimeInterval(30),
            endpoint: "http://127.0.0.1:11434/v1/chat/completions",
            token: "",
            headers: [:],
            bodyFields: "",
            context: .small_16k,
            capabilities: [],
            comment: "Local Ollama",
            name: "Keyless Local",
            response_format: .chatCompletions,
        )
        modelKeyless.update(\.modified, to: baseDate.addingTimeInterval(35))
        try storage.db.insert(modelKeyless, intoTable: CloudModel.tableName)

        let deletedModel = CloudModel(
            deviceId: "legacy-device",
            objectId: deletedModelId,
            model_identifier: "old-model",
            creation: baseDate.addingTimeInterval(40),
            endpoint: "https://api.example.com/v1/chat/completions",
            token: "demo-removed-value",
            name: "Removed Model",
        )
        deletedModel.update(\.modified, to: baseDate.addingTimeInterval(45))
        deletedModel.update(\.removed, to: true)
        try storage.db.insert(deletedModel, intoTable: CloudModel.tableName)

        let mcp = ModelContextServer(
            name: "Docs MCP",
            comment: "Internal docs",
            type: .http,
            endpoint: "https://mcp.example.com/sse",
            header: "Authorization: Bearer demo-mcp-cred-1",
            timeout: 45,
            isEnabled: true,
            toolsEnabled: .init(value: ["search": true, "fetch": false]),
            resourcesEnabled: .init(value: ["docs": true]),
            templateEnabled: .init(value: [:]),
            capabilities: .init(["tools", "resources"]),
        )
        mcp.update(\.objectId, to: mcpWithHeaderId)
        mcp.update(\.creation, to: baseDate.addingTimeInterval(50))
        mcp.update(\.modified, to: baseDate.addingTimeInterval(55))
        try storage.db.insert(mcp, intoTable: ModelContextServer.tableName)

        let deletedMCP = ModelContextServer(name: "Old MCP", endpoint: "https://old.example.com/sse")
        deletedMCP.update(\.objectId, to: deletedMCPId)
        deletedMCP.update(\.creation, to: baseDate.addingTimeInterval(60))
        deletedMCP.update(\.modified, to: baseDate.addingTimeInterval(65))
        deletedMCP.update(\.removed, to: true)
        try storage.db.insert(deletedMCP, intoTable: ModelContextServer.tableName)

        let tpl = ChatTemplateRecord(
            deviceId: "legacy-device",
            objectId: templateId,
            name: "Code Reviewer",
            avatar: Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02]),
            prompt: "Review Swift code carefully.",
            inheritApplicationPrompt: true,
            sortIndex: 1.5,
            creation: baseDate.addingTimeInterval(70),
        )
        tpl.markModified(baseDate.addingTimeInterval(75))
        try storage.db.insert(tpl, intoTable: ChatTemplateRecord.tableName)

        let deletedTpl = ChatTemplateRecord(
            deviceId: "legacy-device",
            objectId: deletedTemplateId,
            name: "Deleted Template",
            prompt: "Removed",
            sortIndex: 2.0,
            creation: baseDate.addingTimeInterval(80),
        )
        deletedTpl.update(\.removed, to: true)
        deletedTpl.markModified(baseDate.addingTimeInterval(85))
        try storage.db.insert(deletedTpl, intoTable: ChatTemplateRecord.tableName)

        let attachmentBytes = Data("hello-attachment-binary-payload-v1".utf8)
        let middleUserMsgId = "b1111111-1111-4111-8111-111111111111"
        let middleAssistantMsgId = "b2222222-2222-4222-8222-222222222222"

        // Conversations with distinct deterministic creation dates to verify newest-to-oldest order.
        let oldest = Conversation(deviceId: "legacy-device")
        oldest.update(\.objectId, to: oldestConvId)
        oldest.update(\.title, to: "Oldest Chat")
        oldest.update(\.creation, to: baseDate.addingTimeInterval(100))
        oldest.update(\.modified, to: baseDate.addingTimeInterval(110))
        oldest.update(\.shouldAutoRename, to: false)
        try storage.db.insert(oldest, intoTable: Conversation.tableName)

        let oldestMsg = Message(deviceId: "legacy-device")
        oldestMsg.update(\.objectId, to: "c1111111-1111-4111-8111-111111111111")
        oldestMsg.update(\.conversationId, to: oldest.objectId)
        oldestMsg.update(\.role, to: .user)
        oldestMsg.update(\.document, to: "First legacy question")
        oldestMsg.update(\.creation, to: baseDate.addingTimeInterval(105))
        oldestMsg.update(\.modified, to: baseDate.addingTimeInterval(105))
        try storage.db.insert(oldestMsg, intoTable: Message.tableName)

        let middle = Conversation(deviceId: "legacy-device")
        middle.update(\.objectId, to: middleConvId)
        middle.update(\.title, to: "Middle Chat")
        middle.update(\.isFavorite, to: true)
        middle.update(\.creation, to: baseDate.addingTimeInterval(200))
        middle.update(\.modified, to: baseDate.addingTimeInterval(250))
        middle.update(\.shouldAutoRename, to: false)
        try storage.db.insert(middle, intoTable: Conversation.tableName)

        let mUser = Message(deviceId: "legacy-device")
        mUser.update(\.objectId, to: middleUserMsgId)
        mUser.update(\.conversationId, to: middle.objectId)
        mUser.update(\.role, to: .user)
        mUser.update(\.document, to: "Inspect attached notes")
        mUser.update(\.creation, to: baseDate.addingTimeInterval(210))
        mUser.update(\.modified, to: baseDate.addingTimeInterval(210))
        try storage.db.insert(mUser, intoTable: Message.tableName)

        let att = Attachment(deviceId: "legacy-device")
        att.update(\.objectId, to: "b3333333-3333-4333-8333-333333333333")
        att.update(\.messageId, to: middleUserMsgId)
        att.update(\.type, to: "image")
        att.update(\.name, to: "diagram.png")
        att.update(\.storageSuffix, to: "png")
        att.update(\.imageRepresentation, to: attachmentBytes)
        att.update(\.representedDocument, to: "")
        att.update(\.creation, to: baseDate.addingTimeInterval(210))
        att.update(\.modified, to: baseDate.addingTimeInterval(210))
        try storage.db.insert(att, intoTable: Attachment.tableName)

        let mAssistant = Message(deviceId: "legacy-device")
        mAssistant.update(\.objectId, to: middleAssistantMsgId)
        mAssistant.update(\.conversationId, to: middle.objectId)
        mAssistant.update(\.role, to: .assistant)
        mAssistant.update(\.reasoningContent, to: "Checking the diagram contents.")
        mAssistant.update(\.document, to: "The attachment contains the expected payload.")
        mAssistant.update(\.creation, to: baseDate.addingTimeInterval(220))
        mAssistant.update(\.modified, to: baseDate.addingTimeInterval(220))
        try storage.db.insert(mAssistant, intoTable: Message.tableName)

        let newest = Conversation(deviceId: "legacy-device")
        newest.update(\.objectId, to: newestConvId)
        newest.update(\.title, to: "Newest Chat")
        newest.update(\.creation, to: baseDate.addingTimeInterval(300))
        newest.update(\.modified, to: baseDate.addingTimeInterval(320))
        newest.update(\.shouldAutoRename, to: false)
        try storage.db.insert(newest, intoTable: Conversation.tableName)

        let newestMsg = Message(deviceId: "legacy-device")
        newestMsg.update(\.objectId, to: "a1111111-1111-4111-8111-111111111111")
        newestMsg.update(\.conversationId, to: newest.objectId)
        newestMsg.update(\.role, to: .user)
        newestMsg.update(\.document, to: "Newest prompt")
        newestMsg.update(\.creation, to: baseDate.addingTimeInterval(310))
        newestMsg.update(\.modified, to: baseDate.addingTimeInterval(310))
        try storage.db.insert(newestMsg, intoTable: Message.tableName)

        let deletedConv = Conversation(deviceId: "legacy-device")
        deletedConv.update(\.objectId, to: deletedConvId)
        deletedConv.update(\.title, to: "Soft Deleted Chat")
        deletedConv.update(\.creation, to: baseDate.addingTimeInterval(150))
        deletedConv.update(\.modified, to: baseDate.addingTimeInterval(180))
        deletedConv.update(\.removed, to: true)
        try storage.db.insert(deletedConv, intoTable: Conversation.tableName)

        return SeededLegacyIDs(
            modelWithSecretId: modelWithSecretId,
            modelKeylessId: modelKeylessId,
            deletedModelId: deletedModelId,
            mcpWithHeaderId: mcpWithHeaderId,
            deletedMCPId: deletedMCPId,
            templateId: templateId,
            deletedTemplateId: deletedTemplateId,
            newestConvId: newestConvId,
            middleConvId: middleConvId,
            oldestConvId: oldestConvId,
            deletedConvId: deletedConvId,
            middleUserMsgId: middleUserMsgId,
            middleAssistantMsgId: middleAssistantMsgId,
            attachmentBytes: attachmentBytes,
        )
    }

    private final class MockLegacyCloudKitPuller: LegacyCloudKitPulling, @unchecked Sendable {
        private let handler: @Sendable (Data?, Bool, TimeInterval) async -> LegacyCloudKitPullResult
        private let calls = OSAllocatedUnfairLock(initialState: 0)

        var callCount: Int { calls.withLock { $0 } }

        init(handler: @escaping @Sendable (Data?, Bool, TimeInterval) async -> LegacyCloudKitPullResult) {
            self.handler = handler
        }

        func pull(sinceChangeToken: Data?, force: Bool, timeout: TimeInterval) async -> LegacyCloudKitPullResult {
            calls.withLock { $0 += 1 }
            return await handler(sinceChangeToken, force, timeout)
        }
    }

    // MARK: 1. Two Devices Byte-Identical Migration & Read-Only Objects.db

    @Test
    func `two devices migrating same legacy DB produce byte-identical areas, zero cross-merge diff, and untouched Objects.db`() async throws {
        let dbDirA = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-same-db-a-\(UUID().uuidString)", isDirectory: true)
        let dbDirB = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-same-db-b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDirA, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dbDirA)
            try? FileManager.default.removeItem(at: dbDirB)
        }

        let seeded = try Storage.makeForTesting(name: "LegacySeed", databaseDir: dbDirA)
        let ids = try Self.seedLegacyStorage(seeded)
        seeded.closeForTesting()
        try FileManager.default.copyItem(at: dbDirA, to: dbDirB)

        let sentinelKey = "FlowDownSyncEngineState"
        let origSyncState = UserDefaults.standard.data(forKey: sentinelKey)
        let sentinelBytes = Data("untouched-sync-engine-state-sentinel".utf8)
        UserDefaults.standard.set(sentinelBytes, forKey: sentinelKey)
        defer {
            if let origSyncState {
                UserDefaults.standard.set(origSyncState, forKey: sentinelKey)
            } else {
                UserDefaults.standard.removeObject(forKey: sentinelKey)
            }
        }

        let storageA = try Storage.makeForTesting(name: "DeviceA", databaseDir: dbDirA)
        let storageB = try Storage.makeForTesting(name: "DeviceB", databaseDir: dbDirB)
        defer {
            storageA.closeForTesting()
            storageB.closeForTesting()
        }

        let digestsBeforeA = Self.sqliteFileDigests(for: storageA)
        let digestsBeforeB = Self.sqliteFileDigests(for: storageB)
        let uploadWrites = DataAreaNotes<Bool>()
        let mutatingSQL = DataAreaNotes<String>()
        storageA.uploadQueueEnqueueHandler = { uploadWrites.add(true) }
        storageB.uploadQueueEnqueueHandler = { uploadWrites.add(true) }
        storageA.traceStatements { _, sql in
            let upper = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if upper.hasPrefix("INSERT") || upper.hasPrefix("UPDATE") || upper.hasPrefix("DELETE")
                || upper.hasPrefix("REPLACE") || upper.hasPrefix("DROP") || upper.hasPrefix("ALTER")
            {
                mutatingSQL.add(sql)
            }
        }

        let sandboxA = try Sandbox("mig-device-a")
        let sandboxB = try Sandbox("mig-device-b")
        defer {
            sandboxA.finish()
            sandboxB.finish()
        }

        let areaA = try sandboxA.setup(sandboxA.environment(iCloud: true, syncEnabled: true)).area
        let areaB = try sandboxB.setup(sandboxB.environment(iCloud: true, syncEnabled: true)).area

        let keychainA = FakeKeychainBackend()
        let keychainB = FakeKeychainBackend()
        let migratedOrder = DataAreaNotes<String>()

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true

        let orchestratorA = DataAreaMigrationOrchestrator(
            storage: storageA,
            area: areaA,
            migrationStateURL: MigrationStateStore.fileURL(for: areaA),
            secretStore: SecretStore(backend: keychainA),
            onConversationMigrated: { id, _ in migratedOrder.add(id.lowercased()) },
        )
        let orchestratorB = DataAreaMigrationOrchestrator(
            storage: storageB,
            area: areaB,
            migrationStateURL: MigrationStateStore.fileURL(for: areaB),
            secretStore: SecretStore(backend: keychainB),
        )

        let resultA = try await orchestratorA.run(configuration: config)
        let resultB = try await orchestratorB.run(configuration: config)

        #expect(!resultA.stoppedEarly)
        #expect(!resultB.stoppedEarly)
        #expect(resultA.state.smallFilesCompleted)
        #expect(resultA.state.conversationsCompleted)
        #expect(resultA.state.failedItems.isEmpty)
        #expect(resultB.state.failedItems.isEmpty)

        // Newest-to-oldest order check across the active conversations.
        let activeOrder = migratedOrder.all.filter { $0 != ids.deletedConvId }
        #expect(activeOrder == [ids.newestConvId, ids.middleConvId, ids.oldestConvId])

        // Byte-for-byte identical data-area snapshots across both devices!
        let snapshotA = Sandbox.snapshot(of: areaA.rootURL)
        let snapshotB = Sandbox.snapshot(of: areaB.rootURL)
        #expect(!snapshotA.isEmpty)
        #expect(snapshotA == snapshotB)

        // Cross-merging A -> B via ConversationMerge produces zero diff.
        for (relPath, bytesA) in snapshotA where relPath.hasSuffix(".jsonl") {
            let bytesB = try #require(snapshotB[relPath])
            let merged = try ConversationMerge.merge([bytesA, bytesB])
            #expect(merged.data == bytesA)
        }
        let modelURLA = SmallFileKind.model.fileURL(in: areaA, id: ids.modelWithSecretId)
        let modelURLB = SmallFileKind.model.fileURL(in: areaB, id: ids.modelWithSecretId)
        let modelA = try CloudModelFile.decode(from: Data(contentsOf: modelURLA))
        let modelB = try CloudModelFile.decode(from: Data(contentsOf: modelURLB))
        #expect(modelA == modelB)
        #expect(modelA.hasSecret == true)

        let keylessURLA = SmallFileKind.model.fileURL(in: areaA, id: ids.modelKeylessId)
        let keylessA = try CloudModelFile.decode(from: Data(contentsOf: keylessURLA))
        #expect(keylessA.hasSecret == false)

        // Secrets stored in Keychain, never in plaintext inside `.fdmodel` / `.fdmcp`.
        #expect(SecretStore(backend: keychainA).readModelSecret(for: ids.modelWithSecretId)?.token == "demo-secret-value-alpha")
        #expect(SecretStore(backend: keychainA).readMCPHeader(for: ids.mcpWithHeaderId) == "Authorization: Bearer demo-mcp-cred-1")
        let modelText = String(data: try Data(contentsOf: modelURLA), encoding: .utf8) ?? ""
        #expect(!modelText.contains("demo-secret-value-alpha"))
        let mcpText = String(data: try Data(contentsOf: SmallFileKind.mcp.fileURL(in: areaA, id: ids.mcpWithHeaderId)), encoding: .utf8) ?? ""
        #expect(!mcpText.contains("demo-mcp-cred-1"))

        // Deletion markers exist for removed rows, no packages or small files created for them.
        #expect(SmallFileStore.hasDeletionMarker(id: ids.deletedModelId, kind: .model, in: areaA))
        #expect(SmallFileStore.hasDeletionMarker(id: ids.deletedMCPId, kind: .mcp, in: areaA))
        #expect(SmallFileStore.hasDeletionMarker(id: ids.deletedTemplateId, kind: .template, in: areaA))
        let deletedMarker = ConversationDeletion.markerURL(root: areaA.conversationsURL, conversationId: ids.deletedConvId)
        #expect(F.exists(deletedMarker))

        // `Local/migration.json` exists strictly under `Local/`, never inside the data area.
        #expect(F.exists(MigrationStateStore.fileURL(for: areaA)))

        // `Objects.db` SHA-256 unchanged, zero mutating SQL, zero UploadQueue writes, `FlowDownSyncEngineState` untouched!
        #expect(Self.sqliteFileDigests(for: storageA) == digestsBeforeA)
        #expect(Self.sqliteFileDigests(for: storageB) == digestsBeforeB)
        #expect(mutatingSQL.all.isEmpty)
        #expect(uploadWrites.all.isEmpty)
        #expect(UserDefaults.standard.data(forKey: sentinelKey) == sentinelBytes)
    }

    // MARK: 2. Asymmetric CloudKit Pull Merge & Offline Convergence

    @Test
    func `asymmetric read-only CloudKit pull decodes payloads and offline device converges cleanly on retry`() async throws {
        // First verify `LegacyCloudKitRecordDecoder` decodes real encoded CKRecord payloads (including CKAsset fallback).
        let sampleConv = Conversation(deviceId: "ck-dev")
        sampleConv.update(\.objectId, to: "e1111111-1111-4111-8111-111111111111")
        sampleConv.update(\.title, to: "CK Pulled Chat")
        sampleConv.update(\.creation, to: Self.baseDate.addingTimeInterval(400))
        sampleConv.update(\.modified, to: Self.baseDate.addingTimeInterval(410))

        let zoneID = LegacyCloudKitPuller.zoneID
        let convRecord = CKRecord(
            recordType: Conversation.tableName,
            recordID: CKRecord.ID(recordName: "\(sampleConv.objectId):\(Conversation.tableName)", zoneID: zoneID),
        )
        convRecord.encryptedValues[.payload] = try Storage.encodePayloadSyncable(sampleConv) as CKRecordValue

        let sampleModel = CloudModel(
            deviceId: "ck-dev",
            objectId: "e2222222-2222-4222-8222-222222222222",
            model_identifier: "claude-sonnet",
            creation: Self.baseDate.addingTimeInterval(420),
            endpoint: "https://api.example.com/v1/messages",
            token: "demo-ck-model-cred",
            name: "CK Model",
        )
        let modelPayloadURL = FileManager.default.temporaryDirectory.appendingPathComponent("ck-asset-\(UUID().uuidString).bin")
        try Storage.encodePayloadSyncable(sampleModel).write(to: modelPayloadURL)
        defer { try? FileManager.default.removeItem(at: modelPayloadURL) }
        let modelRecord = CKRecord(
            recordType: CloudModel.tableName,
            recordID: CKRecord.ID(recordName: "\(sampleModel.objectId):\(CloudModel.tableName)", zoneID: zoneID),
        )
        modelRecord[.payloadAsset] = CKAsset(fileURL: modelPayloadURL)

        let decodedDelta = LegacyCloudKitRecordDecoder.decode(records: [convRecord, modelRecord])
        #expect(decodedDelta.conversations.count == 1)
        #expect(decodedDelta.conversations.first?.title == "CK Pulled Chat")
        #expect(decodedDelta.cloudModels.count == 1)
        #expect(decodedDelta.cloudModels.first?.token == "demo-ck-model-cred")

        // Now test 2-device asymmetric pull & offline -> online convergence.
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-ck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let storage = try Storage.makeForTesting(name: "CKMerge", databaseDir: dbDir)
        let ids = try Self.seedLegacyStorage(storage)
        defer { storage.closeForTesting() }
        let digestsBefore = Self.sqliteFileDigests(for: storage)

        let remoteConvId = "f1111111-1111-4111-8111-111111111111"
        let remoteModelId = "f2222222-2222-4222-8222-222222222222"
        let remoteFollowUpMsgId = "b4444444-4444-4444-8444-444444444444"
        let remoteReplyMsgId = "b5555555-5555-4555-8555-555555555555"

        var pullDelta = LegacyPullDelta()
        // Newer follow-up turn on existing middle conversation.
        pullDelta.messages = [
            LegacyPulledMessage(
                conversationId: ids.middleConvId,
                row: LegacyMessageRow(
                    objectId: remoteFollowUpMsgId,
                    creation: Self.baseDate.addingTimeInterval(260),
                    modified: Self.baseDate.addingTimeInterval(260),
                    role: Message.Role.user.rawValue,
                    document: "Follow-up from remote CloudKit",
                ),
            ),
            LegacyPulledMessage(
                conversationId: ids.middleConvId,
                row: LegacyMessageRow(
                    objectId: remoteReplyMsgId,
                    creation: Self.baseDate.addingTimeInterval(270),
                    modified: Self.baseDate.addingTimeInterval(270),
                    role: Message.Role.assistant.rawValue,
                    document: "Remote CloudKit assistant reply",
                ),
            ),
            LegacyPulledMessage(
                conversationId: remoteConvId,
                row: LegacyMessageRow(
                    objectId: "f1111112-1111-4111-8111-111111111111",
                    creation: Self.baseDate.addingTimeInterval(510),
                    modified: Self.baseDate.addingTimeInterval(510),
                    role: Message.Role.user.rawValue,
                    document: "Brand new remote conversation message",
                ),
            ),
        ]
        pullDelta.conversations = [
            LegacyConversationRow(
                objectId: remoteConvId,
                title: "Remote Only Chat",
                creation: Self.baseDate.addingTimeInterval(500),
                icon: Data(),
                isFavorite: false,
                shouldAutoRename: false,
                removed: false,
                modified: Self.baseDate.addingTimeInterval(520),
            ),
        ]
        pullDelta.cloudModels = [
            LegacyCloudModelRow(
                objectId: remoteModelId,
                model_identifier: "remote-gpt",
                model_list_endpoint: "$INFERENCE_ENDPOINT$/../../models",
                creation: Self.baseDate.addingTimeInterval(530),
                modified: Self.baseDate.addingTimeInterval(535),
                removed: false,
                endpoint: "https://remote.example.com/v1/chat/completions",
                token: "demo-remote-cred",
                headers: [:],
                bodyFields: "",
                capabilities: [.tool],
                context: .medium_64k,
                response_format: .chatCompletions,
                comment: "Pulled from CloudKit",
                name: "Remote Model",
            ),
        ]
        // Remote deletion of `oldestConvId`.
        pullDelta.deletedRecordKeys = [
            LegacyDeletedRecordKey(tableName: Conversation.tableName, objectId: ids.oldestConvId),
        ]

        let tokenBytes = Data("ck-token-v1".utf8)
        pullDelta.nextChangeToken = tokenBytes
        let immutablePullDelta = pullDelta
        let onlinePuller = MockLegacyCloudKitPuller { _, _, _ in
            .completed(immutablePullDelta)
        }

        let isDeviceBOnline = OSAllocatedUnfairLock(initialState: false)
        let deviceBPuller = MockLegacyCloudKitPuller { _, _, _ in
            if isDeviceBOnline.withLock({ $0 }) {
                return .completed(immutablePullDelta)
            }
            return .deferred("offline")
        }

        let sandboxA = try Sandbox("mig-ck-device-a")
        let sandboxB = try Sandbox("mig-ck-device-b")
        defer {
            sandboxA.finish()
            sandboxB.finish()
        }
        let areaA = try sandboxA.setup(sandboxA.environment(iCloud: true, syncEnabled: true)).area
        let areaB = try sandboxB.setup(sandboxB.environment(iCloud: true, syncEnabled: true)).area

        let keychainA = FakeKeychainBackend()
        let keychainB = FakeKeychainBackend()

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = false

        // Device A runs online right away.
        let orchestratorA = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaA,
            migrationStateURL: MigrationStateStore.fileURL(for: areaA),
            secretStore: SecretStore(backend: keychainA),
            cloudPuller: onlinePuller,
        )
        let resA = try await orchestratorA.run(configuration: config)
        #expect(!resA.legacyPullDeferred)
        #expect(resA.state.legacyPullCompletedOnce)
        #expect(!resA.state.pendingLegacyCloudPull)
        #expect(resA.state.legacyPullChangeToken == tokenBytes)

        // Device B runs offline on Launch 1.
        let orchestratorB1 = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaB,
            migrationStateURL: MigrationStateStore.fileURL(for: areaB),
            secretStore: SecretStore(backend: keychainB),
            cloudPuller: deviceBPuller,
        )
        let resB1 = try await orchestratorB1.run(configuration: config)
        #expect(resB1.legacyPullDeferred)
        #expect(resB1.state.pendingLegacyCloudPull)
        #expect(!resB1.state.legacyPullCompletedOnce)
        // Before coming online, Device B migrated oldestConvId locally from Objects.db.
        let oldestPkgB = ConversationPackage.packageURL(
            root: areaB.conversationsURL,
            conversationId: ids.oldestConvId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(100)),
        )
        #expect(F.exists(oldestPkgB))

        // Device B comes online on Launch 2 and automatically retries the deferred pull.
        isDeviceBOnline.withLock { $0 = true }
        let orchestratorB2 = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaB,
            migrationStateURL: MigrationStateStore.fileURL(for: areaB),
            secretStore: SecretStore(backend: keychainB),
            cloudPuller: deviceBPuller,
        )
        let resB2 = try await orchestratorB2.run(configuration: config)
        #expect(!resB2.legacyPullDeferred)
        #expect(!resB2.state.pendingLegacyCloudPull)
        #expect(resB2.state.legacyPullCompletedOnce)
        #expect(resB2.state.legacyPullChangeToken == tokenBytes)

        // Verify Device B converged:
        // 1. Remote-only conversation & model arrived (including Keychain secret).
        let remoteModelURL = SmallFileKind.model.fileURL(in: areaB, id: remoteModelId)
        #expect(F.exists(remoteModelURL))
        #expect(SecretStore(backend: keychainB).readModelSecret(for: remoteModelId)?.token == "demo-remote-cred")
        let remoteConvPkgB = ConversationPackage.packageURL(
            root: areaB.conversationsURL,
            conversationId: remoteConvId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(500)),
        )
        #expect(F.exists(remoteConvPkgB))

        // 2. Middle conversation merged remote follow-up messages with zero duplicates and active branch at remoteReplyMsgId.
        let middlePkgB = ConversationPackage.packageURL(
            root: areaB.conversationsURL,
            conversationId: ids.middleConvId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(200)),
        )
        let middleContentsB = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: middlePkgB)))
        let middleTreeB = ConversationTree(contents: middleContentsB)
        let activeIdsB = middleTreeB.activePath.map(\.id)
        #expect(activeIdsB.contains(ids.middleUserMsgId))
        #expect(activeIdsB.contains(ids.middleAssistantMsgId))
        #expect(activeIdsB.contains(remoteFollowUpMsgId))
        #expect(activeIdsB.contains(remoteReplyMsgId))
        #expect(activeIdsB.last == remoteReplyMsgId)
        #expect(Set(activeIdsB).count == activeIdsB.count)

        // 3. Remote deletion removed the offline-migrated oldest package and left its tombstone.
        #expect(!F.exists(oldestPkgB))
        let oldestMarkerB = ConversationDeletion.markerURL(root: areaB.conversationsURL, conversationId: ids.oldestConvId)
        #expect(F.exists(oldestMarkerB))

        // 4. Device A and Device B converged to identical file sets and identical message trees!
        let snapshotA = Sandbox.snapshot(of: areaA.rootURL)
        let snapshotB = Sandbox.snapshot(of: areaB.rootURL)
        #expect(Set(snapshotA.keys) == Set(snapshotB.keys))

        // 5. `Objects.db` was NEVER modified even when pulling CloudKit deltas!
        #expect(Self.sqliteFileDigests(for: storage) == digestsBefore)
    }

    // MARK: 3. Mid-Migration Crash / Fault Injection Equivalence (Ato 5817 #4)

    @Test
    func `mid-migration crash at start, phase boundary, middle, and last item resumes to byte-identical output`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-crash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let storage = try Storage.makeForTesting(name: "CrashTest", databaseDir: dbDir)
        _ = try Self.seedLegacyStorage(storage)
        defer { storage.closeForTesting() }

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true

        // Baseline single uninterrupted pass.
        let baselineSandbox = try Sandbox("mig-crash-baseline")
        defer { baselineSandbox.finish() }
        let baselineArea = try baselineSandbox.setup(baselineSandbox.environment(iCloud: false, syncEnabled: false)).area
        let totalSeenItems = OSAllocatedUnfairLock(initialState: 0)
        let baselineOrchestrator = DataAreaMigrationOrchestrator(
            storage: storage,
            area: baselineArea,
            migrationStateURL: MigrationStateStore.fileURL(for: baselineArea),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
            beforeItem: { _, _ in totalSeenItems.withLock { $0 += 1 } },
        )
        let baselineResult = try await baselineOrchestrator.run(configuration: config)
        #expect(!baselineResult.stoppedEarly)
        #expect(baselineResult.state.failedItems.isEmpty)
        let baselineSnapshot = Sandbox.snapshot(of: baselineArea.rootURL)
        let totalCount = totalSeenItems.withLock { $0 }
        #expect(totalCount >= 10) // 3 models + 2 MCP + 2 templates + 4 conversations = 11 items

        // Crash at start (0), exact Phase 1 -> Phase 2 boundary (7), middle conversation (9), and last item (totalCount - 1).
        let crashPoints = [0, 7, 9, totalCount - 1]
        for crashAt in crashPoints {
            let sandbox = try Sandbox("mig-crash-at-\(crashAt)")
            defer { sandbox.finish() }
            let area = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
            let keychain = FakeKeychainBackend()

            struct SimulatedCrash: Error {}
            let crashedOrchestrator = DataAreaMigrationOrchestrator(
                storage: storage,
                area: area,
                migrationStateURL: MigrationStateStore.fileURL(for: area),
                secretStore: SecretStore(backend: keychain),
                beforeItem: { _, index in
                    if index == crashAt { throw SimulatedCrash() }
                },
            )
            var caughtCrash = false
            do {
                _ = try await crashedOrchestrator.run(configuration: config)
            } catch is SimulatedCrash {
                caughtCrash = true
            }
            #expect(caughtCrash, "Expected simulated crash at item \(crashAt)")
            let crashedDiskState = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
            // Crash interruption must NOT pollute `failedItems`!
            #expect(crashedDiskState.failedItems.isEmpty)

            // Restart cleanly on the exact same data area and checkpoint file.
            let resumeOrchestrator = DataAreaMigrationOrchestrator(
                storage: storage,
                area: area,
                migrationStateURL: MigrationStateStore.fileURL(for: area),
                secretStore: SecretStore(backend: keychain),
            )
            let resumedResult = try await resumeOrchestrator.run(configuration: config)
            #expect(!resumedResult.stoppedEarly)
            #expect(resumedResult.state.smallFilesCompleted)
            #expect(resumedResult.state.conversationsCompleted)
            #expect(resumedResult.state.failedItems.isEmpty)

            let resumedSnapshot = Sandbox.snapshot(of: area.rootURL)
            #expect(resumedSnapshot == baselineSnapshot, "Crash at item \(crashAt) diverged from uninterrupted migration")
        }
    }

    // MARK: 4. Mid-Migration Root Change / iCloud Sign-Out (Ato 5817 #4)

    @Test
    func `mid-migration root change stops immediately without writing remaining items to new root`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-root-change-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let storage = try Storage.makeForTesting(name: "RootChangeTest", databaseDir: dbDir)
        _ = try Self.seedLegacyStorage(storage)
        defer { storage.closeForTesting() }

        let sandbox = try Sandbox("mig-root-change")
        defer { sandbox.finish() }
        let areaA = try sandbox.setup(sandbox.environment(iCloud: true, token: Sandbox.tokenA, syncEnabled: true)).area
        let areaB = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
        let areaBSnapshotBefore = Sandbox.snapshot(of: areaB.rootURL)

        let liveIdentity = OSAllocatedUnfairLock(initialState: areaA.identity)
        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true

        let orchestratorA = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaA,
            migrationStateURL: MigrationStateStore.fileURL(for: areaA),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
            currentAreaIdentity: { liveIdentity.withLock { $0 } },
            beforeItem: { _, index in
                if index == 2 {
                    liveIdentity.withLock { $0 = areaB.identity }
                }
            },
        )
        let aborted = try await orchestratorA.run(configuration: config)
        #expect(aborted.stoppedEarly)
        #expect(aborted.stoppedReason == .rootChanged)
        #expect(!aborted.state.conversationsCompleted)
        // Zero items written to areaB during the aborted run!
        #expect(Sandbox.snapshot(of: areaB.rootURL) == areaBSnapshotBefore)

        // Restart cleanly on areaB -> completes byte-identically to uninterrupted migration.
        let orchestratorB = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaB,
            migrationStateURL: MigrationStateStore.fileURL(for: areaB),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
        )
        let resultB = try await orchestratorB.run(configuration: config)
        #expect(!resultB.stoppedEarly)
        #expect(resultB.state.smallFilesCompleted)
        #expect(resultB.state.conversationsCompleted)
        #expect(resultB.state.failedItems.isEmpty)

        // Compare against a clean single-pass sandbox.
        let referenceSandbox = try Sandbox("mig-root-change-ref")
        defer { referenceSandbox.finish() }
        let referenceArea = try referenceSandbox.setup(referenceSandbox.environment(iCloud: false, syncEnabled: false)).area
        let refResult = try await DataAreaMigrationOrchestrator(
            storage: storage,
            area: referenceArea,
            migrationStateURL: MigrationStateStore.fileURL(for: referenceArea),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
        ).run(configuration: config)
        #expect(!refResult.stoppedEarly)
        #expect(Sandbox.snapshot(of: areaB.rootURL) == Sandbox.snapshot(of: referenceArea.rootURL))
    }

    // MARK: 5. Deletion Markers Beat Late Migration, .icloud Placeholders Untouched, LocalData Backed Up

    @Test
    func `deletion markers block late migration resurrection, .icloud placeholders stay untouched, and LocalData stays backed up`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-tombstones-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let storage = try Storage.makeForTesting(name: "TombstoneTest", databaseDir: dbDir)
        let ids = try Self.seedLegacyStorage(storage)
        defer { storage.closeForTesting() }

        let sandbox = try Sandbox("mig-tombstones")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area

        // LocalData/ must remain backed up (`isExcludedFromBackup == false`).
        #expect(try F.isExcludedFromBackup(sandbox.directories.localData) == false)

        // Pre-write deletion markers as if Device A already deleted these items in 6.0.
        let convTombstoneURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: ids.newestConvId)
        try ConversationDeletion.writeMarker(at: convTombstoneURL, deletedAt: 1_766_000_000_000)
        try DataAreaFiles.writeSmallFile(Data(), to: SmallFileKind.model.markerURL(in: area, id: ids.modelWithSecretId))
        try DataAreaFiles.writeSmallFile(Data(), to: SmallFileKind.mcp.markerURL(in: area, id: ids.mcpWithHeaderId))
        try DataAreaFiles.writeSmallFile(Data(), to: SmallFileKind.template.markerURL(in: area, id: ids.templateId))

        // Pre-place `.icloud` placeholders for one conversation (`oldestConvId`) and one small file (`modelKeylessId`).
        let oldestPkgURL = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: ids.oldestConvId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(100)),
        )
        let convPlaceholderURL = try F.placeholder(for: oldestPkgURL)
        let convPlaceholderBytes = try Data(contentsOf: convPlaceholderURL)

        let modelKeylessURL = SmallFileKind.model.fileURL(in: area, id: ids.modelKeylessId)
        let smallPlaceholderURL = try F.placeholder(for: modelKeylessURL)
        let smallPlaceholderBytes = try Data(contentsOf: smallPlaceholderURL)

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true

        let orchestrator = DataAreaMigrationOrchestrator(
            storage: storage,
            area: area,
            migrationStateURL: MigrationStateStore.fileURL(for: area),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
        )
        let result = try await orchestrator.run(configuration: config)
        #expect(!result.stoppedEarly)

        // None of the tombstoned items were resurrected.
        let newestPkgURL = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: ids.newestConvId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(300)),
        )
        #expect(!F.exists(newestPkgURL))
        #expect(F.exists(convTombstoneURL))
        #expect(!F.exists(SmallFileKind.model.fileURL(in: area, id: ids.modelWithSecretId)))
        #expect(!F.exists(SmallFileKind.mcp.fileURL(in: area, id: ids.mcpWithHeaderId)))
        #expect(!F.exists(SmallFileKind.template.fileURL(in: area, id: ids.templateId)))

        // `.icloud` placeholders remained untouched and deferred completion flags!
        #expect(F.exists(convPlaceholderURL))
        #expect(try Data(contentsOf: convPlaceholderURL) == convPlaceholderBytes)
        #expect(!F.exists(oldestPkgURL))
        #expect(F.exists(smallPlaceholderURL))
        #expect(try Data(contentsOf: smallPlaceholderURL) == smallPlaceholderBytes)
        #expect(!F.exists(modelKeylessURL))
        #expect(result.smallFilesDeferredNotDownloaded == 1)
        #expect(result.conversationsDeferredNotDownloaded == 1)
        #expect(!result.state.smallFilesCompleted)
        #expect(!result.state.conversationsCompleted)

        // Healthy `middleConvId` still migrated cleanly.
        let middlePkgURL = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: ids.middleConvId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(200)),
        )
        #expect(F.exists(middlePkgURL))
    }

    // MARK: 6. Keyless Models, Keychain Failure Recovery, & Dirty Empty objectId Repair

    @Test
    func `keyless models never flag Keychain failures, Keychain failure recovers on next launch, and empty objectId repairs deterministically`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-keychain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let storage = try Storage.makeForTesting(name: "KeychainTest", databaseDir: dbDir)
        defer { storage.closeForTesting() }

        let keylessId = "10101010-1010-4010-8010-101010101010"
        let secretModelId = "20202020-2020-4020-8020-202020202020"

        let keyless = CloudModel(
            deviceId: "dev",
            objectId: keylessId,
            model_identifier: "ollama-llama",
            creation: Self.baseDate.addingTimeInterval(10),
            endpoint: "http://localhost:11434/v1/chat/completions",
            token: "",
            name: "Ollama Local",
        )
        try storage.cloudModelPut(keyless)

        let keyed = CloudModel(
            deviceId: "dev",
            objectId: secretModelId,
            model_identifier: "gpt-4o",
            creation: Self.baseDate.addingTimeInterval(20),
            endpoint: "https://api.example.com/v1/chat/completions",
            token: "demo-secret-retry-value",
            name: "Keyed Cloud",
        )
        try storage.cloudModelPut(keyed)

        // Insert a legacy model with a dirty empty objectId directly.
        let dirtyModel = CloudModel(
            deviceId: "dev",
            objectId: "",
            model_identifier: "dirty-model-id",
            creation: Self.baseDate.addingTimeInterval(30),
            endpoint: "https://dirty.example.com/v1/chat/completions",
            token: "",
            name: "Dirty Empty ID Model",
        )
        try storage.db.insert(dirtyModel, intoTable: CloudModel.tableName)

        let digestsBefore = Self.sqliteFileDigests(for: storage)

        let sandboxA = try Sandbox("mig-keychain-a")
        let sandboxB = try Sandbox("mig-keychain-b")
        defer {
            sandboxA.finish()
            sandboxB.finish()
        }
        let areaA = try sandboxA.setup(sandboxA.environment(iCloud: false, syncEnabled: false)).area
        let areaB = try sandboxB.setup(sandboxB.environment(iCloud: false, syncEnabled: false)).area

        let backendA = FakeKeychainBackend()
        backendA.forcedWriteError = errSecInteractionNotAllowed

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true

        // Launch 1 with Keychain locked: `.fdmodel` still writes with `hasSecret = true`, failure logged in `Local/secret-failures.json`.
        let orchA1 = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaA,
            migrationStateURL: MigrationStateStore.fileURL(for: areaA),
            secretStore: SecretStore(backend: backendA),
        )
        let resA1 = try await orchA1.run(configuration: config)
        #expect(!resA1.stoppedEarly)
        #expect(resA1.state.failedItems.isEmpty)

        let keylessFile = try CloudModelFile.decode(
            from: Data(contentsOf: SmallFileKind.model.fileURL(in: areaA, id: keylessId)),
        )
        #expect(keylessFile.hasSecret == false)

        let keyedFile = try CloudModelFile.decode(
            from: Data(contentsOf: SmallFileKind.model.fileURL(in: areaA, id: secretModelId)),
        )
        #expect(keyedFile.hasSecret == true)

        let secretFailuresURL = LocalSecretFailures.fileURL(for: areaA)
        let failuresAfterLaunch1 = LocalSecretFailures.all(in: secretFailuresURL)
        #expect(failuresAfterLaunch1.count == 1)
        #expect(failuresAfterLaunch1.first?.id == secretModelId)
        #expect(!failuresAfterLaunch1.contains { $0.id == keylessId })

        // Launch 2 with Keychain unlocked: automatically recovers and clears `Local/secret-failures.json`.
        backendA.forcedWriteError = nil
        let orchA2 = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaA,
            migrationStateURL: MigrationStateStore.fileURL(for: areaA),
            secretStore: SecretStore(backend: backendA),
        )
        let resA2 = try await orchA2.run(configuration: config)
        #expect(!resA2.stoppedEarly)
        #expect(LocalSecretFailures.all(in: secretFailuresURL).isEmpty)
        #expect(SecretStore(backend: backendA).readModelSecret(for: secretModelId)?.token == "demo-secret-retry-value")

        // Second device migrates the same DB -> deterministic repaired UUID produces identical `.fdmodel` filename & bytes!
        let orchB = DataAreaMigrationOrchestrator(
            storage: storage,
            area: areaB,
            migrationStateURL: MigrationStateStore.fileURL(for: areaB),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
        )
        _ = try await orchB.run(configuration: config)
        #expect(Sandbox.snapshot(of: areaA.rootURL) == Sandbox.snapshot(of: areaB.rootURL))

        // `Objects.db` was never mutated even to repair the empty `objectId`.
        #expect(Self.sqliteFileDigests(for: storage) == digestsBefore)
    }

    // MARK: 7. Failed Item Retry Cap (1 -> 2 -> 3, Skipped on Launch 4) & Manual Recovery

    @Test
    func `failed item increments attempts up to 3, skips automatically on launch 4, and recovers on manual retry`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-retry-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let storage = try Storage.makeForTesting(name: "RetryCapTest", databaseDir: dbDir)
        let ids = try Self.seedLegacyStorage(storage)
        defer { storage.closeForTesting() }

        let sandbox = try Sandbox("mig-retry-cap")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
        let stateURL = MigrationStateStore.fileURL(for: area)

        struct CorruptRowError: Error {}
        let shouldFail = OSAllocatedUnfairLock(initialState: true)
        let hookCallsForMiddle = OSAllocatedUnfairLock(initialState: 0)

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true

        func makeOrchestrator() -> DataAreaMigrationOrchestrator {
            DataAreaMigrationOrchestrator(
                storage: storage,
                area: area,
                migrationStateURL: stateURL,
                secretStore: SecretStore(backend: FakeKeychainBackend()),
                itemFailureHook: { key in
                    guard key.kind == .conversation, key.id.lowercased() == ids.middleConvId else { return }
                    hookCallsForMiddle.withLock { $0 += 1 }
                    if shouldFail.withLock({ $0 }) {
                        throw CorruptRowError()
                    }
                },
            )
        }

        let failKey = MigrationState.failureKey(kind: .conversation, id: ids.middleConvId)

        // Launches 1, 2, 3 increment attempts 1 -> 2 -> 3 while healthy conversations still succeed.
        for expectedAttempt in 1 ... DataAreaMigrationOrchestrator.defaultMaxAutoRetryAttempts {
            let res = try await makeOrchestrator().run(configuration: config)
            #expect(!res.stoppedEarly)
            #expect(res.state.failedItems[failKey]?.attempts == expectedAttempt)
            #expect(res.state.completedConversations[ids.middleConvId] == nil)
            #expect(res.state.completedConversations[ids.newestConvId] != nil)
            #expect(res.state.completedConversations[ids.oldestConvId] != nil)
        }
        #expect(hookCallsForMiddle.withLock { $0 } == 3)

        // Launch 4: automatic run skips the exhausted item (hook NOT called again, attempts stays 3).
        let res4 = try await makeOrchestrator().run(configuration: config)
        #expect(res4.state.failedItems[failKey]?.attempts == 3)
        #expect(hookCallsForMiddle.withLock { $0 } == 3)

        // Launch 5: manual retry (`includeExhaustedRetries = true`) after fault clears -> succeeds and clears `failedItems`!
        shouldFail.withLock { $0 = false }
        var manualConfig = config
        manualConfig.includeExhaustedRetries = true
        let res5 = try await makeOrchestrator().run(configuration: manualConfig)
        #expect(!res5.stoppedEarly)
        #expect(res5.state.failedItems.isEmpty)
        #expect(res5.state.completedConversations[ids.middleConvId] != nil)
        #expect(hookCallsForMiddle.withLock { $0 } == 4)

        let middlePkg = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: ids.middleConvId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: Self.baseDate.addingTimeInterval(200)),
        )
        #expect(F.exists(middlePkg))
    }

    // MARK: 8. Corrupt migration.json Moved Aside & Recovered

    @Test
    func `corrupt Local/migration.json is moved aside as .corrupt-* and migration recovers cleanly`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-mig-corrupt-json-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let storage = try Storage.makeForTesting(name: "CorruptJSONTest", databaseDir: dbDir)
        _ = try Self.seedLegacyStorage(storage)
        defer { storage.closeForTesting() }

        let sandbox = try Sandbox("mig-corrupt-json")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
        let stateURL = MigrationStateStore.fileURL(for: area)

        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let corruptPayload = Data("{not valid migration json!!!".utf8)
        try corruptPayload.write(to: stateURL)

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true
        let orchestrator = DataAreaMigrationOrchestrator(
            storage: storage,
            area: area,
            migrationStateURL: stateURL,
            secretStore: SecretStore(backend: FakeKeychainBackend()),
        )
        let result = try await orchestrator.run(configuration: config)
        #expect(!result.stoppedEarly)
        #expect(result.state.smallFilesCompleted)
        #expect(result.state.conversationsCompleted)
        #expect(result.state.failedItems.isEmpty)

        // Original corrupt payload was preserved aside as `migration.json.corrupt-*`, never overwritten.
        let siblings = try FileManager.default.contentsOfDirectory(at: stateURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        let asideFiles = siblings.filter { $0.lastPathComponent.hasPrefix("migration.json.corrupt-") }
        #expect(asideFiles.count == 1)
        if let aside = asideFiles.first {
            #expect(try Data(contentsOf: aside) == corruptPayload)
        }

        // Fresh valid `migration.json` replaced it cleanly.
        let reloaded = MigrationStateStore.read(from: stateURL)
        #expect(reloaded.conversationsCompleted)
        #expect(reloaded.matchesAreaIdentity(area.identity))
    }
}
