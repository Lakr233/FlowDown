import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 7 (App-level migration orchestrator, launch sequencing, mid-migration actions, & upgrade UX tests):
/// 1. Phase 1 before Phase 2 (Ato Q4 #1) + retirement of temporary read-only legacy overlays once each phase completes
///    (Ato 5817 #2), leaving `Objects.db` intact on disk.
/// 2. Deduplicated conversation list merge (indexed + unmigrated DB) + subtle top progress bar in
///    `ConversationSelectionView` (auto-hides on completion with zero alert, zero middle dots, zero jargon).
/// 3. Mid-migration user actions on not-yet-migrated conversations (Ato Q4 #3 & Ato 5817 #3):
///    open, send (`doInfere`), rename/favorite/icon edit, and delete (tombstone written immediately, skipped by Phase 2)
///    all with zero writes to `Objects.db`.
/// 4. Failed conversation read-only fallback in `ChatView`: banner shown, composer disabled, send/submit refused with
///    zero `Objects.db` writes, while Plain Text and Markdown export both succeed.
/// 5. Settings `"Migrate Data"` (re-import) (idempotent, zero duplicates) + `"Items Not Updated"` / `"Try Again"`
///    (clears failure and restores writable `.fdconv` session) + 8-language compiled `.lproj` string audit.
/// 6. Zero main-thread waits under slowed I/O (`forbidsMainThreadWaits = true`, `coordinationDelay = 0.05`).
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaMigrationAppTests {
    typealias Sandbox = DataAreaSandbox
    typealias F = DataAreaFixtures
    typealias Script = FDConvSessionTests.Script

    private static let baseDate = Date(timeIntervalSince1970: 1_765_500_000)

    private static func allLabels(in view: UIView) -> [UILabel] {
        var result: [UILabel] = []
        if let label = view as? UILabel { result.append(label) }
        for sub in view.subviews {
            result.append(contentsOf: allLabels(in: sub))
        }
        return result
    }

    private final class MockPuller: LegacyCloudKitPulling, @unchecked Sendable {
        private let resultProvider: @Sendable () -> LegacyCloudKitPullResult
        private let calls = OSAllocatedUnfairLock(initialState: 0)

        var callCount: Int { calls.withLock { $0 } }

        init(result: @escaping @Sendable () -> LegacyCloudKitPullResult) {
            resultProvider = result
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            calls.withLock { $0 += 1 }
            return resultProvider()
        }
    }

    @MainActor
    private final class AppTestHarness {
        let origRootSource = FDConvSession.packageRootSource
        let origPrepare = ConversationManager.prepareDataAreaAtLaunch
        let origSyncEnabled = SyncSettings.isSyncEnabled
        let origGuide = ConversationManager.shouldShowGuideMessage
        let origModelSecrets = ModelManager.shared.secretStore
        let origMCPSecrets = MCPService.shared.secretStore
        let origMCPFactory = MCPService.shared.connectionFactory
        let origDefaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
        let origForbids = DataAreaQueue.forbidsMainThreadWaits
        let origDelay = DataAreaFiles.coordinationDelay
        let origSlowObserver = DataAreaQueue.slowMainThreadWaitObserver
        let origSlowThreshold = DataAreaQueue.slowMainThreadWait
        let origThreadProbe = DataAreaFiles.threadProbe
        let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        private var legacyDBDir: URL?
        private var legacyReader: LegacySQLiteReader?
        private var previousEnv: AppEnvironment.Container?
        private var hasSwappedEnv = false
        private var trackedChatViews: [ChatView] = []

        func track(_ chatView: ChatView) -> ChatView {
            trackedChatViews.append(chatView)
            return chatView
        }

        init() {
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        }

        @discardableResult
        func seedAndInstallLegacyDB(in sandbox: Sandbox, _ seed: (SQLiteTestSeeder) throws -> Void) throws -> URL {
            let dir = legacyDBDir ?? sandbox.folder.appendingPathComponent("LegacyDB-\(UUID().uuidString)", isDirectory: true)
            legacyDBDir = dir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            legacyReader?.close()
            do {
                let seeder = try SQLiteTestSeeder(databaseDir: dir)
                try seed(seeder)
                try seeder.checkpointAndClose()
            }
            let reader = LegacySQLiteReader(databaseDir: dir)
            legacyReader = reader
            let prev = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
            if !hasSwappedEnv {
                previousEnv = prev
                hasSwappedEnv = true
            }
            return dir
        }

        func configureSandbox(
            _ sandbox: Sandbox,
            secretStore: SecretStore,
            iCloud: Bool = false,
            syncEnabled: Bool = false,
            skipCloudPull: Bool = true,
            puller: (any LegacyCloudKitPulling)? = nil,
        ) {
            ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            ConversationManager.shared.files.reset()
            let container = sandbox.container
            let directories = sandbox.directories
            if !hasSwappedEnv {
                let emptyDir = sandbox.folder.appendingPathComponent("EmptyLegacyDB-\(UUID().uuidString)", isDirectory: true)
                let reader = LegacySQLiteReader(databaseDir: emptyDir)
                legacyReader = reader
                previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
                hasSwappedEnv = true
            }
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
                resolve: { try FDConvDataArea.conversationsRoot() },
                state: { FDConvDataArea.rootState() },
            )
            ConversationManager.prepareDataAreaAtLaunch = {
                _ = try FDConvDataArea.prepare()
            }
            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            DataMaintenance.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            SyncSettings.setSyncEnabled(syncEnabled)

            DataAreaMigrationCoordinator.shared.configurationProvider = {
                var cfg = DataAreaMigrationOrchestrator.Configuration()
                cfg.skipLegacyCloudPull = skipCloudPull
                return cfg
            }
            if let puller {
                DataAreaMigrationCoordinator.shared.cloudPullerFactory = { puller }
            } else {
                DataAreaMigrationCoordinator.shared.cloudPullerFactory = {
                    MockPuller { .completed(LegacyPullDelta()) }
                }
            }
        }

        func restore() async {
            for chatView in trackedChatViews {
                chatView.prepareForReuse()
                NSObject.cancelPreviousPerformRequests(withTarget: chatView)
                chatView.cancellables.removeAll()
            }
            trackedChatViews.removeAll()

            DataAreaFiles.coordinationDelay = origDelay
            DataAreaFiles.threadProbe = origThreadProbe
            DataAreaQueue.slowMainThreadWaitObserver = origSlowObserver
            DataAreaQueue.slowMainThreadWait = origSlowThreshold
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

            legacyReader?.close()
            legacyReader = nil
            if hasSwappedEnv {
                AppEnvironment.restoreForTesting(previousEnv)
                hasSwappedEnv = false
                previousEnv = nil
            }

            SyncSettings.setSyncEnabled(origSyncEnabled)
            ConversationManager.shouldShowGuideMessage = origGuide
            FDConvSession.packageRootSource = origRootSource
            ConversationManager.prepareDataAreaAtLaunch = origPrepare
            ModelManager.shared.secretStore = origModelSecrets
            MCPService.shared.secretStore = origMCPSecrets
            MCPService.shared.connectionFactory = origMCPFactory
            ModelManager.ModelIdentifier.defaultModelForConversation = origDefaultModel

            ConversationManager.shared.scanAll()
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }
    }

    // MARK: 1. Phase 1 Before Phase 2 & Overlay Retirement (Ato Q4 #1 + Ato 5817 #2)

    @Test @MainActor
    func `phase 1 small files and keys populate managers before list reveal, and overlays retire on completion`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-phase-order") { sandbox in
            let harness = AppTestHarness()
            do {
                let backend = FakeKeychainBackend()
                let secretStore = SecretStore(backend: backend)
                harness.configureSandbox(sandbox, secretStore: secretStore)

                // Seed legacy DB rows (model + key, MCP, template, and 2 conversations).
                let model = CloudModel(
                    deviceId: Storage.deviceId,
                    objectId: "11110000-1111-4111-8111-111111111111",
                    model_identifier: "gpt-4.1",
                    creation: Self.baseDate.addingTimeInterval(10),
                    endpoint: KWWKParity.endpoint,
                    token: "demo-phase1-token",
                    capabilities: [.tool, .visual],
                    name: "Phase 1 Default Model",
                    response_format: .chatCompletions,
                )
                let tpl = ChatTemplateRecord(
                    deviceId: Storage.deviceId,
                    objectId: "33330000-3333-4333-8333-333333333333",
                    name: "Phase 1 Template",
                    prompt: "Always respond concisely.",
                    sortIndex: 1,
                    creation: Self.baseDate.addingTimeInterval(20),
                )
                var mcpId = ""
                var conv1Id = ""
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    try legacy.insert(model)
                    let mcp = try legacy.modelContextServerMake {
                        $0.update(\.objectId, to: "22220000-2222-4222-8222-222222222222")
                        $0.update(\.name, to: "Phase 1 MCP")
                        $0.update(\.endpoint, to: "https://phase1-mcp.example.com/sse")
                    }
                    mcpId = mcp.id
                    try legacy.insert(tpl)

                    let conv1 = try legacy.conversationMake {
                        $0.update(\.objectId, to: "44440000-4444-4444-8444-444444444444")
                        $0.update(\.title, to: "Legacy Chat One")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
                    }
                    conv1Id = conv1.id
                    let msg1 = Message(deviceId: Storage.deviceId)
                    msg1.update(\.conversationId, to: conv1.id)
                    msg1.update(\.role, to: .user)
                    msg1.update(\.document, to: "Hello from legacy DB")
                    try legacy.insert(msg1)

                    _ = try legacy.conversationMake {
                        $0.update(\.objectId, to: "55550000-5555-4555-8555-555555555555")
                        $0.update(\.title, to: "Legacy Chat Two")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(200))
                    }
                }
                ModelManager.ModelIdentifier.defaultModelForConversation = model.id
                let capturedMcpId = mcpId

                // Observe right after Phase 1 + SmallFilesCoordinator.activate and BEFORE conversation list reveal!
                struct Phase1Check: Sendable {
                    let listStillLoading: Bool
                    let smallFilesDone: Bool
                    let modelPresent: Bool
                    let secretPresent: Bool
                    let mcpPresent: Bool
                    let templatePresent: Bool
                    let smallOverlayRetired: Bool
                }
                let captured = OSAllocatedUnfairLock<Phase1Check?>(initialState: nil)
                DataAreaMigrationCoordinator.shared.phase1DidCompleteObserver = { migrationState in
                    let area = FDConvDataArea.activeArea
                    let check = DispatchQueue.main.sync {
                        Phase1Check(
                            listStillLoading: ConversationManager.shared.isListingConversationFiles,
                            smallFilesDone: migrationState.smallFilesCompleted,
                            modelPresent: ModelManager.shared.cloudModels.value.contains { $0.id == model.id },
                            secretPresent: secretStore.readModelSecret(for: model.id)?.token == "demo-phase1-token",
                            mcpPresent: MCPService.shared.servers.value.contains { $0.id == capturedMcpId },
                            templatePresent: ChatTemplateManager.shared.templates[UUID(uuidString: tpl.objectId)!] != nil,
                            smallOverlayRetired: !DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area),
                        )
                    }
                    captured.withLock { $0 = check }
                }

                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                let phase1 = try #require(captured.withLock { $0 })
                #expect(phase1.listStillLoading, "Phase 1 must complete BEFORE revealing the conversation list")
                #expect(phase1.smallFilesDone)
                #expect(phase1.modelPresent)
                #expect(phase1.secretPresent)
                #expect(phase1.mcpPresent)
                #expect(phase1.templatePresent)
                #expect(phase1.smallOverlayRetired)
                #expect(ModelManager.ModelIdentifier.defaultModelForConversation == model.id)

                // After Phase 2 finishes, normal conversation overlay is ALSO retired!
                let activeArea = try #require(FDConvDataArea.activeArea)
                #expect(!DataAreaMigrationCoordinator.shared.shouldOverlayLegacyConversations(for: activeArea))

                // Insert an unmigrated dummy conversation & model directly into the legacy DB to prove overlays are retired.
                var strayConvId = ""
                let strayModel = CloudModel(
                    deviceId: Storage.deviceId,
                    model_identifier: "stray-db-model",
                    endpoint: "https://stray.invalid",
                    name: "Stray DB Model",
                )
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    strayConvId = try legacy.conversationMake { $0.update(\.title, to: "Stray Legacy DB Only Chat") }.id
                    try legacy.insert(strayModel)
                }

                ConversationManager.shared.scanAll()
                let scannedModels = ModelManager.shared.scanCloudModels()
                #expect(ConversationManager.shared.conversation(identifier: strayConvId) == nil)
                #expect(!scannedModels.contains { $0.id == strayModel.id })

                // Migrated conversations remain visible and original legacy DB rows remain intact on disk.
                #expect(ConversationManager.shared.conversation(identifier: conv1Id) != nil)
                #expect(legacyDB.conversationWith(identifier: conv1Id) != nil)
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 2. List Deduplication & Subtle Top Progress Bar (Ato Q4 #2 & #5)

    @Test @MainActor
    func `conversation list deduplicates migrated and unmigrated rows and progress bar auto-hides on completion`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-progress-bar") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                var c1Id = ""
                var c2Id = ""
                var c3Id = ""
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    c1Id = try legacy.conversationMake {
                        $0.update(\.title, to: "Progress Chat 1")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
                    }.id
                    c2Id = try legacy.conversationMake {
                        $0.update(\.title, to: "Progress Chat 2")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(200))
                    }.id
                    c3Id = try legacy.conversationMake {
                        $0.update(\.title, to: "Progress Chat 3")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(300))
                    }.id
                }

                DataAreaMigrationCoordinator.shared.pausesBeforePhase2ForTesting = true
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                // Migrate only c1 on-demand so c1 is in ConversationFileList while c2 and c3 remain unmigrated in legacy DB.
                let onDemand = try await DataAreaMigrationCoordinator.shared.ensureConversationMigrated(id: c1Id)
                if case .migrated = onDemand {} else {
                    Issue.record("expected c1 on-demand migration to succeed, got \(onDemand)")
                }
                await DataAreaQueue.drainAllQueues()
                ConversationManager.shared.scanAll()

                let listed = ConversationManager.shared.conversations.value
                #expect(listed.count == 3)
                #expect(listed[c1Id.lowercased()] != nil)
                #expect(listed[c2Id.lowercased()] != nil)
                #expect(listed[c3Id.lowercased()] != nil)
                let idsBeforePhase2Complete = Array(listed.keys)

                // Verify the sidebar bottom status row (no banner on top of the list).
                let sidebar = Sidebar()
                sidebar.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
                sidebar.layoutIfNeeded()
                let statusView = sidebar.syncStatusView
                #expect(statusView.isHidden)
                #expect(sidebar.conversationSelectionView.tableView.tableHeaderView == nil)

                // Publish mid-migration progress -> row appears with plain copy, zero middle dots, zero jargon.
                DataAreaMigrationCoordinator.shared.progress.send(
                    MigrationProgress(phase: .conversations, completed: 1, total: 3, failedCount: 0),
                )
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    !statusView.isHidden && statusView.display?.tapAction == .showMigrationProgress
                }
                #expect(sidebar.conversationSelectionView.tableView.tableHeaderView == nil)
                #expect(statusView.progressView.isHidden == false)
                let bannerText = statusView.label.text ?? ""
                #expect(bannerText.contains("1/3"))
                #expect(!bannerText.contains(" · "))
                #expect(!bannerText.contains("•"))
                for jargon in ["database", "migration", "cloudkit", "sqlite"] {
                    #expect(!bannerText.lowercased().contains(jargon))
                }

                // Resume Phase 2 -> finishes, banner auto-hides with NO alert, and list IDs stay 100% stable (no jump/flash!).
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()

                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    statusView.display?.tapAction != .showMigrationProgress
                }
                #expect(ConversationManager.shared.conversations.value.count == 3)
                #expect(Array(ConversationManager.shared.conversations.value.keys) == idsBeforePhase2Complete)
            } catch {
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    @Test @MainActor
    func `same-millisecond legacy rows preserve deterministic order across on-demand and Phase 2 migration`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-ms-tie-order") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                // Seed 3 rows inside the EXACT same integer millisecond where sub-millisecond creation order
                // disagrees with lexicographical UUID order (`aaa` < `bbb` < `zzz`, while `zzz` has the largest
                // sub-ms fraction). Before the millisecond-precision sort fix in `ConversationFileList.merging`,
                // unmigrated legacy rows sorted `[zzz, bbb, aaa]` and flipped to `[aaa, bbb, zzz]` once migrated to `.fdconv`.
                let sameMsBase = Date(timeIntervalSince1970: 1_765_500_123.456)
                let specs: [(id: String, subMs: TimeInterval, title: String)] = [
                    ("11111111-1111-4111-8111-111111111111", 0.0001, "Tie A"),
                    ("88888888-8888-4888-8888-888888888888", 0.0002, "Tie B"),
                    ("FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF", 0.0004, "Tie Z"),
                ]
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    for spec in specs {
                        let conv = Conversation(deviceId: Storage.deviceId)
                        conv.update(\.objectId, to: spec.id)
                        conv.update(\.title, to: spec.title)
                        let ts = sameMsBase.addingTimeInterval(spec.subMs)
                        conv.update(\.creation, to: ts)
                        conv.markModified(ts)
                        try legacy.insert(conv)
                    }
                }
                let expectedOrder = specs.map { $0.id.lowercased() }

                DataAreaMigrationCoordinator.shared.pausesBeforePhase2ForTesting = true
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                #expect(Array(ConversationManager.shared.conversations.value.keys) == expectedOrder)

                // Migrate only the middle row on-demand -> mixed `.fdconv` + `sdb` list stays identical.
                _ = try await DataAreaMigrationCoordinator.shared.ensureConversationMigrated(id: specs[1].id)
                await DataAreaQueue.drainAllQueues()
                ConversationManager.shared.scanAll()
                #expect(Array(ConversationManager.shared.conversations.value.keys) == expectedOrder)

                // Complete Phase 2 -> all 3 rows in `.fdconv` + `index.sqlite` keep exact same order.
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                #expect(Array(ConversationManager.shared.conversations.value.keys) == expectedOrder)
            } catch {
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 3. Mid-Migration User Actions (Open, Send, Edit, Delete) Without Touching Objects.db

    @Test @MainActor
    func `mid-migration open, send, rename-favorite-icon edit, and delete work cleanly without mutating Objects.db`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-mid-actions") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                let model = CloudModel(
                    deviceId: Storage.deviceId,
                    objectId: "66660000-6666-4666-8666-666666666666",
                    model_identifier: "gpt-4.1",
                    creation: Self.baseDate.addingTimeInterval(10),
                    endpoint: KWWKParity.endpoint,
                    token: KWWKParity.token,
                    capabilities: [.tool, .visual],
                    name: "Send Model",
                    response_format: .chatCompletions,
                )

                var convOpen: Conversation!
                var convSend: Conversation!
                var convEdit: Conversation!
                var convDelete: Conversation!
                let legacyDir = try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    try legacy.insert(model)

                    func seedConv(_ title: String, offset: TimeInterval, text: String) throws -> Conversation {
                        let conv = try legacy.conversationMake {
                            $0.update(\.title, to: title)
                            $0.update(\.creation, to: Self.baseDate.addingTimeInterval(offset))
                            $0.update(\.shouldAutoRename, to: false)
                        }
                        let msg = Message(deviceId: Storage.deviceId)
                        msg.update(\.conversationId, to: conv.id)
                        msg.update(\.role, to: .user)
                        msg.update(\.document, to: text)
                        msg.update(\.creation, to: Self.baseDate.addingTimeInterval(offset + 1))
                        try legacy.insert(msg)
                        return conv
                    }

                    convOpen = try seedConv("Open Mid", offset: 100, text: "Original open message")
                    convSend = try seedConv("Send Mid", offset: 200, text: "Original send prompt")
                    convEdit = try seedConv("Edit Mid", offset: 300, text: "Original edit prompt")
                    convDelete = try seedConv("Delete Mid", offset: 400, text: "Will be deleted mid-migration")
                }

                // Snapshot the entire legacy DB folder before launch to prove ZERO writes to `Objects.db`.
                let legacySnapshotBefore = Sandbox.snapshot(of: legacyDir)

                DataAreaMigrationCoordinator.shared.pausesBeforePhase2ForTesting = true
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
                let area = try #require(FDConvDataArea.activeArea)
                sandbox.track(area)

                // Verify none of the 4 conversations have been migrated into `.fdconv` yet.
                let seededConvs: [Conversation] = [convOpen, convSend, convEdit, convDelete]
                for conv in seededConvs {
                    let pkg = ConversationPackage.packageURL(
                        root: area.conversationsURL,
                        conversationId: conv.id.lowercased(),
                        creationMilliseconds: ConversationTimestamp.milliseconds(of: conv.creation),
                    )
                    #expect(!F.exists(pkg))
                }

                // Action A: Open unmigrated uppercase-UUID conversation using the sidebar's canonical lowercase ID (Ato 5824 H1).
                let openLowerId = convOpen.id.lowercased()
                #expect(convOpen.id != openLowerId, "legacy DB UUID must be uppercase to exercise H1 case-insensitive lookup")
                let openSession = ConversationSessionManager.shared.session(for: openLowerId)
                await openSession.waitUntilOpen()
                #expect(!openSession.isReadOnlyMigrationFallback)
                #expect(openSession.engine != nil)
                #expect(openSession.messages.contains { $0.document == "Original open message" })
                let openPkg = try #require(openSession.engine?.store.packageURL)
                #expect(F.exists(openPkg))

                // Action B: Send a new message in an unmigrated conversation using its lowercase ID -> converts & appends cleanly.
                let sendLowerId = convSend.id.lowercased()
                let sendSession = ConversationSessionManager.shared.session(for: sendLowerId)
                await sendSession.waitUntilOpen()
                let sendEngine = try #require(sendSession.engine)
                sendEngine.httpClient = Script([.stream(Script.text("Mid-migration assistant answer."))])
                sendSession.models.chat = model.id
                let sendDone = ConvTest.Flag()
                sendSession.doInfere(
                    modelID: model.id,
                    inputObject: .init(text: "New mid-migration question", attachments: [], options: [.tools: .bool(false)]),
                ) { sendDone.value = true }
                try await ConvTest.waitUntil(timeout: .seconds(15)) { sendDone.value }
                try await DataAreaQueue.conversation(sendLowerId).perform {}
                #expect(sendSession.messages.contains { $0.document == "Original send prompt" })
                #expect(sendSession.messages.contains { $0.document == "New mid-migration question" })
                #expect(sendSession.messages.contains { $0.document == "Mid-migration assistant answer." })

                // Action C: Rename, favorite, and icon change using lowercase ID -> converts WITH original history & writes to `.fdconv`.
                let editLowerId = convEdit.id.lowercased()
                ConversationManager.shared.editConversation(identifier: editLowerId) {
                    $0.update(\.title, to: "Renamed Mid-Migration")
                    $0.update(\.isFavorite, to: true)
                    $0.update(\.icon, to: ConversationIcon.data(emoji: "🚀"))
                }
                // `describeConversationOnQueue` runs on-demand migration on `DataAreaQueue.conversation` (hop 1)
                // and then enqueues `FDConvStore.describe` onto the same serial queue (hop 2); drain both hops.
                await DataAreaQueue.drainAllQueues()
                await DataAreaQueue.drainAllQueues()
                let editPkg = ConversationPackage.packageURL(
                    root: area.conversationsURL,
                    conversationId: editLowerId,
                    creationMilliseconds: ConversationTimestamp.milliseconds(of: convEdit.creation),
                )
                #expect(F.exists(editPkg))
                let editContents = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: editPkg)))
                let editInfo = ConversationInfo(contents: editContents)
                #expect(editInfo.title == "Renamed Mid-Migration")
                #expect(editInfo.isFavorite == true)
                let editTree = ConversationTree(contents: editContents)
                let editRows = FDConvDisplayRows.rows(of: editTree, conversationId: editLowerId, attachmentData: { _ in nil })
                #expect(editRows.messages.contains { $0.document == "Original edit prompt" })

                // Action D: Delete an unmigrated conversation using lowercase ID -> tombstone immediately, hidden, zero DB writes.
                let deleteLowerId = convDelete.id.lowercased()
                ConversationManager.shared.deleteConversation(identifier: deleteLowerId)
                await DataAreaQueue.drainAllQueues()
                let deleteMarker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: deleteLowerId)
                #expect(F.exists(deleteMarker))
                #expect(ConversationManager.shared.conversation(identifier: deleteLowerId) == nil)
                let deletePkg = ConversationPackage.packageURL(
                    root: area.conversationsURL,
                    conversationId: deleteLowerId,
                    creationMilliseconds: ConversationTimestamp.milliseconds(of: convDelete.creation),
                )
                #expect(!F.exists(deletePkg))

                // Resume Phase 2 -> skips deleted conversation, keeps all edits & messages, zero duplicates!
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()

                #expect(!F.exists(deletePkg))
                #expect(ConversationManager.shared.conversation(identifier: deleteLowerId) == nil)
                #expect(ConversationManager.shared.conversation(identifier: openLowerId) != nil)
                #expect(ConversationManager.shared.conversation(identifier: sendLowerId) != nil)
                #expect(ConversationManager.shared.conversation(identifier: editLowerId)?.title == "Renamed Mid-Migration")
                #expect(ConversationManager.shared.conversation(identifier: editLowerId)?.isFavorite == true)
                #expect(ConversationManager.shared.conversations.value.count == 3)

                // ZERO mutations hit `Objects.db` throughout!
                #expect(Sandbox.snapshot(of: legacyDir) == legacySnapshotBefore, "Unexpected writes to Objects.db")
            } catch {
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 4. Failed Conversation Read-Only Fallback in ChatView & Export Allowed

    @Test @MainActor
    func `failed conversation opens read-only in ChatView with banner, blocks sending, and allows export`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-readonly-fallback") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                var failedConv: Conversation!
                let legacyDir = try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    failedConv = try legacy.conversationMake {
                        $0.update(\.title, to: "Corrupt Upgrade Chat")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
                    }
                    let uMsg = Message(deviceId: Storage.deviceId)
                    uMsg.update(\.conversationId, to: failedConv.id)
                    uMsg.update(\.role, to: .user)
                    uMsg.update(\.document, to: "Preserved user question")
                    uMsg.update(\.creation, to: Self.baseDate.addingTimeInterval(105))
                    try legacy.insert(uMsg)

                    let aMsg = Message(deviceId: Storage.deviceId)
                    aMsg.update(\.conversationId, to: failedConv.id)
                    aMsg.update(\.role, to: .assistant)
                    aMsg.update(\.document, to: "Preserved assistant answer")
                    aMsg.update(\.creation, to: Self.baseDate.addingTimeInterval(110))
                    try legacy.insert(aMsg)
                }

                struct ForcedMigrationFailure: Error {}
                let failedConvIdLower = failedConv.id.lowercased()
                DataAreaMigrationCoordinator.shared.itemFailureHook = { key in
                    if key.kind == .conversation, key.id.lowercased() == failedConvIdLower {
                        throw ForcedMigrationFailure()
                    }
                }

                let legacySnapshotBefore = Sandbox.snapshot(of: legacyDir)

                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                // Still visible in list despite Phase 2 completing because it is in `failedItems`.
                #expect(DataAreaMigrationCoordinator.shared.isFailedConversation(failedConv.id))
                #expect(ConversationManager.shared.conversation(identifier: failedConv.id) != nil)

                // Open in `ChatView` using the canonical lowercase list id: banner visible, composer disabled, messages readable!
                let listId = failedConv.id.lowercased()
                let chatView = harness.track(ChatView())
                chatView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
                chatView.use(conversation: listId)
                chatView.layoutIfNeeded()

                #expect(chatView.isReadOnlyMigrationFallback)
                #expect(!chatView.migrationReadOnlyBanner.isHidden)
                #expect(!chatView.editor.isUserInteractionEnabled)
                let bannerText = chatView.migrationReadOnlyBanner.label.text ?? ""
                #expect(!bannerText.isEmpty)
                #expect(!bannerText.contains(" · "))
                #expect(!bannerText.contains("•"))
                for jargon in ["database", "migration", "cloudkit", "sqlite"] {
                    #expect(!bannerText.lowercased().contains(jargon))
                }

                let session = ConversationSessionManager.shared.session(for: listId)
                #expect(session.isReadOnlyMigrationFallback)
                #expect(session.messages.contains { $0.document == "Preserved user question" })
                #expect(session.messages.contains { $0.document == "Preserved assistant answer" })

                // Submitting via RichEditor delegate is refused without writing to Objects.db.
                let submitResult = OSAllocatedUnfairLock<Bool?>(initialState: nil)
                chatView.onRichEditorSubmit(object: RichEditorView.Object(text: "Blocked send")) { accepted in
                    submitResult.withLock { $0 = accepted }
                }
                #expect(submitResult.withLock { $0 } == false)
                session.save()
                #expect(Sandbox.snapshot(of: legacyDir) == legacySnapshotBefore)

                // Exporting Plain Text and Markdown BOTH succeed!
                let plainText: String = try await withCheckedThrowingContinuation { cont in
                    ConversationManager.shared.exportConversation(identifier: listId, exportFormat: .plainText) {
                        cont.resume(with: $0)
                    }
                }
                #expect(plainText.contains("Preserved user question"))
                #expect(plainText.contains("Preserved assistant answer"))

                let markdown: String = try await withCheckedThrowingContinuation { cont in
                    ConversationManager.shared.exportConversation(identifier: listId, exportFormat: .markdown) {
                        cont.resume(with: $0)
                    }
                }
                #expect(markdown.contains("Preserved user question"))
                #expect(markdown.contains("Preserved assistant answer"))
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 5. Settings "Migrate Data", "Items Not Updated" / "Try Again", & 8-Language Audit

    @Test @MainActor
    func `settings re-import and upgrade issues retry work end-to-end and all 8 localizations pass copy audit`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-settings-ux") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                let remoteConvId = "99990000-9999-4999-8999-999999999999"
                let remoteModelId = "88880000-8888-4888-8888-888888888888"

                var pullDelta = LegacyPullDelta()
                pullDelta.conversations = [
                    LegacyConversationRow(
                        objectId: remoteConvId,
                        title: "Previous iCloud Chat",
                        creation: Self.baseDate.addingTimeInterval(500),
                        icon: Data(),
                        isFavorite: false,
                        shouldAutoRename: false,
                        removed: false,
                        modified: Self.baseDate.addingTimeInterval(510),
                    ),
                ]
                pullDelta.messages = [
                    LegacyPulledMessage(
                        conversationId: remoteConvId,
                        row: LegacyMessageRow(
                            objectId: "99990001-9999-4999-8999-999999999999",
                            creation: Self.baseDate.addingTimeInterval(505),
                            modified: Self.baseDate.addingTimeInterval(505),
                            role: Message.Role.user.rawValue,
                            document: "Hello from previous iCloud",
                        ),
                    ),
                ]
                pullDelta.cloudModels = [
                    LegacyCloudModelRow(
                        objectId: remoteModelId,
                        model_identifier: "reimport-model",
                        model_list_endpoint: "$INFERENCE_ENDPOINT$/../../models",
                        creation: Self.baseDate.addingTimeInterval(520),
                        modified: Self.baseDate.addingTimeInterval(525),
                        removed: false,
                        endpoint: "https://reimport.example.com/v1/chat/completions",
                        token: "demo-reimport-cred",
                        headers: [:],
                        bodyFields: "",
                        capabilities: [.tool],
                        context: .medium_64k,
                        response_format: .chatCompletions,
                        comment: "",
                        name: "Reimported Cloud Model",
                    ),
                ]
                pullDelta.nextChangeToken = Data("tok-reimport".utf8)
                let capturedDelta = pullDelta
                let puller = MockPuller { .completed(capturedDelta) }

                harness.configureSandbox(sandbox, secretStore: secretStore, skipCloudPull: true, puller: puller)

                var retryConvId = ""
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    let retryConv = try legacy.conversationMake {
                        $0.update(\.title, to: "Needs Manual Retry")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
                    }
                    retryConvId = retryConv.id
                    let msg = Message(deviceId: Storage.deviceId)
                    msg.update(\.conversationId, to: retryConv.id)
                    msg.update(\.role, to: .user)
                    msg.update(\.document, to: "Content to recover")
                    try legacy.insert(msg)
                }

                struct SecretTechnicalError: LocalizedError {
                    var errorDescription: String? { "SQLITE_INTERNAL_DIAGNOSTIC_TOKEN" }
                }
                let shouldFail = OSAllocatedUnfairLock(initialState: true)
                let retryConvIdLower = retryConvId.lowercased()
                DataAreaMigrationCoordinator.shared.itemFailureHook = { key in
                    if shouldFail.withLock({ $0 }), key.kind == .conversation, key.id.lowercased() == retryConvIdLower {
                        throw SecretTechnicalError()
                    }
                }

                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                // Open DataControlController, MaintenanceController & UpgradeIssuesController while failure is active.
                let dataControl = SettingController.SettingContent.DataControlController()
                dataControl.loadViewIfNeeded()
                dataControl.view.layoutIfNeeded()
                let maintenance = SettingController.SettingContent.MaintenanceController()
                maintenance.loadViewIfNeeded()
                maintenance.view.layoutIfNeeded()
                #expect(maintenance.reimportICloudRow != nil)
                #expect(dataControl.upgradeIssuesContainer?.isHidden == false)
                #expect(dataControl.upgradeIssuesRow?.value == "1")

                let issuesVC = SettingController.SettingContent.UpgradeIssuesController()
                issuesVC.loadViewIfNeeded()
                issuesVC.view.layoutIfNeeded()
                #expect(issuesVC.retryRow != nil)
                #expect(issuesVC.itemRows.count == 1)
                #expect(issuesVC.itemRows.first?.titleLabel.text == "Needs Manual Retry")
                #expect(issuesVC.itemRows.first?.descriptionLabel.text == String(localized: "Conversation"))

                // Never leak internal error strings into the UI!
                let renderedTexts = Self.allLabels(in: issuesVC.view).compactMap(\.text)
                    + Self.allLabels(in: dataControl.view).compactMap(\.text)
                    + Self.allLabels(in: maintenance.view).compactMap(\.text)
                for text in renderedTexts {
                    #expect(!text.contains("SQLITE_INTERNAL_DIAGNOSTIC_TOKEN"))
                    #expect(!text.contains(" · "))
                    #expect(!text.contains("•"))
                }

                // Clear the fault and invoke `retryFailedItems()` ("Try Again").
                shouldFail.withLock { $0 = false }
                let retryResult = try await DataAreaMigrationCoordinator.shared.retryFailedItems()
                #expect(retryResult.state.failedItems.isEmpty)
                await DataAreaQueue.drainAllQueues()

                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    dataControl.upgradeIssuesContainer?.isHidden == true && issuesVC.itemRows.isEmpty
                }
                // Session was invalidated and now opens writable on `.fdconv`!
                let recoveredSession = ConversationSessionManager.shared.session(for: retryConvId)
                await recoveredSession.waitUntilOpen()
                #expect(!recoveredSession.isReadOnlyMigrationFallback)
                #expect(recoveredSession.engine != nil)

                // Invoke "Migrate Data" (re-import) twice -> pulls remote items and is 100% idempotent.
                let reimport1 = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
                #expect(!reimport1.deferred)
                await DataAreaQueue.drainAllQueues()
                #expect(ConversationManager.shared.conversation(identifier: remoteConvId) != nil)
                #expect(ModelManager.shared.cloudModels.value.contains { $0.id == remoteModelId })
                let countAfterFirst = ConversationManager.shared.conversations.value.count
                let modelCountAfterFirst = ModelManager.shared.cloudModels.value.count

                let reimport2 = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
                #expect(!reimport2.deferred)
                await DataAreaQueue.drainAllQueues()
                #expect(ConversationManager.shared.conversations.value.count == countAfterFirst)
                #expect(ModelManager.shared.cloudModels.value.count == modelCountAfterFirst)

                // Audit the Commit 7 localized strings still in use across ALL 8 compiled `.lproj` bundles!
                let bundle = Bundle(for: SettingController.SettingContent.DataControlController.self)
                let languages = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "es", "fr"]
                let keys = [
                    "Updating conversations %lld/%lld",
                    "This conversation could not be updated. You can view and export it, but cannot send new messages.",
                    "Import Finished",
                    "Could Not Connect to iCloud",
                    "Check your internet connection and iCloud settings, then try again.",
                    "Items Not Updated",
                    "Some items from an earlier version could not be updated. Tap to review or try again.",
                    "Try Again",
                    "Retry updating all listed items.",
                    "All items have been updated.",
                    "These items could not be updated automatically. Their original content is still kept safely on this device.",
                ]
                let forbiddenJargon = [
                    "database", "migration", "migrate", "cloudkit", "sqlite",
                    "\u{6570}\u{636E}\u{5E93}", "\u{8CC7}\u{6599}\u{5EAB}",
                    "\u{8FC1}\u{79FB}", "\u{9077}\u{79FB}",
                    "\u{30DE}\u{30A4}\u{30B0}\u{30EC}\u{30FC}\u{30B7}\u{30E7}\u{30F3}",
                    "\u{B9C8}\u{C774}\u{ADF8}\u{B808}\u{C774}\u{C158}",
                    "datenbank", "base de datos", "base de donn\u{00E9}es",
                ]
                let zhBrand = "\u{6D6E}\u{671B}"
                for lang in languages {
                    let lprojPath = try #require(bundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
                    let langBundle = try #require(Bundle(path: lprojPath))
                    for key in keys {
                        let translated = langBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
                        #expect(translated != "__MISSING__", "Missing key '\(key)' in \(lang)")
                        #expect(!translated.isEmpty, "Empty translation for '\(key)' in \(lang)")
                        if lang != "en" {
                            #expect(translated != key, "Untranslated English fallback for '\(key)' in \(lang)")
                        }
                        #expect(!translated.contains("\u{00B7}"), "Forbidden middle dot in \(lang): \(translated)")
                        #expect(!translated.contains("\u{2022}"), "Forbidden bullet dot in \(lang): \(translated)")
                        #expect(!translated.contains("\u{30FB}"), "Forbidden katakana middle dot in \(lang): \(translated)")
                        let lowered = translated.lowercased()
                        for jargon in forbiddenJargon {
                            #expect(!lowered.contains(jargon), "Forbidden jargon '\(jargon)' in \(lang): \(translated)")
                        }
                        if lang == "zh-Hans" || lang == "zh-Hant" {
                            #expect(
                                !translated.contains(" \(zhBrand)") && !translated.contains("\(zhBrand) "),
                                "Spaced Chinese brand name in \(lang): \(translated)",
                            )
                        }
                    }
                }
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 5b. Legacy iCloud History Pulled After Conversations Were Migrated (Launch Catch-Up)

    /// Deferred while offline; once online, holds the pull open until `release()` so the test can look at the UI while
    /// the previous iCloud history is being read.
    private final class GatedPuller: LegacyCloudKitPulling, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (online: false, released: false, calls: 0))
        let delta: LegacyPullDelta

        init(delta: LegacyPullDelta) {
            self.delta = delta
        }

        var callCount: Int { state.withLock { $0.calls } }
        func goOnline() { state.withLock { $0.online = true } }
        func release() { state.withLock { $0.released = true } }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            let online = state.withLock { s -> Bool in
                s.calls += 1
                return s.online
            }
            guard online else { return .deferred("offline") }
            while !state.withLock({ $0.released }) {
                if Task.isCancelled { return .deferred("Cancelled") }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return .completed(delta)
        }
    }

    @Test @MainActor
    func `launch catch-up migrates legacy history pulled after conversations, keeps steps in order, and runs once`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-legacy-catchup") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                let pulledConvId = "77770000-7777-4777-8777-777777777777"
                var keptId = ""
                var deletedRemotelyId = ""
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    keptId = try legacy.conversationMake {
                        $0.update(\.title, to: "Kept Local Chat")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
                    }.id
                    deletedRemotelyId = try legacy.conversationMake {
                        $0.update(\.title, to: "Deleted On Another Device")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(200))
                    }.id
                }
                var delta = LegacyPullDelta()
                delta.conversations = [
                    LegacyConversationRow(
                        objectId: pulledConvId,
                        title: "Pulled Later Chat",
                        creation: Self.baseDate.addingTimeInterval(600),
                        shouldAutoRename: false,
                        modified: Self.baseDate.addingTimeInterval(610),
                    ),
                ]
                delta.messages = [
                    LegacyPulledMessage(conversationId: pulledConvId, row: LegacyMessageRow(
                        objectId: "77770001-7777-4777-8777-777777777777",
                        creation: Self.baseDate.addingTimeInterval(605),
                        modified: Self.baseDate.addingTimeInterval(605),
                        role: Message.Role.user.rawValue,
                        document: "Written on another device before upgrading",
                    )),
                ]
                delta.deletedRecordKeys = [LegacyDeletedRecordKey(tableName: Conversation.tableName, objectId: deletedRemotelyId)]
                delta.nextChangeToken = Data("tok-catchup".utf8)
                let puller = GatedPuller(delta: delta)
                harness.configureSandbox(sandbox, secretStore: secretStore, syncEnabled: true, skipCloudPull: false, puller: puller)

                // Launch 1 (what 6.0.0 691/692 left behind): the pull is deferred, conversations migrate from Objects.db.
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }
                let area = try #require(FDConvDataArea.activeArea)
                let stateURL = MigrationStateStore.fileURL(for: area)
                let launch1 = MigrationStateStore.read(from: stateURL)
                #expect(launch1.conversationsCompleted)
                #expect(launch1.pendingLegacyCloudPull)
                #expect(DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(
                    state: launch1, areaIdentity: area.identity, syncEnabled: true,
                ))
                ConversationManager.shared.scanAll()
                #expect(ConversationManager.shared.conversation(identifier: pulledConvId) == nil)
                #expect(ConversationManager.shared.conversation(identifier: deletedRemotelyId) != nil)

                // Launch 2: iCloud answers. No migration page needed (decision stays `.notNeeded`), no tap.
                puller.goOnline()
                // Holds the first item the pull brought, so the test can look at the footer before anything is merged.
                let mergeGate = DispatchSemaphore(value: 0)
                let mergeHeld = OSAllocatedUnfairLock(initialState: false)
                DataAreaMigrationCoordinator.shared.beforeItemHook = { _, _ in
                    let isFirst = mergeHeld.withLock { held -> Bool in
                        defer { held = true }
                        return !held
                    }
                    if isFirst { _ = mergeGate.wait(timeout: .now() + 20) }
                }
                let sidebar = Sidebar()
                sidebar.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
                sidebar.layoutIfNeeded()
                let statusView = sidebar.syncStatusView
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    DataAreaMigrationCoordinator.shared.uiSnapshot.value.progress.phase == .pullingLegacyCloud
                }
                #expect(DataAreaMigrationCoordinator.shared.launchDecision.value == .notNeeded)

                // While the previous iCloud history is read, the conversations of this device stay checked off: they were moved
                // at an earlier launch, and are ready.
                let duringPull = MigrationProgressViewState.make(from: DataAreaMigrationCoordinator.shared.uiSnapshot.value)
                #expect(duringPull.steps.map(\.kind) == [.smallFiles, .conversations, .legacyCloud])
                #expect(duringPull.steps[0].status == .completed)
                #expect(duringPull.steps[1].status == .completed)
                #expect(duringPull.steps[2].status == .running(detail: nil))
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    !statusView.isHidden && statusView.label.text == String(localized: "Reading previous iCloud history")
                }
                #expect(statusView.display?.tapAction == .showMigrationProgress)

                // The pull ends -> the footer stops saying so right away, before anything it brought is merged and long
                // before the index is drained.
                puller.release()
                do {
                    try await ConvTest.waitUntil(timeout: .seconds(10)) { mergeHeld.withLock { $0 } }
                    try await ConvTest.waitUntil(timeout: .seconds(3)) {
                        DataAreaMigrationCoordinator.shared.progress.value.phase != .pullingLegacyCloud
                            && (statusView.isHidden || statusView.label.text != String(localized: "Reading previous iCloud history"))
                    }
                } catch {
                    mergeGate.signal()
                    throw error
                }
                mergeGate.signal()

                // Its conversations and deletions are migrated automatically.
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                ConversationManager.shared.scanAll()
                #expect(ConversationManager.shared.conversation(identifier: pulledConvId) != nil)
                #expect(ConversationManager.shared.conversation(identifier: keptId) != nil)
                #expect(ConversationManager.shared.conversation(identifier: deletedRemotelyId) == nil)
                #expect(F.exists(ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: deletedRemotelyId.lowercased())))
                let launch2 = MigrationStateStore.read(from: stateURL)
                #expect(!launch2.pendingLegacyCloudPull)
                #expect(launch2.legacyPullCompletedOnce)
                #expect(launch2.failedItems.isEmpty)
                #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(
                    state: launch2, areaIdentity: area.identity, syncEnabled: true,
                ))
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    DataAreaMigrationCoordinator.shared.uiSnapshot.value.progress.phase == .completed
                }
                let afterPull = MigrationProgressViewState.make(from: DataAreaMigrationCoordinator.shared.uiSnapshot.value)
                #expect(afterPull.steps.map(\.status) == [.completed, .completed, .completed])
                let idsAfterCatchUp = Set(ConversationManager.shared.conversations.value.keys.map { $0.lowercased() })
                let packagesAfterCatchUp = FDConvStore.packages(root: area.conversationsURL).compactMap(FDConvStore.conversationId(ofPackage:))
                #expect(packagesAfterCatchUp.count == Set(packagesAfterCatchUp).count)

                // Launch 3: the catch-up already succeeded -> no pull, nothing duplicated or resurrected.
                let callsBefore = puller.callCount
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                ConversationManager.shared.scanAll()
                #expect(puller.callCount == callsBefore)
                #expect(Set(ConversationManager.shared.conversations.value.keys.map { $0.lowercased() }) == idsAfterCatchUp)
                #expect(ConversationManager.shared.conversation(identifier: deletedRemotelyId) == nil)
                let packagesAfterLaunch3 = FDConvStore.packages(root: area.conversationsURL).compactMap(FDConvStore.conversationId(ofPackage:))
                #expect(packagesAfterLaunch3.sorted() == packagesAfterCatchUp.sorted())
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    /// Exhausted retries: launches leave the item alone, "Migrate Data" tries it again.
    @Test @MainActor
    func `Migrate Data retries a pulled conversation that used up its automatic retries`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-exhausted-reimport") { sandbox in
            let harness = AppTestHarness()
            do {
                struct Broken: Error {}
                let pulledId = "88880000-8888-4888-8888-888888888888"
                var delta = LegacyPullDelta()
                delta.conversations = [LegacyConversationRow(
                    objectId: pulledId, title: "Cloud Only", creation: Self.baseDate, shouldAutoRename: false, modified: Self.baseDate,
                )]
                let puller = GatedPuller(delta: delta)
                puller.goOnline()
                puller.release()
                harness.configureSandbox(sandbox, secretStore: SecretStore(backend: FakeKeychainBackend()), syncEnabled: true, skipCloudPull: false, puller: puller)
                let coordinator = DataAreaMigrationCoordinator.shared
                coordinator.itemFailureHook = { key in if key.id == pulledId { throw Broken() } }
                for _ in 1 ... 4 {
                    coordinator.startAtLaunch()
                    await coordinator.waitForBackgroundMigration()
                }
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }
                let area = try #require(FDConvDataArea.activeArea)
                #expect(puller.callCount == 3)
                #expect(coordinator.isFailedConversation(pulledId, for: area))
                #expect(!MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).legacyPullCompletedOnce)

                coordinator.itemFailureHook = nil
                let outcome = try await coordinator.reimportFromPreviousICloud()
                await DataAreaQueue.drainAllQueues()
                #expect(outcome.result.state.failedItems.isEmpty)
                #expect(outcome.result.state.legacyPullCompletedOnce)
                #expect(FDConvStore.packages(root: area.conversationsURL).count == 1)
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    /// Exhausted retries: "Try Again" (`retryFailedItems`) keeps the legacy pull enabled so cloud-only failed
    /// conversations still merge and complete the pull even after automatic retries are exhausted.
    @Test @MainActor
    func `Try Again retries a pulled cloud-only conversation that used up its automatic retries`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-exhausted-try-again") { sandbox in
            let harness = AppTestHarness()
            do {
                struct Broken: Error {}
                let pulledId = "88881111-8888-4888-8888-888888888888"
                var delta = LegacyPullDelta()
                delta.conversations = [LegacyConversationRow(
                    objectId: pulledId, title: "Cloud Only Retry", creation: Self.baseDate, shouldAutoRename: false, modified: Self.baseDate,
                )]
                let puller = GatedPuller(delta: delta)
                puller.goOnline()
                puller.release()
                harness.configureSandbox(sandbox, secretStore: SecretStore(backend: FakeKeychainBackend()), syncEnabled: true, skipCloudPull: false, puller: puller)
                let coordinator = DataAreaMigrationCoordinator.shared
                coordinator.itemFailureHook = { key in if key.id == pulledId { throw Broken() } }
                for _ in 1 ... 4 {
                    coordinator.startAtLaunch()
                    await coordinator.waitForBackgroundMigration()
                }
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }
                let area = try #require(FDConvDataArea.activeArea)
                let stateURL = MigrationStateStore.fileURL(for: area)
                #expect(puller.callCount == 3)
                #expect(coordinator.isFailedConversation(pulledId, for: area))
                #expect(!MigrationStateStore.read(from: stateURL).legacyPullCompletedOnce)

                coordinator.itemFailureHook = nil
                let retried = try await coordinator.retryFailedItems()
                await DataAreaQueue.drainAllQueues()
                #expect(puller.callCount == 4)
                #expect(retried.state.failedItems.isEmpty)
                #expect(retried.state.legacyPullCompletedOnce)
                #expect(retried.state.legacyPullBlockedItems == nil)
                #expect(!retried.state.pendingLegacyCloudPull)
                #expect(FDConvStore.packages(root: area.conversationsURL).count == 1)
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    /// Conversations that exist only in the previous iCloud history get no deletion marker from the erase, so no launch
    /// may pull them afterwards.
    @Test @MainActor
    func `erasing all data during the legacy pull keeps old conversations away on the next launch`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-erase-mid-pull") { sandbox in
            let harness = AppTestHarness()
            do {
                var delta = LegacyPullDelta()
                delta.conversations = [LegacyConversationRow(
                    objectId: "99990000-9999-4999-8999-999999999999", title: "Cloud Only", creation: Self.baseDate,
                    shouldAutoRename: false, modified: Self.baseDate,
                )]
                let puller = GatedPuller(delta: delta)
                puller.goOnline()
                harness.configureSandbox(sandbox, secretStore: SecretStore(backend: FakeKeychainBackend()), iCloud: true, syncEnabled: true, skipCloudPull: false, puller: puller)
                let coordinator = DataAreaMigrationCoordinator.shared
                // Everything the erase would otherwise touch outside the sandbox.
                let modelDir = sandbox.folder.appendingPathComponent("LocalModels", isDirectory: true)
                DataMaintenance.localModelDirProvider = { modelDir }
                DataMaintenance.appGroupCloudModelsURL = { nil }
                DataMaintenance.evaluationDeleteHandler = {}
                coordinator.startAtLaunch()
                try await ConvTest.waitUntil(timeout: .seconds(10)) { puller.callCount == 1 }
                let area = try #require(FDConvDataArea.activeArea)
                sandbox.track(area)
                let stateURL = MigrationStateStore.fileURL(for: area)
                let stage = try LegacyPullStage(folder: LegacyPullStage.folder(besideStateFile: stateURL))
                _ = try stage.bind(account: "user-a")

                try await DataMaintenance.eraseAllData()
                await DataAreaQueue.drainAllQueues()
                let erased = MigrationStateStore.read(from: stateURL)
                #expect(erased.legacyPullCompletedOnce)
                #expect(!erased.pendingLegacyCloudPull)
                #expect(erased.completedLegacyPullAccounts == ["user-a"])
                #expect(!F.exists(stage.folder))

                puller.release()
                let callsBefore = puller.callCount
                coordinator.startAtLaunch()
                await coordinator.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                #expect(puller.callCount == callsBefore)
                #expect(FDConvStore.packages(root: area.conversationsURL).isEmpty)
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    /// Regression (砍砍, TestFlight 693/694): a device that migrated its conversations on 6.0.0 691/692 with the previous
    /// iCloud history not merged runs the launch catch-up (read-only legacy pull, then the migration of what it brings).
    /// Every conversation already has its package: it must open at once, before, during and after the catch-up, and
    /// never stay on the activity row ("Thinking…").
    @Test @MainActor
    func `conversations migrated on 691 open at once while the launch catch-up pulls and migrates previous iCloud history`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-catchup-open") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                let convA = "aa110000-1111-4111-8111-111111111111"
                let convB = "bb220000-2222-4222-8222-222222222222"
                let msgA = "aa110001-1111-4111-8111-111111111111"
                let msgB = "bb220001-2222-4222-8222-222222222222"
                let creationA = Self.baseDate.addingTimeInterval(100)
                let creationB = Self.baseDate.addingTimeInterval(200)
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    for (id, title, creation, msg, text) in [
                        (convA, "Google Fi 打中国资费", creationA, msgA, "Question in A"),
                        (convB, "iOS 移植到 Switch 的野心之作", creationB, msgB, "Question in B"),
                    ] {
                        try legacy.conversationMake {
                            $0.update(\.objectId, to: id)
                            $0.update(\.title, to: title)
                            $0.update(\.creation, to: creation)
                            $0.update(\.modified, to: creation.addingTimeInterval(10))
                            $0.update(\.shouldAutoRename, to: false)
                        }
                        try legacy.makeMessage(with: id) {
                            $0.update(\.objectId, to: msg)
                            $0.update(\.role, to: .user)
                            $0.update(\.document, to: text)
                            $0.update(\.creation, to: creation.addingTimeInterval(5))
                            $0.update(\.modified, to: creation.addingTimeInterval(5))
                        }
                    }
                }
                // A full fetch of the 5.x zone (no change token yet) brings every conversation and message again.
                var delta = LegacyPullDelta()
                delta.conversations = [
                    LegacyConversationRow(objectId: convA, title: "Google Fi 打中国资费", creation: creationA, shouldAutoRename: false, modified: creationA.addingTimeInterval(10)),
                    LegacyConversationRow(objectId: convB, title: "iOS 移植到 Switch 的野心之作", creation: creationB, shouldAutoRename: false, modified: creationB.addingTimeInterval(10)),
                ]
                delta.messages = [
                    LegacyPulledMessage(conversationId: convA, row: LegacyMessageRow(
                        objectId: msgA, creation: creationA.addingTimeInterval(5), modified: creationA.addingTimeInterval(5),
                        role: Message.Role.user.rawValue, document: "Question in A",
                    )),
                    LegacyPulledMessage(conversationId: convB, row: LegacyMessageRow(
                        objectId: msgB, creation: creationB.addingTimeInterval(5), modified: creationB.addingTimeInterval(5),
                        role: Message.Role.user.rawValue, document: "Question in B",
                    )),
                ]
                delta.nextChangeToken = Data("tok-catchup-open".utf8)
                let puller = GatedPuller(delta: delta)
                harness.configureSandbox(sandbox, secretStore: secretStore, iCloud: true, syncEnabled: true, skipCloudPull: false, puller: puller)

                // Launch 1 (6.0.0 691/692): the pull is deferred, conversations migrate from Objects.db.
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }
                let area = try #require(FDConvDataArea.activeArea)
                let launch1 = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
                #expect(launch1.conversationsCompleted && launch1.pendingLegacyCloudPull)
                #expect(FDConvStore.packages(root: area.conversationsURL).count == 2)

                func expectOpens(_ id: String, _ text: String, _ moment: String) async throws {
                    let session = ConversationSessionManager.shared.session(for: id)
                    do {
                        try await ConvTest.waitUntil(timeout: .seconds(5)) { session.loadState.value == .loaded }
                    } catch {
                        let engine = session.engine
                        Issue.record("""
                        \(moment): \(id) did not open: loadState=\(session.loadState.value) isOpening=\(String(describing: engine?.isOpening)) \
                        waiting=\(String(describing: engine?.isWaitingForDownload)) package=\(String(describing: engine?.store.packageURL.path)) \
                        packagePath=\(String(describing: ConversationManager.shared.packageRelativePath(for: id)))
                        """)
                        throw error
                    }
                    #expect(session.messages.contains { $0.document.contains(text) }, "\(moment): rows of \(id)")
                }

                // Launch 2 (693/694): the process starts again, nothing open; the catch-up pull is running.
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
                puller.goOnline()
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    DataAreaMigrationCoordinator.shared.uiSnapshot.value.progress.phase == .pullingLegacyCloud
                }
                try await expectOpens(convA, "Question in A", "during the pull")

                // The pull ends: the catch-up migrates everything it brought into the packages already there.
                puller.release()
                try await expectOpens(convB, "Question in B", "while the catch-up migrates")
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                #expect(FDConvStore.packages(root: area.conversationsURL).count == 2, "nothing duplicated")

                // Launch 3: after the catch-up, every conversation still opens.
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
                try await expectOpens(convA, "Question in A", "after the catch-up")
                try await expectOpens(convB, "Question in B", "after the catch-up")
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 6. Zero Main-Thread Waits Under Slowed I/O

    @Test @MainActor
    func `migration has zero main-thread waits under slowed IO`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-app-main-thread-slow-io") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                let slowWaits = DataAreaNotes<(String, TimeInterval)>()
                let mainThreadAccesses = DataAreaNotes<Bool>()
                DataAreaQueue.forbidsMainThreadWaits = true
                DataAreaQueue.slowMainThreadWait = 0.1
                DataAreaQueue.slowMainThreadWaitObserver = { op, sec in slowWaits.add((op, sec)) }
                DataAreaFiles.threadProbe = { onMain in mainThreadAccesses.add(onMain) }
                DataAreaFiles.coordinationDelay = 0.05

                let model = CloudModel(
                    deviceId: Storage.deviceId,
                    model_identifier: "gpt-4.1",
                    endpoint: KWWKParity.endpoint,
                    token: "demo-slow-io-token",
                    name: "Slow IO Model",
                )
                var c1Id = ""
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    try legacy.insert(model)
                    c1Id = try legacy.conversationMake {
                        $0.update(\.title, to: "Slow IO Chat 1")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(100))
                    }.id
                    _ = try legacy.conversationMake {
                        $0.update(\.title, to: "Slow IO Chat 2")
                        $0.update(\.creation, to: Self.baseDate.addingTimeInterval(200))
                    }
                }

                let selectionOn = ConversationSelectionView()
                selectionOn.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
                let chatOn = harness.track(ChatView())
                chatOn.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
                chatOn.use(conversation: c1Id)
                selectionOn.layoutIfNeeded()
                chatOn.layoutIfNeeded()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                #expect(ConversationManager.shared.conversations.value.count == 2)
                #expect(!mainThreadAccesses.all.contains(true), "Main thread touched data-area files during migration!")
                #expect(slowWaits.all.isEmpty, "Main thread waited >100 ms during migration: \(slowWaits.all)")
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }
}
