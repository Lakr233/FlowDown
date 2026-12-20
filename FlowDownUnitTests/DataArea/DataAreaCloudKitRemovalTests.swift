import CloudKit
import Combine
import CryptoKit
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit
import WCDBSwift

/// Step 3, commit 8 (Disable CloudKit Runtime, Stop 30-Day Purge & DB Shrink, Read-Only Legacy `Objects.db`, plus
/// Ato 5827 `LocalSecretFailures` stale-entry cleanup):
/// 1. Read-only `Storage` leaves `Objects.db` byte-for-byte identical (zero WAL/SHM creation on non-WAL DB, zero
///    mutations on uncheckpointed WAL DB, ignores scheduled `DatabaseRecovery`, `PRAGMA query_only = ON` blocks writes,
///    `clearDeletedRecords` / `shrinkIfWorthwhile` / `pendingUploadEnqueue` / `listFilesOfDeletedConversations` no-op).
/// 2. Fresh 6.0 install without `Objects.db` never creates `Documents/Objects.db` on disk while all read APIs and
///    migration succeed cleanly with empty results.
/// 3. 6.0 launch disables CloudKit `SyncEngine` startup, remote push fetch, 30-day purge, and `DatabaseShrinkScheduler`
///    without clobbering `SyncEngine.isSyncEnabled`, keeps `LegacyCloudKitPuller` read-only pull working, and ensures
///    6.0 `DataMaintenance.deleteICloudData` NEVER deletes the legacy 5.x CloudKit zone (while 5.x switch-off still does).
/// 4. Strict `KWWKPathSwitch` switch-off isolation preserves 5.x read-write `Storage`, `SyncEngine`, 30-day purge,
///    DB shrink, and `DatabaseShrinkScheduler`.
/// 5. Stale `LocalSecretFailures` entries are cleared when a strictly newer 6.0 `.fdmodel` / `.fdmcp` already exists
///    (Ato 5827 non-blocking Commit 7.1 cleanup).
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaCloudKitRemovalTests {
    typealias Sandbox = DataAreaSandbox
    typealias F = DataAreaFixtures

    private static let baseDate = Date(timeIntervalSince1970: 1_765_900_000)

    private struct SeededLegacyIDs {
        let activeConversationId: String
        let activeMessageId: String
        let activeAttachmentId: String
        let oldRemovedConversationId: String
        let cloudModelId: String
        let mcpServerId: String
        let templateId: String
    }

    private final class StaticPuller: LegacyCloudKitPulling, @unchecked Sendable {
        private let result: LegacyCloudKitPullResult
        private let callCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)

        var callCount: Int { callCountLock.withLock { $0 } }

        init(result: LegacyCloudKitPullResult) {
            self.result = result
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            callCountLock.withLock { $0 += 1 }
            return result
        }
    }

    private static func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Populates a legacy 5.x database with all 4 entity types plus messages, attachments, and a 40-day-old
    /// soft-deleted conversation with large blobs (so 5.x `clearDeletedRecords` and `shrinkIfWorthwhile` would mutate).
    private static func seedLegacyDatabase(at dir: URL) throws -> SeededLegacyIDs {
        let storage = try Storage.makeForTesting(name: "SeedLegacy", databaseDir: dir)
        defer { storage.closeForTesting() }

        let activeConv = storage.conversationMake {
            $0.update(\.title, to: "Legacy Active Chat")
            $0.update(\.isFavorite, to: true)
            $0.update(\.shouldAutoRename, to: false)
        }
        let activeMsg = storage.makeMessage(with: activeConv.id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Hello from 5.x")
        }
        let activeAtt = storage.attachmentMake(with: activeMsg.id) {
            $0.update(\.type, to: "image")
            $0.update(\.name, to: "photo.png")
            $0.update(\.storageSuffix, to: "png")
            $0.update(\.data, to: Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02]))
            $0.update(\.previewImageData, to: Data([0x01, 0x02]))
            $0.update(\.imageRepresentation, to: Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02]))
        }

        // Seed a soft-deleted conversation + large blobs and backdate it 40 days (> 30-day purge threshold).
        let oldRemovedConv = storage.conversationMake {
            $0.update(\.title, to: "Old Deleted Chat")
        }
        _ = StorageUnitTestSupport.addBlobMessage(to: oldRemovedConv.id, title: "Old Blob", rich: true, in: storage)
        storage.conversationRemove(conversationWith: oldRemovedConv.id)
        let fortyDaysAgo = Date.now.addingTimeInterval(-60 * 60 * 24 * 40)
        try storage.db.update(
            table: Conversation.tableName,
            on: [Conversation.Properties.modified],
            with: [fortyDaysAgo],
            where: Conversation.Properties.objectId == oldRemovedConv.id,
        )

        let model = CloudModel(
            deviceId: Storage.deviceId,
            model_identifier: "gpt-4.1-mini",
            endpoint: "https://api.example.invalid/v1/chat/completions",
            token: "legacy-model-token",
            headers: ["X-Legacy": "1"],
            name: "Legacy Model",
        )
        try storage.cloudModelPut(model)

        let mcp = storage.modelContextServerMake {
            $0.update(\.name, to: "Legacy MCP")
            $0.update(\.endpoint, to: "https://mcp.example.invalid")
            $0.update(\.header, to: "Authorization: Bearer legacy-mcp-token")
        }

        let template = ChatTemplateRecord(
            deviceId: Storage.deviceId,
            name: "Legacy Template",
            avatar: Data([1, 2, 3]),
            prompt: "Be concise.",
            inheritApplicationPrompt: true,
            sortIndex: 0,
        )
        storage.templateSave(record: template)

        return SeededLegacyIDs(
            activeConversationId: activeConv.id,
            activeMessageId: activeMsg.id,
            activeAttachmentId: activeAtt.id,
            oldRemovedConversationId: oldRemovedConv.id,
            cloudModelId: model.objectId,
            mcpServerId: mcp.objectId,
            templateId: template.objectId,
        )
    }

    @MainActor
    private final class AppLaunchHarness {
        let origSwitch = ConversationSessionManager.usesConversationFile
        let origRootSource = FDConvSession.packageRootSource
        let origPrepare = ConversationManager.prepareDataAreaAtLaunch
        let origSyncEnabled = SyncEngine.isSyncEnabled
        let origGuide = ConversationManager.shouldShowGuideMessage
        let origModelSecrets = ModelManager.shared.secretStore
        let origMCPSecrets = MCPService.shared.secretStore
        let origMCPFactory = MCPService.shared.connectionFactory
        let origForbids = DataAreaQueue.forbidsMainThreadWaits
        let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        init() {
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        }

        func restore() async {
            DataAreaQueue.forbidsMainThreadWaits = origForbids
            DatabaseShrinkScheduler.resetForTesting()
            await DataAreaMigrationCoordinator.shared.resetForTesting()
            ChatSelection.shared.select(.none)
            ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            await ConversationManager.shared.files.resetAndStopReconciler()
            await SmallFilesCoordinator.shared.deactivate()
            await DataAreaQueue.drainAllQueues()
            FDConvDataArea.resetForTesting()
            DataAreaSyncStatusMonitor.shared.resetForTesting()
            DataAreaStorageQuotaTracker.shared.reset()
            DataMaintenance.resetHooksForTesting()

            SyncEngine.setSyncEnabled(origSyncEnabled)
            ConversationManager.shouldShowGuideMessage = origGuide
            ConversationSessionManager.usesConversationFile = origSwitch
            FDConvSession.packageRootSource = origRootSource
            ConversationManager.prepareDataAreaAtLaunch = origPrepare
            ModelManager.shared.secretStore = origModelSecrets
            MCPService.shared.secretStore = origMCPSecrets
            MCPService.shared.connectionFactory = origMCPFactory
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate

            ConversationManager.shared.scanAll()
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }
    }

    // MARK: 1. Read-Only Legacy Objects.db Leaves Disk Byte-for-Byte Identical

    @Test
    func `read-only Storage leaves Objects.db byte-for-byte identical with zero WAL or SHM creation and enforces query_only`() async throws {
        let seedDir = try StorageUnitTestSupport.makeTempDir("ReadOnlySeed")
        let readOnlyDir = try StorageUnitTestSupport.makeTempDir("ReadOnlyTarget")
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("ReadOnlyShrink")
        defer {
            try? FileManager.default.removeItem(at: seedDir)
            try? FileManager.default.removeItem(at: readOnlyDir)
            defaults.removePersistentDomain(forName: suite)
        }

        let ids = try Self.seedLegacyDatabase(at: seedDir)
        // Checkpoint and switch to DELETE journal mode so the clean snapshot has only `database.db`.
        try SQLiteProbe.execute(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], in: seedDir)
        let sourceFile = seedDir.appendingPathComponent("database.db")
        let targetFile = readOnlyDir.appendingPathComponent("database.db")
        try FileManager.default.copyItem(at: sourceFile, to: targetFile)

        let beforeFiles = try FileManager.default.contentsOfDirectory(atPath: readOnlyDir.path).sorted()
        let beforeHash = try Self.sha256(of: targetFile)
        #expect(beforeFiles == ["database.db"])

        let storage = try Storage.makeForTesting(name: "ReadOnlyCheck", databaseDir: readOnlyDir, readOnly: true)
        #expect(storage.isReadOnly)

        // Verify PRAGMA query_only is ON.
        let queryOnlyValue = try storage.db.getValue(from: StatementPragma().pragma(.queryOnly))?.int64Value
        #expect(queryOnlyValue == 1)

        // Read all 4 entity lists + messages + attachments + legacy migration readers.
        let convs = storage.conversationList()
        let models = storage.cloudModelList()
        let mcps = storage.modelContextServerList()
        let templates = storage.templateList()
        let messages = storage.listMessages(within: ids.activeConversationId)
        let attachments = storage.attachment(for: ids.activeMessageId)
        let snapshot = try storage.legacyConversationSnapshot(identifier: ids.activeConversationId)
        let allSummaries = try storage.legacyAllConversationSummaries()

        #expect(convs.map(\.id) == [ids.activeConversationId])
        #expect(models.map(\.objectId) == [ids.cloudModelId])
        #expect(mcps.map(\.objectId) == [ids.mcpServerId])
        #expect(templates.map(\.objectId) == [ids.templateId])
        #expect(messages.map(\.id) == [ids.activeMessageId])
        #expect(attachments.map(\.id) == [ids.activeAttachmentId])
        #expect(snapshot?.messages.count == 1)
        #expect(snapshot?.attachments.count == 1)
        #expect(allSummaries.count == 2)

        // 30-day purge, shrink, upload enqueue, and deleted-conversation file listing must all be safe no-ops.
        await storage.clearDeletedRecords().value
        var aggressivePolicy = Storage.ShrinkPolicy()
        aggressivePolicy.minimumReclaimableBytes = 0
        aggressivePolicy.minimumReclaimableFraction = 0
        let shrinkResult = storage.shrinkIfWorthwhile(policy: aggressivePolicy, defaults: defaults)
        #expect(shrinkResult == .skipped(.readOnly))
        #expect(defaults.object(forKey: Storage.nextShrinkDateKey) == nil)

        let enqueueCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        storage.uploadQueueEnqueueHandler = { enqueueCalled.withLock { $0 = true } }
        if let firstModel = models.first {
            try storage.pendingUploadEnqueue(sources: [(firstModel, .update)])
        }
        try storage.pendingUploadEnqueueAll(tables: [Conversation.tableName])
        #expect(enqueueCalled.withLock { $0 } == false)

        let listedCount = try storage.listFilesOfDeletedConversations([
            Storage.DeletedConversation(id: ids.activeConversationId, creation: Self.baseDate),
        ])
        #expect(listedCount == 0)

        // Direct SQL write attempts must fail cleanly under SQLITE_OPEN_READONLY + PRAGMA query_only = ON.
        var writeFailed = false
        do {
            try storage.putSyncable([StorageUnitTestSupport.makeCloudModel(id: "forbidden-write")])
        } catch {
            writeFailed = true
        }
        #expect(writeFailed)

        var rawDeleteFailed = false
        do {
            try storage.db.delete(fromTable: Conversation.tableName)
        } catch {
            rawDeleteFailed = true
        }
        #expect(rawDeleteFailed)

        // Old removed conversation row is still untouched because clearDeletedRecords was a no-op.
        let summariesAfter = try storage.legacyAllConversationSummaries()
        #expect(summariesAfter.contains { $0.objectId == ids.oldRemovedConversationId && $0.removed })

        storage.closeForTesting()

        let afterFiles = try FileManager.default.contentsOfDirectory(atPath: readOnlyDir.path).sorted()
        let afterHash = try Self.sha256(of: targetFile)
        #expect(afterFiles == ["database.db"])
        #expect(afterHash == beforeHash)
    }

    @Test
    func `read-only Storage reads uncheckpointed WAL Objects.db without mutating bytes and skips scheduled recovery`() async throws {
        let seedDir = try StorageUnitTestSupport.makeTempDir("ReadOnlyWALSeed")
        let docsDir = try StorageUnitTestSupport.makeTempDir("ReadOnlyWALDocs")
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("ReadOnlyRecovery")
        defer {
            try? FileManager.default.removeItem(at: seedDir)
            try? FileManager.default.removeItem(at: docsDir)
            defaults.removePersistentDomain(forName: suite)
        }

        let ids = try Self.seedLegacyDatabase(at: seedDir)
        let targetDir = docsDir.appendingPathComponent("Objects.db", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try SQLiteProbe.copyDatabaseFiles(from: seedDir, to: targetDir)

        // Schedule a legacy recovery swap to confirm read-only mode NEVER moves or replaces `Objects.db`.
        let recoveryDir = docsDir.appendingPathComponent("Objects+Recovery+1700000000.db", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        try Data("not-to-be-swapped".utf8).write(to: recoveryDir.appendingPathComponent("database.db"))
        let recovery = DatabaseRecovery(documentsDirectory: docsDir, baseName: "Objects", defaults: defaults)
        let candidate = try #require(recovery.candidates().first)
        recovery.schedule(candidate)
        #expect(recovery.scheduledName == "Objects+Recovery+1700000000.db")

        let dbFile = targetDir.appendingPathComponent("database.db")
        let walFile = targetDir.appendingPathComponent("database.db-wal")
        let beforeDBHash = try Self.sha256(of: dbFile)
        let beforeWALHash: String? = if FileManager.default.fileExists(atPath: walFile.path) {
            try Self.sha256(of: walFile)
        } else {
            nil
        }

        let storage = try Storage.makeForTesting(
            name: "ReadOnlyWAL",
            documentsDirectory: docsDir,
            baseName: "Objects",
            defaults: defaults,
            readOnly: true,
        )
        #expect(storage.isReadOnly)
        #expect(storage.conversationList().map(\.id) == [ids.activeConversationId])
        #expect(storage.cloudModelList().map(\.objectId) == [ids.cloudModelId])
        #expect(storage.modelContextServerList().map(\.objectId) == [ids.mcpServerId])
        #expect(storage.templateList().map(\.objectId) == [ids.templateId])
        #expect(FileManager.default.fileExists(atPath: recoveryDir.path))

        await storage.clearDeletedRecords().value
        #expect(storage.shrinkIfWorthwhile(defaults: defaults) == .skipped(.readOnly))
        storage.closeForTesting()

        let afterDBHash = try Self.sha256(of: dbFile)
        #expect(afterDBHash == beforeDBHash)
        if let beforeWALHash {
            let afterWALHash = try Self.sha256(of: walFile)
            #expect(afterWALHash == beforeWALHash)
        }
        let docsContents = try FileManager.default.contentsOfDirectory(atPath: docsDir.path)
        #expect(!docsContents.contains { $0.contains("+Replaced+") })
    }

    // MARK: 2. Fresh 6.0 Install Never Creates Documents/Objects.db

    @Test
    func `fresh 6.0 install with read-only Storage never creates Objects.db on disk`() async throws {
        try await Sandbox.withAsync("fresh-60-no-objects-db") { sandbox in
            let docsDir = try StorageUnitTestSupport.makeTempDir("Fresh60Docs")
            defer { try? FileManager.default.removeItem(at: docsDir) }

            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let storage = try Storage.makeForTesting(
                name: "Fresh60",
                documentsDirectory: docsDir,
                baseName: "Objects",
                readOnly: true,
            )
            defer { storage.closeForTesting() }

            #expect(storage.isReadOnly)
            let objectsDir = docsDir.appendingPathComponent("Objects.db", isDirectory: true)
            #expect(!FileManager.default.fileExists(atPath: objectsDir.path))

            // Every read query must cleanly return empty / nil without creating files on disk.
            #expect(storage.conversationList().isEmpty)
            #expect(storage.cloudModelList().isEmpty)
            #expect(storage.modelContextServerList().isEmpty)
            #expect(storage.templateList().isEmpty)
            #expect(storage.listMessages(within: "missing").isEmpty)
            #expect(storage.attachment(for: "missing").isEmpty)
            #expect(storage.conversationWith(identifier: "missing") == nil)
            #expect(storage.cloudModel(with: "missing") == nil)
            #expect(storage.modelContextServerWith("missing") == nil)
            #expect(storage.template(with: "missing") == nil)
            #expect(storage.conversationOutlines().isEmpty)
            #expect(storage.listMessageTexts(within: "missing", roles: [.user, .assistant]).isEmpty)
            #expect(storage.messageActivity(roles: [.user]).isEmpty)
            #expect(storage.attachmentNames(forMessages: ["missing"]).isEmpty)
            #expect(storage.conversationListAllIdentifiers().isEmpty)
            #expect(try storage.conversationActiveIdentifiers().isEmpty)
            let byRemoval = try storage.conversationIdentifiersByRemoval()
            #expect(byRemoval.active.isEmpty && byRemoval.removed.isEmpty)
            #expect(try storage.legacyAllConversationSummaries().isEmpty)
            #expect(try storage.legacyAllCloudModels().isEmpty)
            #expect(try storage.legacyAllMCPServers().isEmpty)
            #expect(try storage.legacyAllChatTemplates().isEmpty)
            #expect(try storage.legacyConversationIdentifiers().isEmpty)
            #expect(try storage.legacyConversationSnapshot(identifier: "missing") == nil)
            let lookup = try storage.legacyModelLookup(localModels: ["mlx-local": "Local Qwen"])
            #expect(lookup("mlx-local")?.model == "Local Qwen")
            #expect(try storage.getSummary(forConversation: "missing") == nil)
            #expect(try storage.getRecentSummaries().isEmpty)
            #expect(storage.pendingUploadList(tables: SyncEngine.syncedTables).isEmpty)
            #expect(try storage.databaseUsage() == Storage.DatabaseUsage(pageSize: 0, pageCount: 0, freePageCount: 0))

            // Maintenance & write guards work cleanly.
            await storage.clearDeletedRecords().value
            #expect(storage.shrinkIfWorthwhile() == .skipped(.readOnly))

            var writeBlocked = false
            do {
                try storage.db.create(table: CloudModel.tableName, of: CloudModel.self)
            } catch {
                writeBlocked = true
            }
            #expect(writeBlocked)

            // Migration orchestrator runs cleanly against fresh empty read-only storage.
            let secretStore = SecretStore(backend: FakeKeychainBackend())
            let orchestrator = DataAreaMigrationOrchestrator(
                storage: storage,
                area: setup.area,
                secretStore: secretStore,
            )
            var config = DataAreaMigrationOrchestrator.Configuration()
            config.skipLegacyCloudPull = true
            let runResult = try await orchestrator.run(configuration: config)
            #expect(!runResult.stoppedEarly)
            #expect(runResult.state.smallFilesCompleted)
            #expect(runResult.state.conversationsCompleted)

            // `Documents/Objects.db` STILL does not exist on disk.
            let docsEntries = try FileManager.default.contentsOfDirectory(atPath: docsDir.path)
            #expect(docsEntries.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: objectsDir.path))
        }
    }

    // MARK: 3. 6.0 Launch Disables CloudKit Runtime & Preserves Sync Toggle, Legacy Pull, and Zone Delete

    @Test @MainActor
    func `6.0 launch disables CloudKit SyncEngine, remote push, 30-day purge, and shrink without clobbering isSyncEnabled`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("cloudkit-runtime-disabled-60") { sandbox in
            let harness = AppLaunchHarness()
            let seedDir = try StorageUnitTestSupport.makeTempDir("Launch60Seed")
            let roDir = try StorageUnitTestSupport.makeTempDir("Launch60RO")
            defer {
                try? FileManager.default.removeItem(at: seedDir)
                try? FileManager.default.removeItem(at: roDir)
            }

            do {
                let ids = try Self.seedLegacyDatabase(at: seedDir)
                try SQLiteProbe.execute(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], in: seedDir)
                let targetFile = roDir.appendingPathComponent("database.db")
                try FileManager.default.copyItem(at: seedDir.appendingPathComponent("database.db"), to: targetFile)
                let beforeHash = try Self.sha256(of: targetFile)

                let readOnlyStorage = try Storage.makeForTesting(name: "Launch60RO", databaseDir: roDir, readOnly: true)
                defer { readOnlyStorage.closeForTesting() }

                // Enable file-based iCloud sync BEFORE constructing the 6.0 live container.
                ConversationSessionManager.usesConversationFile = { true }
                SyncEngine.setSyncEnabled(true)

                let container = AppEnvironment.Container.makeLive(
                    storage: readOnlyStorage,
                    usesConversationFile: true,
                    isRunningTests: false,
                )

                // SyncEngine.isSyncEnabled MUST remain `true` (not clobbered by simulator / CloudKit checks).
                #expect(SyncEngine.isSyncEnabled == true)
                #expect(await container.syncEngine.mode == .mock)
                #expect(await container.syncEngine.isAutomaticallySyncing == false)
                #expect(await container.syncEngine.isEngineInitialized == false)
                #expect(readOnlyStorage.syncEngine == nil)
                #expect(readOnlyStorage.uploadQueueEnqueueHandler == nil)

                // Even if legacy control methods are called on the 6.0 container, CKSyncEngine never initializes.
                try await container.syncEngine.fetchChanges()
                try await container.syncEngine.sendChanges()
                await container.syncEngine.migrateSyncScopeIfNeeded()
                try await container.syncEngine.reloadDataForcefully()
                try await container.syncEngine.deleteLocalData()
                #expect(await container.syncEngine.isEngineInitialized == false)

                // Remote CloudKit push notifications return `.noData` immediately on 6.0 without fetching.
                let delegate = AppDelegate()
                let pushResult: UIBackgroundFetchResult = await withCheckedContinuation { cont in
                    delegate.application(
                        UIApplication.shared,
                        didReceiveRemoteNotification: ["ck": ["cid": CloudKitConfig.containerIdentifier]],
                        fetchCompletionHandler: { result in
                            cont.resume(returning: result)
                        },
                    )
                }
                #expect(pushResult == .noData)

                // DatabaseShrinkScheduler refuses to install on 6.0.
                DatabaseShrinkScheduler.resetForTesting()
                DatabaseShrinkScheduler.install()
                #expect(DatabaseShrinkScheduler.isInstalled == false)

                // SidebarSyncLabel clears legacy CloudKit status text on 6.0.
                let syncLabel = SidebarSyncLabel()
                syncLabel.textLabel.text = "Stale 5.x text"
                syncLabel.updateSyncStatus()
                #expect(syncLabel.textLabel.text == "")

                // LegacyCloudKitPuller (read-only pull) + migration still work cleanly against read-only Objects.db.
                let backend = FakeKeychainBackend()
                let secretStore = SecretStore(backend: backend)
                let directories = sandbox.directories
                let containerURL = sandbox.container
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { syncEnabled in
                    DataAreaEnvironment(
                        ubiquityContainer: containerURL,
                        ubiquityIdentityToken: Sandbox.tokenA,
                        syncEnabled: syncEnabled,
                        isDebug: false,
                    )
                }
                FDConvSession.packageRootSource = .init(
                    resolve: { try FDConvDataArea.conversationsRoot(switchOn: true) },
                    state: { FDConvDataArea.rootState(switchOn: true) },
                )
                ModelManager.shared.secretStore = secretStore
                MCPService.shared.secretStore = secretStore
                MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
                DataAreaMigrationCoordinator.shared.configurationProvider = {
                    var cfg = DataAreaMigrationOrchestrator.Configuration()
                    cfg.skipLegacyCloudPull = true
                    return cfg
                }
                DataAreaMigrationCoordinator.shared.cloudPullerFactory = { StaticPuller(result: .skipped) }

                let setupResult = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(setupResult.area)
                #expect(setupResult.area.kind == .iCloud)

                let remoteConv = Conversation(deviceId: "other-device")
                remoteConv.update(\.title, to: "Pulled From Legacy iCloud")
                let remoteRecord = try SyncTestEnv.serverRecord(for: remoteConv, tableName: Conversation.tableName)
                let decodedDelta = LegacyCloudKitRecordDecoder.decode(records: [remoteRecord])
                #expect(decodedDelta.conversations.map(\.objectId) == [remoteConv.objectId])

                let puller = StaticPuller(result: .completed(decodedDelta))
                let orchestrator = DataAreaMigrationOrchestrator(
                    storage: readOnlyStorage,
                    area: setupResult.area,
                    secretStore: secretStore,
                    cloudPuller: puller,
                )
                let migrationResult = try await orchestrator.run()
                #expect(puller.callCount == 1)
                #expect(migrationResult.conversationsMigrated == 3)
                #expect(migrationResult.smallFilesMigrated == 3)
                #expect(secretStore.readModelSecret(for: ids.cloudModelId)?.token == "legacy-model-token")

                // DataMaintenance.deleteICloudData wipes 6.0 file data area + Keychain and NEVER deletes the legacy
                // 5.x CloudKit zone (`FlowDownSync`) so devices still running 5.x stay 100% untouched.
                let legacyZoneDeleted = OSAllocatedUnfairLock<Bool>(initialState: false)
                DataMaintenance.secretStore = secretStore
                DataMaintenance.iCloudAreaRootProvider = { setupResult.area.rootURL }
                DataMaintenance.legacyCloudKitDeleteHandler = { _ in
                    legacyZoneDeleted.withLock { $0 = true }
                }
                try await DataMaintenance.deleteICloudData(timeout: .seconds(5))
                if let activeAfterDelete = FDConvDataArea.activeArea {
                    sandbox.track(activeAfterDelete)
                }
                #expect(legacyZoneDeleted.withLock { $0 } == false, "6.0 deleteICloudData must NEVER delete legacy 5.x CloudKit zone")
                #expect(!F.exists(setupResult.area.rootURL))
                #expect(secretStore.readModelSecret(for: ids.cloudModelId) == nil)
                #expect(await container.syncEngine.isEngineInitialized == false)

                // Legacy `Objects.db` remained 100% byte-for-byte unchanged through everything above.
                let afterHash = try Self.sha256(of: targetFile)
                let afterEntries = try FileManager.default.contentsOfDirectory(atPath: roDir.path).sorted()
                #expect(afterHash == beforeHash)
                #expect(afterEntries == ["database.db"])

                await harness.restore()
            } catch {
                await harness.restore()
                throw error
            }
        }
    }

    // MARK: 4. Switch-Off Isolation Preserves 5.x Behavior

    @Test @MainActor
    func `switch-off isolation preserves 5.x read-write Storage, SyncEngine, 30-day purge, shrink, and shrink scheduler`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let harness = AppLaunchHarness()
        let dir = try StorageUnitTestSupport.makeTempDir("SwitchOff5x")
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("SwitchOffShrink")
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }

        do {
            ConversationSessionManager.usesConversationFile = { false }
            DatabaseShrinkScheduler.resetForTesting()

            let storage = try Storage.makeForTesting(name: "Legacy5xRW", databaseDir: dir, readOnly: false)
            defer { storage.closeForTesting() }
            #expect(!storage.isReadOnly)

            // 5.x live container on tests/simulator disables SyncEngine.isSyncEnabled just as in 5.x.
            SyncEngine.setSyncEnabled(true)
            let container = AppEnvironment.Container.makeLive(
                storage: storage,
                usesConversationFile: false,
                isRunningTests: true,
            )
            #expect(SyncEngine.isSyncEnabled == false)
            #expect(await container.syncEngine.mode == .mock)
            #expect(storage.uploadQueueEnqueueHandler != nil)

            // Writable 5.x CRUD enqueues UploadQueue rows.
            let conv = storage.conversationMake { $0.update(\.title, to: "5.x Chat") }
            _ = StorageUnitTestSupport.addBlobMessage(to: conv.id, title: "5.x Blob", rich: true, in: storage)
            #expect(!storage.pendingUploadList(tables: [Conversation.tableName]).isEmpty)

            // 30-day purge physically deletes old soft-deleted rows in 5.x mode.
            let oldConv = storage.conversationMake { $0.update(\.title, to: "5.x Old Deleted") }
            _ = StorageUnitTestSupport.addBlobMessage(to: oldConv.id, title: "5.x Old Blob", rich: true, in: storage)
            storage.conversationRemove(conversationWith: oldConv.id)
            let fortyDaysAgo = Date.now.addingTimeInterval(-60 * 60 * 24 * 40)
            try storage.db.update(
                table: Conversation.tableName,
                on: [Conversation.Properties.modified],
                with: [fortyDaysAgo],
                where: Conversation.Properties.objectId == oldConv.id,
            )
            await storage.clearDeletedRecords().value
            let remainingIds = try storage.legacyConversationIdentifiers()
            #expect(!remainingIds.contains(oldConv.id))
            #expect(remainingIds.contains(conv.id))

            // Shrink is NOT skipped as `.readOnly` on writable 5.x storage.
            var policy = Storage.ShrinkPolicy()
            policy.minimumReclaimableBytes = 64 * 1024
            policy.minimumReclaimableFraction = 0.05
            let shrinkResult = storage.shrinkIfWorthwhile(policy: policy, defaults: defaults)
            #expect(shrinkResult != .skipped(.readOnly))

            // DatabaseShrinkScheduler installs when switch is OFF (and host `sdb` is read-write).
            if !sdb.isReadOnly {
                DatabaseShrinkScheduler.install()
                #expect(DatabaseShrinkScheduler.isInstalled == true)
            }

            // 5.x switch OFF `DataMaintenance.deleteICloudData` still invokes legacy CloudKit zone deletion.
            let legacy5xZoneDeleteCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
            DataMaintenance.legacyCloudKitDeleteHandler = { _ in
                legacy5xZoneDeleteCalls.withLock { $0 += 1 }
            }
            try await DataMaintenance.deleteICloudData(timeout: .seconds(5))
            #expect(legacy5xZoneDeleteCalls.withLock { $0 } == 1)

            await harness.restore()
        } catch {
            await harness.restore()
            throw error
        }
    }

    // MARK: 5. Ato 5827 Cleanup: Clear Stale LocalSecretFailures When 6.0 File Is Strictly Newer

    @Test
    func `migration clears stale LocalSecretFailures when a strictly newer 6.0 model or MCP file already exists`() async throws {
        try await Sandbox.withAsync("clear-stale-secret-failures") { sandbox in
            let seedDir = try StorageUnitTestSupport.makeTempDir("StaleSecretSeed")
            let roDir = try StorageUnitTestSupport.makeTempDir("StaleSecretRO")
            defer {
                try? FileManager.default.removeItem(at: seedDir)
                try? FileManager.default.removeItem(at: roDir)
            }

            let olderDate = Date(timeIntervalSince1970: 1_765_900_000)
            let newerDate = Date(timeIntervalSince1970: 1_765_905_000)
            let newerMs = ConversationTimestamp.milliseconds(of: newerDate)
            let modelId = UUID().uuidString
            let mcpId = UUID().uuidString

            do {
                let seed = try Storage.makeForTesting(name: "SeedStale", databaseDir: seedDir)
                defer { seed.closeForTesting() }

                let legacyModel = CloudModel(
                    deviceId: "legacy-dev",
                    objectId: modelId,
                    model_identifier: "old-model",
                    creation: olderDate,
                    endpoint: "https://old.example.invalid/v1/chat/completions",
                    token: "old-5x-token",
                    name: "Old Model",
                )
                legacyModel.markModified(olderDate)
                try seed.cloudModelPut(legacyModel)

                let legacyMCP = ModelContextServer(
                    name: "Old MCP",
                    endpoint: "https://old-mcp.example.invalid",
                    header: "Authorization: Bearer old-5x-mcp",
                )
                legacyMCP.update(\.objectId, to: mcpId)
                legacyMCP.update(\.creation, to: olderDate)
                legacyMCP.markModified(olderDate)
                seed.modelContextServerPut(object: legacyMCP)
            }

            try SQLiteProbe.execute(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], in: seedDir)
            try FileManager.default.copyItem(
                at: seedDir.appendingPathComponent("database.db"),
                to: roDir.appendingPathComponent("database.db"),
            )

            let readOnlyStorage = try Storage.makeForTesting(name: "StaleSecretRO", databaseDir: roDir, readOnly: true)
            defer { readOnlyStorage.closeForTesting() }

            let setup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            // Another device already updated both items in 6.0 with newer timestamps & newer Keychain secrets.
            let newerModel = CloudModelFile(
                objectId: modelId,
                deviceId: "device-60",
                model_identifier: "new-model-60",
                model_list_endpoint: "",
                creation: olderDate,
                modified: newerDate,
                endpoint: "https://new.example.invalid/v1/chat/completions",
                name: "New 6.0 Model",
                modifiedMs: newerMs,
                hasSecret: true,
            )
            try DataAreaFiles.writeSmallFile(
                try newerModel.encode(),
                to: SmallFileKind.model.fileURL(in: setup.area, id: modelId),
            )
            try secretStore.writeModelSecret(ModelSecret(token: "new-60-token", headers: [:]), for: modelId)

            let newerMCP = MCPServerFile(
                objectId: mcpId,
                deviceId: "device-60",
                name: "New 6.0 MCP",
                endpoint: "https://new-mcp.example.invalid",
                creation: olderDate,
                modified: newerDate,
                modifiedMs: newerMs,
                hasSecret: true,
            )
            try DataAreaFiles.writeSmallFile(
                try newerMCP.encode(),
                to: SmallFileKind.mcp.fileURL(in: setup.area, id: mcpId),
            )
            try secretStore.writeMCPHeader("Authorization: Bearer new-60-mcp", for: mcpId)

            // Seed stale local failure entries (e.g. left over from a prior locked-screen Keychain write failure).
            let failureFile = LocalSecretFailures.fileURL(for: setup.area)
            try LocalSecretFailures.recordFailure(kind: .model, id: modelId, in: failureFile)
            try LocalSecretFailures.recordFailure(kind: .mcp, id: mcpId, in: failureFile)
            #expect(LocalSecretFailures.all(in: failureFile).count == 2)

            let orchestrator = DataAreaMigrationOrchestrator(
                storage: readOnlyStorage,
                area: setup.area,
                secretStore: secretStore,
            )
            var config = DataAreaMigrationOrchestrator.Configuration()
            config.skipLegacyCloudPull = true
            let result = try await orchestrator.run(configuration: config)
            #expect(!result.stoppedEarly)
            #expect(result.smallFilesFailed == 0)

            // Newer 6.0 files and Keychain secrets remain intact.
            let savedModelData = try #require(try DataAreaFiles.readIfPresent(SmallFileKind.model.fileURL(in: setup.area, id: modelId)))
            let savedModel = try CloudModelFile.decode(from: savedModelData)
            #expect(savedModel.name == "New 6.0 Model")
            #expect(secretStore.readModelSecret(for: modelId)?.token == "new-60-token")

            let savedMCPData = try #require(try DataAreaFiles.readIfPresent(SmallFileKind.mcp.fileURL(in: setup.area, id: mcpId)))
            let savedMCP = try MCPServerFile.decode(from: savedMCPData)
            #expect(savedMCP.name == "New 6.0 MCP")
            #expect(secretStore.readMCPHeader(for: mcpId) == "Authorization: Bearer new-60-mcp")

            // Stale `LocalSecretFailures` entries are cleared so future launches do not re-run an empty Phase 1 check.
            #expect(LocalSecretFailures.all(in: failureFile).isEmpty)
        }
    }
}
