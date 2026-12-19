import CloudKit
import Combine
import CryptoKit
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit
import WCDBSwift

/// Step 3, commit 8.1 regression tests for Ato 5846 review (`review-c8-ato-5846.md`):
/// 1. H1: Read-only legacy `Objects.db` / `.unavailable` data area NEVER falls back to writable `sdb`:
///    - `FDConvSession.openOnQueue` never returns `.todaysPath` when `storage.isReadOnly`, `rootState() == .unavailable`,
///      or `root` is inside a registered data area (legacy conversation -> `.readOnlyMigrationFallback`, new -> `.unavailable`).
///    - `ConversationManager.createNewConversation` returns a non-persisted placeholder without hitting `preconditionFailure`
///      and writes zero SQL to `sdb`; `editConversation`, `duplicateConversation`, `deleteConversation`, and all 3 small-file
///      managers (`ModelManager`, `MCPService`, `ChatTemplateManager`) write zero SQL to `sdb` under `.unavailable`.
/// 2. M1 + L1: 6.0 hides "Try Recovering Database" in `DataControlController`, `DataMaintenance.recoverDatabase` neither
///    writes the scheduled recovery key nor terminates on 6.0 / read-only `Storage` (preserving 5.x switch-off behavior),
///    and `isBenignLegacyCloudKitDeleteError` accepts `.badContainer` and `.accountTemporarilyUnavailable`.
/// 3. M2: Older 5.x (V4, missing `ChatTemplateRecord` and `ConversationSummary` tables) migrates cleanly under read-only
///    mode with byte-for-byte unchanged `database.db`, while genuinely corrupt `database.db` files still throw explicit errors.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaCloudKitRemovalReviewFixesTests {
    typealias Sandbox = DataAreaSandbox
    typealias F = DataAreaFixtures

    private static let baseDate = Date(timeIntervalSince1970: 1_765_900_000)

    private static func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    private final class AppReviewHarness {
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
        let origRecoveryProvider = SettingController.SettingContent.DataControlController.databaseRecoveryProvider

        init() {
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            ConversationManager.shouldShowGuideMessage = false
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
            SettingController.SettingContent.DataControlController.databaseRecoveryProvider = origRecoveryProvider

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

    // MARK: 1. H1 — Read-Only DB & Unavailable Data Area Never Fall Back To Writable `sdb`

    @Test @MainActor
    func `openOnQueue never returns todaysPath on read-only Storage or registered data area when open or package creation fails`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c81-h1-open-on-queue") { sandbox in
            let harness = AppReviewHarness()
            let seedDir = try StorageUnitTestSupport.makeTempDir("C81H1Seed")
            let roDir = try StorageUnitTestSupport.makeTempDir("C81H1RO")
            defer {
                try? FileManager.default.removeItem(at: seedDir)
                try? FileManager.default.removeItem(at: roDir)
            }

            do {
                let legacyConvId: String
                do {
                    let seed = try Storage.makeForTesting(name: "C81H1Seed", databaseDir: seedDir)
                    defer { seed.closeForTesting() }
                    let conv = seed.conversationMake { $0.update(\.title, to: "Legacy Chat") }
                    _ = seed.makeMessage(with: conv.id) {
                        $0.update(\.role, to: .user)
                        $0.update(\.document, to: "Legacy question")
                    }
                    legacyConvId = conv.id
                }
                try SQLiteProbe.execute(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], in: seedDir)
                let targetFile = roDir.appendingPathComponent("database.db")
                try FileManager.default.copyItem(at: seedDir.appendingPathComponent("database.db"), to: targetFile)
                let beforeHash = try Self.sha256(of: targetFile)

                let readOnlyStorage = try Storage.makeForTesting(name: "C81H1RO", databaseDir: roDir, readOnly: true)
                defer { readOnlyStorage.closeForTesting() }

                ConversationSessionManager.usesConversationFile = { true }

                // Case A: `packageRoot()` throws while `storage.isReadOnly == true` (even if `rootState` is not `.unavailable`).
                FDConvSession.packageRootSource = .init(
                    resolve: { throw CocoaError(.fileNoSuchFile) },
                    state: { .unavailable },
                )
                let legacyOpenUnavailable = FDConvSession.openOnQueue(
                    conversationId: legacyConvId,
                    creation: Self.baseDate,
                    packageRelativePath: nil,
                    storage: readOnlyStorage,
                    localModels: [:],
                )
                let isLegacyReadOnlyFallbackA: Bool = if case .readOnlyMigrationFallback = legacyOpenUnavailable { true } else { false }
                #expect(isLegacyReadOnlyFallbackA, "legacy conversation must open as readOnlyMigrationFallback, never todaysPath")

                let brandNewId = F.newId()
                let newOpenUnavailable = FDConvSession.openOnQueue(
                    conversationId: brandNewId,
                    creation: Self.baseDate,
                    packageRelativePath: nil,
                    storage: readOnlyStorage,
                    localModels: [:],
                )
                let isNewUnavailableA: Bool = if case .unavailable = newOpenUnavailable { true } else { false }
                #expect(isNewUnavailableA, "brand-new conversation must open as unavailable, never todaysPath")

                // Case B: Registered data area where creating a new `.fdconv` package fails (e.g., regular file blocks `Conversations/`).
                let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
                let area = setup.area
                let blockedRoot = area.conversationsURL
                // Replace `Conversations/` directory with a regular file so `FDConvStore.open` cannot create a package.
                try FileManager.default.removeItem(at: blockedRoot)
                try Data("blocker".utf8).write(to: blockedRoot)

                FDConvSession.packageRootSource = .init(
                    resolve: { blockedRoot },
                    state: { .ready(blockedRoot) },
                )
                let legacyOpenBlocked = FDConvSession.openOnQueue(
                    conversationId: legacyConvId,
                    creation: Self.baseDate,
                    packageRelativePath: nil,
                    storage: readOnlyStorage,
                    localModels: [:],
                )
                let isLegacyReadOnlyFallbackB: Bool = if case .readOnlyMigrationFallback = legacyOpenBlocked { true } else { false }
                #expect(isLegacyReadOnlyFallbackB, "legacy conversation failing package creation in data area must open read-only, never todaysPath")

                let newOpenBlocked = FDConvSession.openOnQueue(
                    conversationId: F.newId(),
                    creation: Self.baseDate,
                    packageRelativePath: nil,
                    storage: readOnlyStorage,
                    localModels: [:],
                )
                let isNewUnavailableB: Bool = if case .unavailable = newOpenBlocked { true } else { false }
                #expect(isNewUnavailableB, "new conversation failing package creation in data area must open unavailable, never todaysPath")

                // Even with writable `sdb`, a registered data area MUST NOT fall back to `.todaysPath` on package creation failure.
                let newOpenWritableInDataArea = FDConvSession.openOnQueue(
                    conversationId: F.newId(),
                    creation: Self.baseDate,
                    packageRelativePath: nil,
                    storage: sdb,
                    localModels: [:],
                )
                let isNewUnavailableC: Bool = if case .unavailable = newOpenWritableInDataArea { true } else { false }
                #expect(isNewUnavailableC, "registered data area must refuse todaysPath even if host storage is writable")

                // Case C: Non-registered folder blocked by a regular file while `storage.isReadOnly == true` directly hits
                // the `FDConvStore.open` catch guard (legacy -> `.readOnlyMigrationFallback`, new -> `.unavailable`).
                let nonAreaBlocker = FileManager.default.temporaryDirectory
                    .appendingPathComponent("c81-non-area-blocker-\(UUID().uuidString)", isDirectory: false)
                try Data("blocker".utf8).write(to: nonAreaBlocker)
                defer { try? FileManager.default.removeItem(at: nonAreaBlocker) }
                FDConvSession.packageRootSource = .init(
                    resolve: { nonAreaBlocker },
                    state: { .ready(nonAreaBlocker) },
                )
                let legacyOpenReadOnlyDirect = FDConvSession.openOnQueue(
                    conversationId: legacyConvId,
                    creation: Self.baseDate,
                    packageRelativePath: nil,
                    storage: readOnlyStorage,
                    localModels: [:],
                )
                let isLegacyReadOnlyFallbackC: Bool = if case .readOnlyMigrationFallback = legacyOpenReadOnlyDirect { true } else { false }
                #expect(isLegacyReadOnlyFallbackC, "read-only Storage failing FDConvStore.open must return readOnlyMigrationFallback for legacy chat")

                let newOpenReadOnlyDirect = FDConvSession.openOnQueue(
                    conversationId: F.newId(),
                    creation: Self.baseDate,
                    packageRelativePath: nil,
                    storage: readOnlyStorage,
                    localModels: [:],
                )
                let isNewUnavailableD: Bool = if case .unavailable = newOpenReadOnlyDirect { true } else { false }
                #expect(isNewUnavailableD, "read-only Storage failing FDConvStore.open must return unavailable for new chat")

                // Restore directory so sandbox cleanup succeeds cleanly.
                try FileManager.default.removeItem(at: blockedRoot)
                try FileManager.default.createDirectory(at: blockedRoot, withIntermediateDirectories: true)

                // Legacy `Objects.db` remained byte-for-byte unchanged throughout.
                #expect(try Self.sha256(of: targetFile) == beforeHash)
                await harness.restore()
            } catch {
                await harness.restore()
                throw error
            }
        }
    }

    @Test @MainActor
    func `unavailable 6.0 data area never falls back to writable sdb across conversations, models, MCP, or templates`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let harness = AppReviewHarness()

        // Seed existing legacy rows in host `sdb` so we can prove edit/remove/scan/dirty-repair never mutate them.
        let seededConv = sdb.conversationMake { $0.update(\.title, to: "Existing Legacy Chat") }
        let seededModel = CloudModel(
            deviceId: Storage.deviceId,
            model_identifier: "legacy-model",
            endpoint: "https://api.example.invalid/v1/chat/completions",
            token: "tok",
            name: "Existing Legacy Model",
        )
        try sdb.cloudModelPut(seededModel)
        let seededMCP = sdb.modelContextServerMake {
            $0.update(\.name, to: "Existing Legacy MCP")
            $0.update(\.endpoint, to: "https://mcp.example.invalid")
        }
        let seededTemplateId = UUID()
        let seededTemplate = ChatTemplateRecord(
            deviceId: Storage.deviceId,
            objectId: seededTemplateId.uuidString,
            name: "Existing Legacy Template",
            prompt: "Be helpful.",
            sortIndex: 0,
        )
        sdb.templateSave(record: seededTemplate)

        defer {
            sdb.conversationRemove(conversationWith: seededConv.id)
            sdb.cloudModelRemove(identifier: seededModel.objectId)
            sdb.modelContextServerRemove(identifier: seededMCP.objectId)
            sdb.templateMarkDelete(identifier: seededTemplateId.uuidString)
        }

        do {
            let fakeSecrets = SecretStore(backend: FakeKeychainBackend())
            DataMaintenance.secretStore = fakeSecrets
            ModelManager.shared.secretStore = fakeSecrets
            MCPService.shared.secretStore = fakeSecrets
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }

            // Put 6.0 into `.unavailable` data area state (no active area, switch ON).
            await SmallFilesCoordinator.shared.deactivate()
            FDConvDataArea.resetForTesting()
            ConversationSessionManager.usesConversationFile = { true }
            FDConvSession.packageRootSource = .init(
                resolve: { throw CocoaError(.fileNoSuchFile) },
                state: { .unavailable },
            )

            #expect(ConversationManager.shared.isDataAreaUnavailableOrReadOnlyDB)
            #expect(ModelManager.shared.usesDataAreaForCloudModels)
            #expect(MCPService.shared.usesDataAreaForMCP)
            #expect(ChatTemplateManager.shared.usesDataAreaForTemplates)

            let convIdsBefore = Set(sdb.conversationList().map(\.id))
            let modelIdsBefore = Set(sdb.cloudModelList().map(\.objectId))
            let mcpIdsBefore = Set(sdb.modelContextServerList().map(\.objectId))
            let templateIdsBefore = Set(sdb.templateList().map(\.objectId))

            // 1. ConversationManager: create/edit/duplicate/delete write zero SQL to `sdb` and never crash.
            let placeholder = ConversationManager.shared.createNewConversation {
                $0.update(\.title, to: "Should Not Persist To DB")
            }
            #expect(placeholder.title == "Should Not Persist To DB")
            #expect(sdb.conversationWith(identifier: placeholder.id) == nil)
            #expect(Set(sdb.conversationList().map(\.id)) == convIdsBefore)

            ConversationManager.shared.editConversation(identifier: seededConv.id) {
                $0.update(\.title, to: "Mutated Title")
            }
            #expect(sdb.conversationWith(identifier: seededConv.id)?.title == "Existing Legacy Chat")

            #expect(ConversationManager.shared.duplicateConversation(identifier: seededConv.id) == nil)
            #expect(Set(sdb.conversationList().map(\.id)) == convIdsBefore)

            ConversationManager.shared.deleteConversation(identifier: seededConv.id)
            #expect(sdb.conversationWith(identifier: seededConv.id) != nil)

            // 2. ModelManager: insert/edit/remove/import write zero SQL to `sdb`.
            let newModel = CloudModel(
                deviceId: Storage.deviceId,
                model_identifier: "new-blocked-model",
                endpoint: "https://blocked.example.invalid/v1/chat/completions",
                name: "Blocked Model",
            )
            ModelManager.shared.insertCloudModel(newModel)
            ModelManager.shared.editCloudModel(identifier: seededModel.objectId) {
                $0.update(\.name, to: "Mutated Model")
            }
            ModelManager.shared.removeCloudModel(identifier: seededModel.objectId)
            #expect(Set(sdb.cloudModelList().map(\.objectId)) == modelIdsBefore)
            #expect(sdb.cloudModel(with: seededModel.objectId)?.name == "Existing Legacy Model")

            let tmpImport = FileManager.default.temporaryDirectory.appendingPathComponent("c81-model-\(UUID().uuidString).fdmodel")
            defer { try? FileManager.default.removeItem(at: tmpImport) }
            try PropertyListEncoder().encode(newModel).write(to: tmpImport)
            var modelImportThrew = false
            do {
                _ = try ModelManager.shared.importCloudModel(at: tmpImport)
            } catch {
                modelImportThrew = true
            }
            #expect(modelImportThrew)
            #expect(Set(sdb.cloudModelList().map(\.objectId)) == modelIdsBefore)

            // 3. MCPService: create/insert/edit/remove/import write zero SQL to `sdb`.
            let createdMCP = MCPService.shared.create {
                $0.update(\.name, to: "Blocked MCP")
                $0.update(\.endpoint, to: "https://blocked-mcp.example.invalid")
            }
            MCPService.shared.insert(createdMCP)
            MCPService.shared.edit(identifier: seededMCP.objectId) {
                $0.update(\.name, to: "Mutated MCP")
            }
            MCPService.shared.remove(seededMCP.objectId)
            #expect(Set(sdb.modelContextServerList().map(\.objectId)) == mcpIdsBefore)
            #expect(sdb.modelContextServerWith(seededMCP.objectId)?.name == "Existing Legacy MCP")

            let mcpData = try PropertyListEncoder().encode(createdMCP)
            var mcpImportThrew = false
            do {
                _ = try MCPService.shared.importServer(from: mcpData)
            } catch {
                mcpImportThrew = true
            }
            #expect(mcpImportThrew)
            #expect(Set(sdb.modelContextServerList().map(\.objectId)) == mcpIdsBefore)

            // 4. ChatTemplateManager: add/update/remove/reorder write zero SQL to `sdb`.
            let newTemplate = ChatTemplate(name: "Blocked Template", prompt: "Never saved.")
            ChatTemplateManager.shared.addTemplate(newTemplate)
            let updatedTemplate = ChatTemplate(id: seededTemplateId, name: "Mutated Template", prompt: "Mutated.")
            ChatTemplateManager.shared.update(updatedTemplate)
            ChatTemplateManager.shared.remove(for: seededTemplateId)
            ChatTemplateManager.shared.reorderTemplates([seededTemplateId])
            #expect(Set(sdb.templateList().map(\.objectId)) == templateIdsBefore)
            #expect(sdb.template(with: seededTemplateId.uuidString)?.name == "Existing Legacy Template")

            await harness.restore()
        } catch {
            await harness.restore()
            throw error
        }
    }

    // MARK: 2. M1 + L1 — Hide "Try Recovering Database", Guard `recoverDatabase`, and Benign CloudKit Codes

    @Test @MainActor
    func `6.0 hides Try Recovering Database and blocks recoverDatabase while 5.x preserves recovery and L1 error codes are benign`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let harness = AppReviewHarness()
        let docsDir = try StorageUnitTestSupport.makeTempDir("C81M1Docs")
        let roDir = try StorageUnitTestSupport.makeTempDir("C81M1RO")
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("C81M1Recovery")
        defer {
            try? FileManager.default.removeItem(at: docsDir)
            try? FileManager.default.removeItem(at: roDir)
            defaults.removePersistentDomain(forName: suite)
        }

        do {
            let recoveryDir = docsDir.appendingPathComponent("Objects+Recovery+1700000000.db", isDirectory: true)
            try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
            try Data("recovery-candidate".utf8).write(to: recoveryDir.appendingPathComponent("database.db"))

            let recovery = DatabaseRecovery(documentsDirectory: docsDir, baseName: "Objects", defaults: defaults)
            let candidate = try #require(recovery.candidates().first)
            SettingController.SettingContent.DataControlController.databaseRecoveryProvider = { recovery }

            let terminatedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            DataMaintenance.terminationHandler = {
                terminatedCount.withLock { $0 += 1 }
            }

            // 6.0 switch ON: DataControlController hides "Try Recovering Database" and `recoverDatabase` is a no-op.
            ConversationSessionManager.usesConversationFile = { true }
            let vc6 = SettingController.SettingContent.DataControlController()
            vc6.loadViewIfNeeded()
            #expect(vc6.importDatabaseRow == nil)
            #expect(vc6.recoverDatabaseRow == nil)

            await DataMaintenance.recoverDatabase(from: candidate, recovery: recovery)
            #expect(recovery.scheduledName == nil)
            #expect(terminatedCount.withLock { $0 } == 0)

            // Even with switch OFF, a read-only `Storage` still refuses `recoverDatabase`.
            ConversationSessionManager.usesConversationFile = { false }
            let roStorage = try Storage.makeForTesting(name: "C81M1RO", databaseDir: roDir, readOnly: true)
            defer { roStorage.closeForTesting() }
            await DataMaintenance.recoverDatabase(from: candidate, recovery: recovery, storage: roStorage)
            #expect(recovery.scheduledName == nil)
            #expect(terminatedCount.withLock { $0 } == 0)

            // 5.x switch OFF with writable `sdb`: DataControlController shows recovery row and `recoverDatabase` works.
            let vc5 = SettingController.SettingContent.DataControlController()
            vc5.loadViewIfNeeded()
            #expect(vc5.importDatabaseRow != nil)
            #expect(vc5.recoverDatabaseRow != nil)

            await DataMaintenance.recoverDatabase(from: candidate, recovery: recovery)
            #expect(recovery.scheduledName == "Objects+Recovery+1700000000.db")
            #expect(terminatedCount.withLock { $0 } == 1)

            // L1: `.badContainer` and `.accountTemporarilyUnavailable` (including inside `.partialFailure`) are benign.
            #expect(DataMaintenance.isBenignLegacyCloudKitDeleteError(CKError(.badContainer)))
            #expect(DataMaintenance.isBenignLegacyCloudKitDeleteError(CKError(.accountTemporarilyUnavailable)))
            let partialBenign = CKError(
                .partialFailure,
                userInfo: [
                    CKPartialErrorsByItemIDKey: [
                        LegacyCloudKitPuller.zoneID: CKError(.accountTemporarilyUnavailable),
                    ],
                ],
            )
            #expect(DataMaintenance.isBenignLegacyCloudKitDeleteError(partialBenign))
            #expect(!DataMaintenance.isBenignLegacyCloudKitDeleteError(CKError(.networkFailure)))

            await harness.restore()
        } catch {
            await harness.restore()
            throw error
        }
    }

    // MARK: 3. M2 — Older 5.x (V4) Read-Only Migration Succeeds While Corrupt DB Still Throws

    @Test
    func `read-only V4 database missing ChatTemplate and ConversationSummary migrates cleanly while corrupt database still throws`() async throws {
        try await Sandbox.withAsync("c81-m2-v4-and-corrupt") { sandbox in
            let v4SeedDir = try StorageUnitTestSupport.makeTempDir("C81M2V4Seed")
            let v4RODir = try StorageUnitTestSupport.makeTempDir("C81M2V4RO")
            let corruptDir = try StorageUnitTestSupport.makeTempDir("C81M2Corrupt")
            defer {
                try? FileManager.default.removeItem(at: v4SeedDir)
                try? FileManager.default.removeItem(at: v4RODir)
                try? FileManager.default.removeItem(at: corruptDir)
            }

            // Build a genuine 5.x V4 database (no `ChatTemplate` table from V5 and no `ConversationSummary` table from V6).
            let migrationError = Storage.runMigrationsFromVersion0ForTesting(databaseDir: v4SeedDir, upTo: 4)
            #expect(migrationError == nil)

            let modelId = UUID().uuidString
            let mcpId = UUID().uuidString
            let convId = UUID().uuidString
            let msgId = UUID().uuidString
            do {
                let rawDB = Database(at: v4SeedDir.appendingPathComponent("database.db").path)
                defer { rawDB.close() }
                #expect(try !rawDB.isTableExists(ChatTemplateRecord.tableName))
                #expect(try !rawDB.isTableExists(ConversationSummary.tableName))

                let model = CloudModel(
                    deviceId: "v4-dev",
                    objectId: modelId,
                    model_identifier: "gpt-4o-mini",
                    creation: Self.baseDate,
                    endpoint: "https://v4.example.invalid/v1/chat/completions",
                    token: "v4-secret-token",
                    name: "V4 Model",
                )
                model.markModified(Self.baseDate)
                try rawDB.insert(model, intoTable: CloudModel.tableName)

                let mcp = ModelContextServer(
                    name: "V4 MCP",
                    endpoint: "https://v4-mcp.example.invalid",
                    header: "Authorization: Bearer v4-mcp-secret",
                )
                mcp.update(\.objectId, to: mcpId)
                mcp.update(\.creation, to: Self.baseDate)
                mcp.markModified(Self.baseDate)
                try rawDB.insert(mcp, intoTable: ModelContextServer.tableName)

                let conv = Conversation(deviceId: "v4-dev")
                conv.update(\.objectId, to: convId)
                conv.update(\.title, to: "V4 Chat")
                conv.update(\.creation, to: Self.baseDate)
                conv.markModified(Self.baseDate)
                try rawDB.insert(conv, intoTable: Conversation.tableName)

                let msg = Message(deviceId: "v4-dev")
                msg.update(\.objectId, to: msgId)
                msg.update(\.conversationId, to: convId)
                msg.update(\.role, to: .user)
                msg.update(\.document, to: "Hello from V4!")
                msg.update(\.creation, to: Self.baseDate.addingTimeInterval(5))
                msg.markModified(Self.baseDate.addingTimeInterval(5))
                try rawDB.insert(msg, intoTable: Message.tableName)
            }

            try SQLiteProbe.execute(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], in: v4SeedDir)
            let v4TargetFile = v4RODir.appendingPathComponent("database.db")
            try FileManager.default.copyItem(at: v4SeedDir.appendingPathComponent("database.db"), to: v4TargetFile)
            let beforeHash = try Self.sha256(of: v4TargetFile)

            do {
                let v4Storage = try Storage.makeForTesting(name: "V4RO", databaseDir: v4RODir, readOnly: true)
                defer { v4Storage.closeForTesting() }

                // Missing V5/V6/V7 tables return empty / nil cleanly without throwing.
                #expect(try !v4Storage.db.isTableExists(ChatTemplateRecord.tableName))
                #expect(try !v4Storage.db.isTableExists(ConversationSummary.tableName))
                #expect(try v4Storage.legacyAllChatTemplates().isEmpty)
                #expect(try v4Storage.getSummary(forConversation: convId) == nil)
                #expect(try v4Storage.getRecentSummaries().isEmpty)
                #expect(try v4Storage.syncDeferredDeletionList(tables: [Conversation.tableName]).isEmpty)

                // Export also succeeds cleanly on a V4 read-only database.
                let exportedDir = try v4Storage.exportDatabase().get()
                defer { try? FileManager.default.removeItem(at: exportedDir) }
                #expect(FileManager.default.fileExists(atPath: exportedDir.appendingPathComponent("database.db").path))

                // Full Phase 1 + Phase 2 migration succeeds cleanly against the read-only V4 database.
                let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                let orchestrator = DataAreaMigrationOrchestrator(
                    storage: v4Storage,
                    area: setup.area,
                    secretStore: secretStore,
                )
                var config = DataAreaMigrationOrchestrator.Configuration()
                config.skipLegacyCloudPull = true
                let result = try await orchestrator.run(configuration: config)
                #expect(!result.stoppedEarly)
                #expect(result.state.smallFilesCompleted)
                #expect(result.state.conversationsCompleted)
                #expect(result.smallFilesFailed == 0)
                #expect(result.conversationsFailed == 0)
                #expect(result.smallFilesMigrated == 2)
                #expect(result.conversationsMigrated == 1)
                #expect(secretStore.readModelSecret(for: modelId)?.token == "v4-secret-token")
                #expect(secretStore.readMCPHeader(for: mcpId) == "Authorization: Bearer v4-mcp-secret")

                let packages = FDConvStore.packages(root: setup.area.conversationsURL)
                #expect(packages.count == 1)
            }

            // V4 `database.db` stayed byte-for-byte identical with zero sidecars created.
            #expect(try Self.sha256(of: v4TargetFile) == beforeHash)
            #expect(try FileManager.default.contentsOfDirectory(atPath: v4RODir.path).sorted() == ["database.db"])

            // Part B: Genuinely corrupt `database.db` MUST throw on read-only queries (never silently return empty).
            let corruptFile = corruptDir.appendingPathComponent("database.db")
            try Data("corrupt-not-a-sqlite-database-header-0123456789".utf8).write(to: corruptFile)
            let corruptStorage = try Storage.makeForTesting(name: "CorruptRO", databaseDir: corruptDir, readOnly: true)
            defer { corruptStorage.closeForTesting() }

            func expectThrows(_ label: String, _ work: () throws -> Void) {
                var didThrow = false
                do { try work() } catch { didThrow = true }
                #expect(didThrow, "\(label) must throw on corrupt database.db")
            }

            expectThrows("legacyAllChatTemplates") { _ = try corruptStorage.legacyAllChatTemplates() }
            expectThrows("legacyAllConversationSummaries") { _ = try corruptStorage.legacyAllConversationSummaries() }
            expectThrows("legacyAllCloudModels") { _ = try corruptStorage.legacyAllCloudModels() }
            expectThrows("legacyAllMCPServers") { _ = try corruptStorage.legacyAllMCPServers() }
            expectThrows("legacyConversationIdentifiers") { _ = try corruptStorage.legacyConversationIdentifiers() }
            expectThrows("legacyConversationSnapshot") { _ = try corruptStorage.legacyConversationSnapshot(identifier: convId) }
            expectThrows("legacyModelLookup") { _ = try corruptStorage.legacyModelLookup() }
            expectThrows("getSummary") { _ = try corruptStorage.getSummary(forConversation: convId) }
            expectThrows("getRecentSummaries") { _ = try corruptStorage.getRecentSummaries() }
            expectThrows("conversationActiveIdentifiers") { _ = try corruptStorage.conversationActiveIdentifiers() }
            expectThrows("conversationIdentifiersByRemoval") { _ = try corruptStorage.conversationIdentifiersByRemoval() }

            // Part C: Dropping a core V1/V2 table (`Attachment` / `Message`) on a read-only database MUST still throw
            // rather than silently returning an empty list and causing partial migration loss.
            let missingCoreDir = try StorageUnitTestSupport.makeTempDir("C81M2MissingCore")
            defer { try? FileManager.default.removeItem(at: missingCoreDir) }
            try FileManager.default.copyItem(at: v4SeedDir.appendingPathComponent("database.db"), to: missingCoreDir.appendingPathComponent("database.db"))
            try SQLiteProbe.execute(["DROP TABLE Attachment"], in: missingCoreDir)
            let missingAttachmentStorage = try Storage.makeForTesting(name: "MissingAttRO", databaseDir: missingCoreDir, readOnly: true)
            defer { missingAttachmentStorage.closeForTesting() }
            expectThrows("legacyConversationSnapshot missing Attachment") {
                _ = try missingAttachmentStorage.legacyConversationSnapshot(identifier: convId)
            }
        }
    }
}
