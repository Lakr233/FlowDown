import AppIntents
import CloudKit
import Combine
import CryptoKit
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing

/// WCDB Removal PR 3 end-to-end verification suite:
/// Proves that the entire FlowDown 6.0 runtime (startup, `MigrationFlow` detection, Phase 1 + Phase 2 migration on
/// an uncheckpointed WAL `Objects.db`, Phase 1 & Phase 2 overlays, read-only fallback viewer, Cmd+K search,
/// `ConversationArchive`, `ScriptConversationAPI`, Shortcuts, `DataMaintenance.eraseAllData`,
/// `DataMaintenance.deleteICloudData`, and `DataMaintenance.reset`) runs strictly on `LegacySQLiteReader` with:
/// - **0 WCDB opens** (`Storage.wcdbOpenCount` unchanged throughout),
/// - **100% SHA-256 preservation** of original `Objects.db` + `-wal` and **0 `-shm` files** created in `Objects.db/`,
/// - **Automatic `LegacySQLiteReader.close()`** & temporary WAL snapshot cleanup once Phase 1 & Phase 2 succeed with 0 failures,
/// - **0 `Objects.db` files/folders** created on fresh 6.0 installs,
/// - **`SyncSettings` / `LegacyCloudKitPuller` decoupling** with preserved `"com.flowdown.storage.sync.manually.enabled"` key,
/// - **5.x rollback path (`KWWKPathSwitch` OFF)** intact.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaLegacySQLiteSwitchTests {
    typealias Sandbox = DataAreaSandbox
    typealias F = DataAreaFixtures

    private static let baseDate = Date(timeIntervalSince1970: 1_765_800_000)

    private struct SeededIDs {
        let convPrimaryId: String
        let convFallbackId: String
        let primaryUserMsgId: String
        let primaryAssistantMsgId: String
        let fallbackUserMsgId: String
        let cloudModelId: String
        let mcpServerId: String
        let templateId: UUID
    }

    // MARK: Helpers

    private static func sha256(of url: URL) throws -> String {
        let digest = SHA256.hash(data: try Data(contentsOf: url))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func execSQLite(_ statements: [String], at dbURL: URL) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw NSError(domain: "DataAreaLegacySQLiteSwitchTests", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_close_v2(db) }
        for sql in statements {
            var err: UnsafeMutablePointer<CChar>?
            let execRC = sqlite3_exec(db, sql, nil, nil, &err)
            if execRC != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                if let err { sqlite3_free(err) }
                throw NSError(domain: "DataAreaLegacySQLiteSwitchTests", code: Int(execRC), userInfo: [NSLocalizedDescriptionKey: "\(sql): \(msg)"])
            }
        }
    }

    /// Seeds a V8 `Objects.db` with an uncheckpointed `-wal` containing committed rows and NO `-shm` file in `destDir`,
    /// mirroring a 5.4.4 process terminated by the OS before checkpointing WAL.
    private static func seedUncheckpointedWALLegacyDB(in destDir: URL) throws -> SeededIDs {
        let workDir = try StorageUnitTestSupport.makeTempDir("PR3WALBuild")
        defer { try? FileManager.default.removeItem(at: workDir) }

        let cloudModelId = "1111aaaa-1111-4111-8111-111111111111"
        let mcpServerId = "2222bbbb-2222-4222-8222-222222222222"
        let templateId = UUID(uuidString: "3333cccc-3333-4333-8333-333333333333")!
        let convPrimaryId = "AAAA1111-1111-4111-8111-111111111111"
        let convFallbackId = "BBBB2222-2222-4222-8222-222222222222"
        let primaryUserMsgId = "aaaa1111-0001-4111-8111-111111111111"
        let primaryAssistantMsgId = "aaaa1111-0002-4111-8111-111111111111"
        let fallbackUserMsgId = "bbbb2222-0001-4222-8222-222222222222"

        var latestSeededMessageCreation = baseDate.addingTimeInterval(102)
        do {
            let seed = try Storage.makeForTesting(name: "PR3Seed", databaseDir: workDir, readOnly: false)
            defer { seed.closeForTesting() }

            let model = CloudModel(
                deviceId: Storage.deviceId,
                objectId: cloudModelId,
                model_identifier: "pr3-gpt-4.1",
                creation: baseDate.addingTimeInterval(10),
                endpoint: "https://api.example.invalid/v1/chat/completions",
                token: "pr3-secret-token",
                headers: ["X-PR3": "hdr-val"],
                capabilities: [.tool, .visual],
                name: "PR3 Legacy Model",
            )
            try seed.cloudModelPut(model)

            let mcp = ModelContextServer(
                name: "PR3 Legacy MCP",
                endpoint: "https://mcp.example.invalid/",
                header: "{\"Authorization\":\"Bearer pr3-mcp\"}",
            )
            mcp.update(\.objectId, to: mcpServerId)
            mcp.update(\.deviceId, to: Storage.deviceId)
            mcp.update(\.creation, to: baseDate.addingTimeInterval(20))
            seed.modelContextServerPut(object: mcp)

            let template = ChatTemplateRecord(
                deviceId: Storage.deviceId,
                objectId: templateId.uuidString,
                name: "PR3 Legacy Template",
                avatar: Data(),
                prompt: "PR3 prompt",
                inheritApplicationPrompt: true,
                sortIndex: 0,
                creation: baseDate.addingTimeInterval(30),
            )
            seed.templateSave(record: template)

            _ = seed.conversationMake {
                $0.update(\.objectId, to: convPrimaryId)
                $0.update(\.title, to: "PR3 Primary WAL Chat")
                $0.update(\.creation, to: baseDate.addingTimeInterval(100))
                $0.update(\.isFavorite, to: true)
            }
            let m1 = seed.makeMessage(with: convPrimaryId) {
                $0.update(\.objectId, to: primaryUserMsgId)
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Find prism-alpha-keyword in primary chat")
                $0.update(\.creation, to: baseDate.addingTimeInterval(101))
            }
            _ = seed.attachmentMake(with: m1.objectId) {
                $0.update(\.type, to: "document")
                $0.update(\.name, to: "wal-brief.txt")
                $0.update(\.representedDocument, to: "Attached text")
                $0.update(\.creation, to: baseDate.addingTimeInterval(101.5))
            }
            let m2 = seed.makeMessage(with: convPrimaryId) {
                $0.update(\.objectId, to: primaryAssistantMsgId)
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "Answer mentioning prism-alpha-keyword clearly.")
                $0.update(\.reasoningContent, to: "WAL reasoning trace")
            }
            latestSeededMessageCreation = m2.creation

            _ = seed.conversationMake {
                $0.update(\.objectId, to: convFallbackId)
                $0.update(\.title, to: "PR3 Fallback Chat")
                $0.update(\.creation, to: baseDate.addingTimeInterval(90))
            }
            let fbMsg = seed.makeMessage(with: convFallbackId) {
                $0.update(\.objectId, to: fallbackUserMsgId)
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Fallback message content stays readable")
                $0.update(\.creation, to: baseDate.addingTimeInterval(91))
            }
            _ = seed.attachmentMake(with: fbMsg.objectId) {
                $0.update(\.type, to: "document")
                $0.update(\.name, to: "fallback-doc.md")
                $0.update(\.representedDocument, to: "Fallback attachment")
                $0.update(\.creation, to: baseDate.addingTimeInterval(91.5))
            }
        }

        // Convert to WAL mode with autocheckpoint disabled and commit an extra assistant message ONLY in the `-wal` file.
        let workDB = workDir.appendingPathComponent("database.db")
        try execSQLite([
            "PRAGMA wal_checkpoint(TRUNCATE)",
            "PRAGMA journal_mode = WAL",
            "PRAGMA wal_autocheckpoint = 0",
        ], at: workDB)

        // Open one connection that commits a WAL-only row and copy database.db + database.db-wal BEFORE closing it
        // (closing the last connection checkpoints WAL automatically).
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(workDB.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw NSError(domain: "DataAreaLegacySQLiteSwitchTests", code: Int(rc))
        }
        defer { sqlite3_close_v2(db) }

        let walOnlyMsgId = "aaaa1111-0003-4111-8111-111111111111"
        let ts = latestSeededMessageCreation.addingTimeInterval(10).timeIntervalSince1970
        let insertSQL = """
        PRAGMA wal_autocheckpoint = 0;
        INSERT INTO "Message" ("objectId", "deviceId", "conversationId", "creation", "modified", "role", "thinkingDuration", "reasoningContent", "isThinkingFold", "document", "webSearchStatus", "toolStatus", "removed")
        VALUES ('\(walOnlyMsgId)', 'dev-wal', '\(convPrimaryId)', \(ts), \(ts), 'assistant', 0, '', 0, 'Uncheckpointed WAL reply prism-wal-only-99', X'', X'', 0);
        """
        var errmsg: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(db, insertSQL, nil, nil, &errmsg)
        if execRC != SQLITE_OK {
            let msg = errmsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errmsg { sqlite3_free(errmsg) }
            throw NSError(domain: "DataAreaLegacySQLiteSwitchTests", code: Int(execRC), userInfo: [NSLocalizedDescriptionKey: msg])
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        try fm.copyItem(at: workDB, to: destDir.appendingPathComponent("database.db"))
        let workWAL = URL(fileURLWithPath: workDB.path + "-wal")
        try fm.copyItem(at: workWAL, to: destDir.appendingPathComponent("database.db-wal"))
        let walSize = (try fm.attributesOfItem(atPath: destDir.appendingPathComponent("database.db-wal").path)[.size] as? NSNumber)?.intValue ?? 0
        #expect(walSize > 0, "seeded database.db-wal must be non-empty")

        return SeededIDs(
            convPrimaryId: convPrimaryId,
            convFallbackId: convFallbackId,
            primaryUserMsgId: primaryUserMsgId,
            primaryAssistantMsgId: primaryAssistantMsgId,
            fallbackUserMsgId: fallbackUserMsgId,
            cloudModelId: cloudModelId,
            mcpServerId: mcpServerId,
            templateId: templateId,
        )
    }

    private final class StaticPuller: LegacyCloudKitPulling, @unchecked Sendable {
        let result: LegacyCloudKitPullResult
        init(result: LegacyCloudKitPullResult) { self.result = result }
        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { result }
    }

    @MainActor
    private final class SwitchTestHarness {
        let previousContainer: AppEnvironment.Container?
        let origSwitch = ConversationSessionManager.usesConversationFile
        let origRootSource = FDConvSession.packageRootSource
        let origPrepare = ConversationManager.prepareDataAreaAtLaunch
        let origSyncEnabled = SyncSettings.isSyncEnabled
        let origGuide = ConversationManager.shouldShowGuideMessage
        let origModelSecrets = ModelManager.shared.secretStore
        let origMCPSecrets = MCPService.shared.secretStore
        let origMCPFactory = MCPService.shared.connectionFactory
        let origDefaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
        let origForbids = DataAreaQueue.forbidsMainThreadWaits
        let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        init(legacyReader: LegacySQLiteReader) {
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            ConversationSessionManager.usesConversationFile = { true }
            let container60 = AppEnvironment.Container.makeLiveForDataArea(
                legacyDatabase: legacyReader,
                isRunningTests: true,
            )
            previousContainer = AppEnvironment.swapForTesting(container60)
        }

        func configureSandbox(_ sandbox: Sandbox, secretStore: SecretStore, iCloud: Bool = false, syncEnabled: Bool = false) {
            let container = sandbox.container
            let directories = sandbox.directories
            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { enabled in
                DataAreaEnvironment(
                    ubiquityContainer: iCloud ? container : nil,
                    ubiquityIdentityToken: iCloud ? Sandbox.tokenA : nil,
                    syncEnabled: enabled,
                    isDebug: false,
                )
            }
            FDConvSession.packageRootSource = .init(
                resolve: { try FDConvDataArea.conversationsRoot(switchOn: true) },
                state: { FDConvDataArea.rootState(switchOn: true) },
            )
            ConversationManager.prepareDataAreaAtLaunch = { _ = try FDConvDataArea.prepare() }
            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            SyncSettings.setSyncEnabled(syncEnabled)

            DataAreaMigrationCoordinator.shared.configurationProvider = {
                var cfg = DataAreaMigrationOrchestrator.Configuration()
                cfg.skipLegacyCloudPull = true
                return cfg
            }
            DataAreaMigrationCoordinator.shared.cloudPullerFactory = { StaticPuller(result: .skipped) }
        }

        func restore() async {
            DataAreaQueue.forbidsMainThreadWaits = origForbids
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

            SyncSettings.setSyncEnabled(origSyncEnabled)
            ConversationManager.shouldShowGuideMessage = origGuide
            ConversationSessionManager.usesConversationFile = origSwitch
            FDConvSession.packageRootSource = origRootSource
            ConversationManager.prepareDataAreaAtLaunch = origPrepare
            ModelManager.shared.secretStore = origModelSecrets
            MCPService.shared.secretStore = origMCPSecrets
            MCPService.shared.connectionFactory = origMCPFactory
            ModelManager.ModelIdentifier.defaultModelForConversation = origDefaultModel
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate

            AppEnvironment.restoreForTesting(previousContainer)

            ConversationManager.shared.scanAll()
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }
    }

    // MARK: 1. Full 6.0 Lifecycle on Uncheckpointed WAL with 0 WCDB Opens

    @Test @MainActor
    func `6.0 startup, migration, overlays, fallback viewer, search, scripts, shortcuts, erase, and reset run with 0 WCDB opens`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("pr3-full-60-zero-wcdb") { sandbox in
            let legacyDir = try StorageUnitTestSupport.makeTempDir("PR3LegacyWAL")
            defer { try? FileManager.default.removeItem(at: legacyDir) }

            let ids = try Self.seedUncheckpointedWALLegacyDB(in: legacyDir)
            let dbFile = legacyDir.appendingPathComponent("database.db")
            let walFile = legacyDir.appendingPathComponent("database.db-wal")
            let dbHashBefore = try Self.sha256(of: dbFile)
            let walHashBefore = try Self.sha256(of: walFile)
            let entriesBefore = try FileManager.default.contentsOfDirectory(atPath: legacyDir.path).sorted()
            #expect(entriesBefore == ["database.db", "database.db-wal"])

            // Record WCDB open count BEFORE entering the 6.0 lifecycle!
            let wcdbOpensBefore = Storage.wcdbOpenCount
            let reader = LegacySQLiteReader(databaseDir: legacyDir)
            defer { reader.close() }

            let harness = SwitchTestHarness(legacyReader: reader)
            do {
                let backend = FakeKeychainBackend()
                let secretStore = SecretStore(backend: backend)
                harness.configureSandbox(sandbox, secretStore: secretStore)
                DataMaintenance.secretStore = secretStore

                #expect(AppEnvironment.current.existingStorage == nil, "6.0 container must not eagerly open WCDB Storage")
                #expect(legacyDB.hasLegacyDatabase == true)
                #expect(legacyDB.isReadOnly == true)
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                // Pre-Phase-1 small-file overlays read straight from LegacySQLiteReader (0 WCDB opens).
                ModelManager.shared.resetDataAreaState()
                MCPService.shared.resetDataAreaState()
                ChatTemplateManager.shared.resetDataAreaState()
                #expect(ModelManager.shared.scanCloudModelsInDataArea().contains { $0.objectId == ids.cloudModelId })
                #expect(ModelManager.shared.cloudModelInDataArea(identifier: ids.cloudModelId)?.name == "PR3 Legacy Model")
                #expect(MCPService.shared.allServersInDataArea().contains { $0.objectId == ids.mcpServerId })
                #expect(MCPService.shared.serverInDataArea(with: ids.mcpServerId)?.name == "PR3 Legacy MCP")
                #expect(ChatTemplateManager.shared.templates[ids.templateId]?.name == "PR3 Legacy Template")
                #expect(reader.usedSnapshotCopy == true, "uncheckpointed WAL must open via private temporary snapshot copy")
                let snapshotDirDuringOverlay = try #require(reader.activeSnapshotDirectoryURL)
                #expect(FileManager.default.fileExists(atPath: snapshotDirDuringOverlay.path))
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                // Start launch with first-upgrade confirmation + pause before Phase 2 + inject failure on fallback chat.
                let coordinator = DataAreaMigrationCoordinator.shared
                coordinator.pausesBeforePhase2ForTesting = true
                let failTargetLower = ids.convFallbackId.lowercased()
                let shouldFailFallback = OSAllocatedUnfairLock<Bool>(initialState: true)
                coordinator.itemFailureHook = { key in
                    if key.kind == .conversation, key.id.lowercased() == failTargetLower, shouldFailFallback.withLock({ $0 }) {
                        throw NSError(domain: "PR3Test", code: 42, userInfo: [NSLocalizedDescriptionKey: "Simulated failure"])
                    }
                }

                coordinator.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
                let reachedIntro = await FlowDownTestContext.waitUntil(timeout: .seconds(5)) {
                    coordinator.launchDecision.value == .intro && coordinator.isAwaitingFirstUpgradeConfirmation
                }
                #expect(reachedIntro, "MigrationFlow must detect legacy DB via LegacySQLiteReader and pause at intro")
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                coordinator.confirmFirstUpgradeMigration()
                await coordinator.waitForLaunchReady()

                // Phase 1 migrated all 3 small files + Keychain secrets before Phase 2 starts.
                #expect(secretStore.readModelSecret(for: ids.cloudModelId)?.token == "pr3-secret-token")
                #expect(secretStore.readMCPHeader(for: ids.mcpServerId) == "{\"Authorization\":\"Bearer pr3-mcp\"}")
                #expect(ChatTemplateManager.shared.templates[ids.templateId]?.name == "PR3 Legacy Template")

                // Pre-Phase-2 overlays: ConversationManager, Cmd+K, ConversationArchive, ScriptConversationAPI, Shortcuts
                // all read unmigrated legacy rows (including the WAL-only message!) via LegacySQLiteReader.
                let manager = ConversationManager.shared
                let primaryLower = ids.convPrimaryId.lowercased()
                let primaryConv = try #require(manager.conversations.value[primaryLower])
                #expect(primaryConv.title == "PR3 Primary WAL Chat")
                let overlaySearch = manager.searchConversations(query: "prism-wal-only-99")
                #expect(overlaySearch.map(\.conversation.id) == [primaryLower])
                let overlayTexts = ConversationArchive.chatMessageTextsAndAttachmentNames(
                    in: primaryLower,
                    includesReasoning: true,
                    hidesEmptyAndFailedReplies: true,
                )
                #expect(overlayTexts.messages.count == 3, "includes uncheckpointed WAL assistant reply")
                #expect(overlayTexts.attachmentNames[ids.primaryUserMsgId] == ["wal-brief.txt"])
                let overlayActivity = ConversationArchive.chatMessageActivity(hidesEmptyAndFailedReplies: true)
                #expect(overlayActivity[primaryLower]?.messageCount == 3)
                #expect(try ShortcutUtilities.latestReply(for: primaryConv) == "Uncheckpointed WAL reply prism-wal-only-99")
                let scriptReadJSON = try await Task.detached { () throws -> String in
                    let api = ScriptConversationAPI(currentID: nil)
                    let payload = try api.read([primaryLower, ["includeReasoning": true]])
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    return String(decoding: data, as: UTF8.self)
                }.value
                #expect(scriptReadJSON.contains("Uncheckpointed WAL reply prism-wal-only-99"))
                #expect(scriptReadJSON.contains("wal-brief.txt"))
                let queryEntities = try await ShortcutsEntities.ConversationQuery().suggestedEntities()
                #expect(queryEntities.contains { $0.id == primaryLower })
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                // Resume Phase 2: primary migrates cleanly; fallback conversation hits simulated failure.
                coordinator.resumePausedPhase2ForTesting()
                await coordinator.waitForBackgroundMigration()
                #expect(coordinator.failedItems.value.count == 1)
                #expect(coordinator.isFailedConversation(ids.convFallbackId))
                #expect(reader.isOpen == true, "reader stays available while a failed conversation remains")

                // Open the failed conversation: enters read-only migration fallback and loads messages & attachments via LegacySQLiteReader.
                let fallbackSession = ConversationSessionManager.shared.session(for: ids.convFallbackId.lowercased())
                await fallbackSession.waitUntilOpen()
                #expect(fallbackSession.isReadOnlyMigrationFallback == true)
                #expect(fallbackSession.messages.count == 1)
                #expect(fallbackSession.messages.first?.document == "Fallback message content stays readable")
                #expect(fallbackSession.attachments(for: ids.fallbackUserMsgId).map(\.name) == ["fallback-doc.md"])
                let ephemeralMsg = fallbackSession.appendNewMessage(role: .hint) { $0.update(\.document, to: "Read-only hint") }
                #expect(ephemeralMsg.conversationId == ids.convFallbackId.lowercased())
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                // Clear failure hook and retry: Phase 2 finishes with 0 failures -> coordinator closes LegacySQLiteReader
                // and removes the temporary WAL snapshot directory!
                shouldFailFallback.withLock { $0 = false }
                let retryResult = try await coordinator.retryFailedItems()
                #expect(retryResult.state.failedItems.isEmpty)
                #expect(retryResult.state.smallFilesCompleted && retryResult.state.conversationsCompleted)
                #expect(reader.isOpen == false, "LegacySQLiteReader must close once Phase 1 & Phase 2 finish with 0 failures")
                #expect(reader.activeSnapshotDirectoryURL == nil)
                #expect(!FileManager.default.fileExists(atPath: snapshotDirDuringOverlay.path), "temporary WAL snapshot folder must be cleaned up on close")

                // Late confirmFirstUpgradeMigration() after completion must never regress `.completed` back to `.smallFiles`.
                let reachedCompleted = await FlowDownTestContext.waitUntil(timeout: .seconds(2)) {
                    coordinator.progress.value.phase == .completed
                }
                #expect(reachedCompleted)
                coordinator.confirmFirstUpgradeMigration()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                #expect(coordinator.progress.value.phase == .completed)
                #expect(coordinator.uiSnapshot.value.progress.phase == .completed)

                // Verify migrated `.fdconv` contains the uncheckpointed WAL reply!
                let primarySession = ConversationSessionManager.shared.session(for: primaryLower)
                await primarySession.waitUntilOpen()
                #expect(primarySession.messages.contains { $0.document == "Uncheckpointed WAL reply prism-wal-only-99" })

                // Verify original Objects.db + -wal SHA-256 are 100% untouched with 0 -shm created!
                #expect(try Self.sha256(of: dbFile) == dbHashBefore)
                #expect(try Self.sha256(of: walFile) == walHashBefore)
                #expect(try FileManager.default.contentsOfDirectory(atPath: legacyDir.path).sorted() == ["database.db", "database.db-wal"])
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                // DataMaintenance.eraseAllData collects active legacy IDs via LegacySQLiteReader, writes deletion markers,
                // closes the reader again, and leaves Objects.db + -wal 100% untouched with 0 WCDB opens.
                try await DataMaintenance.eraseAllData()
                #expect(reader.isOpen == false)
                #expect(manager.conversations.value.isEmpty)
                #expect(try Self.sha256(of: dbFile) == dbHashBefore)
                #expect(try Self.sha256(of: walFile) == walHashBefore)
                #expect(try FileManager.default.contentsOfDirectory(atPath: legacyDir.path).sorted() == ["database.db", "database.db-wal"])
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                // DataMaintenance.deleteICloudData wipes 6.0 iCloud Drive + Keychain and NEVER touches 5.x CloudKit zone.
                let fakeICloudRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
                try FileManager.default.createDirectory(at: fakeICloudRoot, withIntermediateDirectories: true)
                let legacyZoneDeleted = OSAllocatedUnfairLock<Bool>(initialState: false)
                DataMaintenance.iCloudAreaRootProvider = { fakeICloudRoot }
                DataMaintenance.legacyCloudKitDeleteHandler = { _ in legacyZoneDeleted.withLock { $0 = true } }
                try await DataMaintenance.deleteICloudData(timeout: .seconds(5))
                #expect(legacyZoneDeleted.withLock { $0 } == false, "PR #512 guarantee: 6.0 deleteICloudData must NEVER touch 5.x FlowDownSync zone")
                #expect(!FileManager.default.fileExists(atPath: fakeICloudRoot.path))
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)

                // Re-open reader via a quick query so we prove DataMaintenance.reset() closes it and cleans the WAL snapshot!
                _ = reader.conversationList()
                #expect(reader.isOpen == true)
                let snapshotBeforeReset = try #require(reader.activeSnapshotDirectoryURL)
                #expect(FileManager.default.fileExists(atPath: snapshotBeforeReset.path))

                let resetSandbox = try StorageUnitTestSupport.makeTempDir("PR3ResetSandbox")
                defer { try? FileManager.default.removeItem(at: resetSandbox) }
                let resetDocs = resetSandbox.appendingPathComponent("Documents", isDirectory: true)
                let resetLib = resetSandbox.appendingPathComponent("Library", isDirectory: true)
                let resetTmp = resetSandbox.appendingPathComponent("tmp", isDirectory: true)
                let resetDB = resetDocs.appendingPathComponent("Objects.db", isDirectory: true)
                try FileManager.default.createDirectory(at: resetDB, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: resetLib, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: resetTmp, withIntermediateDirectories: true)
                let (resetDefaults, resetSuite) = try StorageUnitTestSupport.makeDefaults("PR3Reset")
                defer { resetDefaults.removePersistentDomain(forName: resetSuite) }

                let resetCallbackInvoked = OSAllocatedUnfairLock<Bool>(initialState: false)
                let terminated = OSAllocatedUnfairLock<Bool>(initialState: false)
                DataMaintenance.resetTargetsProvider = {
                    DataMaintenance.ResetTargets(
                        documents: [resetDocs],
                        library: [resetLib],
                        temporary: resetTmp,
                        databaseDir: resetDB,
                        defaults: resetDefaults,
                        domain: resetSuite,
                        cleanCaches: {},
                        sdbReset: {
                            resetCallbackInvoked.withLock { $0 = true }
                            try? FileManager.default.removeItem(at: resetDB)
                        },
                    )
                }
                DataMaintenance.terminationHandler = { terminated.withLock { $0 = true } }
                await DataMaintenance.reset()
                #expect(reader.isOpen == false, "DataMaintenance.reset() must close LegacySQLiteReader")
                #expect(!FileManager.default.fileExists(atPath: snapshotBeforeReset.path), "reset() must remove active WAL snapshot")
                #expect(resetCallbackInvoked.withLock { $0 } == true)
                #expect(terminated.withLock { $0 } == true)
                #expect(!FileManager.default.fileExists(atPath: resetDB.path))

                // Final hard invariant: ZERO WCDB opens across the entire 6.0 lifecycle!
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)
                #expect(AppEnvironment.current.existingStorage == nil)

                await harness.restore()
            } catch {
                await harness.restore()
                throw error
            }
        }
    }

    // MARK: 2. Fresh 6.0 Install Creates 0 Objects.db Files & 0 WCDB Opens

    @Test @MainActor
    func `fresh 6.0 install creates zero Objects.db files or folders and opens zero WCDB handles`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("pr3-fresh-install") { sandbox in
            let absentDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PR3AbsentObjects-\(UUID().uuidString).db", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: absentDir) }
            #expect(!FileManager.default.fileExists(atPath: absentDir.path))

            let wcdbOpensBefore = Storage.wcdbOpenCount
            let reader = LegacySQLiteReader(databaseDir: absentDir)
            defer { reader.close() }

            let harness = SwitchTestHarness(legacyReader: reader)
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                #expect(legacyDB.hasLegacyDatabase == false)
                #expect(reader.isOpen == false)

                let coordinator = DataAreaMigrationCoordinator.shared
                coordinator.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
                await coordinator.waitForBackgroundMigration()

                #expect(coordinator.launchDecision.value == .notNeeded)
                #expect(!FileManager.default.fileExists(atPath: absentDir.path), "fresh 6.0 install must create 0 Objects.db files/folders")
                #expect(reader.isOpen == false)

                let conv = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Fresh 6.0 Chat")
                    $0.update(\.shouldAutoRename, to: false)
                }
                let session = ConversationSessionManager.shared.session(for: conv.id)
                await session.waitUntilOpen()
                session.appendNewMessage(role: .user) { $0.update(\.document, to: "Zero WCDB fresh message") }
                session.save()
                try await DataAreaQueue.conversation(conv.id).perform {}

                let hits = ConversationManager.shared.searchConversations(query: "Zero WCDB fresh")
                #expect(hits.map(\.conversation.id) == [conv.id])
                let convId = conv.id
                let scriptReadJSON = try await Task.detached { () throws -> String in
                    let api = ScriptConversationAPI(currentID: nil)
                    let payload = try api.read([convId])
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    return String(decoding: data, as: UTF8.self)
                }.value
                #expect(scriptReadJSON.contains("Zero WCDB fresh message"))

                #expect(!FileManager.default.fileExists(atPath: absentDir.path))
                #expect(Storage.wcdbOpenCount == wcdbOpensBefore)
                #expect(AppEnvironment.current.existingStorage == nil)

                await harness.restore()
            } catch {
                await harness.restore()
                throw error
            }
        }
    }

    // MARK: 3. SyncSettings & LegacyCloudKitPuller Decoupling

    @Test @MainActor
    func `SyncSettings and LegacyCloudKitPuller work with exact 5.x key and zero WCDB opens`() throws {
        let orig = UserDefaults.standard.object(forKey: SyncSettings.syncEnabledDefaultsKey)
        defer {
            if let orig {
                UserDefaults.standard.set(orig, forKey: SyncSettings.syncEnabledDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SyncSettings.syncEnabledDefaultsKey)
            }
        }

        let wcdbOpensBefore = Storage.wcdbOpenCount
        #expect(SyncSettings.syncEnabledDefaultsKey == "com.flowdown.storage.sync.manually.enabled")
        #expect(SyncEngine.syncEnabledDefaultsKey == SyncSettings.syncEnabledDefaultsKey)
        #expect(SyncSettings.retiredTables == ["Memory"])

        SyncSettings.setSyncEnabled(true)
        #expect(UserDefaults.standard.bool(forKey: "com.flowdown.storage.sync.manually.enabled") == true)
        #expect(SyncEngine.isSyncEnabled == true)
        SyncSettings.setSyncEnabled(false)
        #expect(SyncEngine.isSyncEnabled == false)

        let remoteConv = Conversation(deviceId: "other-device")
        remoteConv.update(\.title, to: "Decoupled Pull Chat")
        let record = try SyncTestEnv.serverRecord(for: remoteConv, tableName: Conversation.tableName)
        let delta = LegacyCloudKitRecordDecoder.decode(
            records: [record],
            deletedRecordNames: ["conv-del:Conversation", "mem-del:Memory"],
        )
        #expect(delta.conversations.map(\.objectId) == [remoteConv.objectId])
        #expect(delta.deletedRecordKeys == [LegacyDeletedRecordKey(tableName: "Conversation", objectId: "conv-del")])
        #expect(Storage.wcdbOpenCount == wcdbOpensBefore)
    }

    // MARK: 4. 5.x Switch-OFF Rollback Path Remains Intact

    @Test @MainActor
    func `5.x switch-off rollback path remains default and functional`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        #expect(KWWKPathSwitch.defaultValue == false, "KWWKPathSwitch.defaultValue must remain false in PR 3")

        let origSwitch = ConversationSessionManager.usesConversationFile
        let origGuide = ConversationManager.shouldShowGuideMessage
        ConversationSessionManager.usesConversationFile = { false }
        ConversationManager.shouldShowGuideMessage = false
        defer {
            ConversationSessionManager.usesConversationFile = origSwitch
            ConversationManager.shouldShowGuideMessage = origGuide
            ConversationManager.shared.scanAll()
        }

        let conv = ConversationManager.shared.createNewConversation { $0.update(\.title, to: "5.x Rollback Check") }
        defer { ConversationManager.shared.deleteConversation(identifier: conv.id) }
        #expect(sdb.conversationWith(identifier: conv.id)?.title == "5.x Rollback Check")

        let session = ConversationSessionManager.shared.session(for: conv.id)
        #expect(session.engine == nil)
        session.appendNewMessage(role: .user) { $0.update(\.document, to: "Rollback 5.x text") }
        session.save()
        #expect(ConversationArchive.chatMessages(in: conv.id).contains { $0.document == "Rollback 5.x text" })
        #expect(ConversationManager.shared.searchConversations(query: "Rollback 5.x text").contains { $0.conversation.id == conv.id })
    }
}
