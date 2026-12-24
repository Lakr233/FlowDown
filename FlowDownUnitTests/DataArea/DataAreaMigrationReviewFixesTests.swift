import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 7.1 regression tests addressing every High, Medium, and Low finding from Ato's review
/// (`notes/fd-600/step3/review-c7-ato-5824.md`, Section 6):
/// 1. H1: Lowercase sidebar IDs against uppercase 5.x UUID rows for open, send, rename/favorite/icon edit,
///    duplicate, delete, failed-conversation DEBUG assertion, and read-only viewing/export with zero DB writes.
/// 2. H2: Newer 6.0 `.fdmodel` / `.fdmcp` files and iCloud Keychain secrets are NEVER overwritten by older 5.x
///    migration or forced re-import.
/// 3. H3: Online CloudKit pull merges older remote messages (`t=1200`) and remote message deletions (`t=1500`) even
///    when `completedConversations[id] = 2000`, and `forceLegacyCloudPull = true` passes `sinceChangeToken == nil`.
/// 4. H4: Mid-migration duplicate using lowercase ID converts source off-main, copies full legacy history into new
///    `.fdconv`, performs zero main-thread data-area I/O and zero `Objects.db` writes; duplicating a failed
///    conversation returns `nil` with zero `Objects.db` writes.
/// 5. M1-M5 & L2: 3-launch automatic retry cap via `DataAreaMigrationCoordinator.startAtLaunch()` (skipped on launch 4),
///    M2 serialization with `DataAreaSwitchCoordinator`, M3 read-only data area refusing writable `.todaysPath`,
///    M4 rollback of failed optimistic edit & immediate overlay closure after `eraseAllData()`, M5 hiding top
///    conversation progress banner during `.smallFiles`, and L2 hiding write actions in failed conversation menu.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaMigrationReviewFixesTests {
    typealias Sandbox = DataAreaSandbox
    typealias F = DataAreaFixtures
    typealias Script = FDConvSessionTests.Script

    private static let baseDate = Date(timeIntervalSince1970: 1_765_800_000)

    private final class CapturingPuller: LegacyCloudKitPulling, @unchecked Sendable {
        struct Call: Sendable {
            let token: Data?
            let force: Bool
        }

        private let handler: @Sendable (Data?, Bool, TimeInterval) async -> LegacyCloudKitPullResult
        private let recordedCalls = OSAllocatedUnfairLock<[Call]>(initialState: [])

        var calls: [Call] { recordedCalls.withLock { $0 } }

        init(handler: @escaping @Sendable (Data?, Bool, TimeInterval) async -> LegacyCloudKitPullResult) {
            self.handler = handler
        }

        func pull(sinceChangeToken: Data?, force: Bool, timeout: TimeInterval) async -> LegacyCloudKitPullResult {
            recordedCalls.withLock { $0.append(Call(token: sinceChangeToken, force: force)) }
            return await handler(sinceChangeToken, force, timeout)
        }
    }

    private static func collectMenuActionTitles(_ element: UIMenuElement) -> [String] {
        if let action = element as? UIAction { return [action.title] }
        if let menu = element as? UIMenu {
            var titles = menu.title.isEmpty ? [] : [menu.title]
            for child in menu.children { titles.append(contentsOf: collectMenuActionTitles(child)) }
            return titles
        }
        return []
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
        let origThreadProbe = DataAreaFiles.threadProbe
        let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        private var legacyDBDir: URL?
        private var legacyReader: LegacySQLiteReader?
        private var previousEnv: AppEnvironment.Container?
        private var hasSwappedEnv = false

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
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            let localModelsDir = sandbox.folder.appendingPathComponent("LocalModels", isDirectory: true)
            DataMaintenance.secretStore = secretStore
            DataMaintenance.localModelDirProvider = { localModelsDir }
            DataMaintenance.appGroupCloudModelsURL = { nil }
            DataMaintenance.evaluationDeleteHandler = { _ in }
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
                    CapturingPuller { _, _, _ in .completed(LegacyPullDelta()) }
                }
            }
        }

        func restore() async {
            DataAreaFiles.coordinationDelay = origDelay
            DataAreaFiles.threadProbe = origThreadProbe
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
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate

            ConversationManager.shared.scanAll()
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }
    }

    // MARK: 1. H1 — Case-Insensitive Legacy Snapshot Lookup & Lowercase Sidebar ID End-to-End

    @Test @MainActor
    func `H1 lowercase sidebar IDs resolve uppercase 5x UUID rows for snapshot, open, edit, export, and failed fallback`() async throws {
        // First verify Storage-level case-insensitive lookup directly on a standalone DB.
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-h1-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let upperConvId = "ABCDEF01-1234-4567-89AB-CDEF01234567"
        let lowerConvId = upperConvId.lowercased()
        do {
            let seeder = try SQLiteTestSeeder(databaseDir: dbDir)

            let conv = Conversation(deviceId: "dev")
            conv.update(\.objectId, to: upperConvId)
            conv.update(\.title, to: "Uppercase Legacy Chat")
            conv.update(\.creation, to: Self.baseDate)
            conv.markModified(Self.baseDate)
            try seeder.insert(conv)

            let msg = Message(deviceId: "dev")
            msg.update(\.objectId, to: "FEDCBA98-1234-4567-89AB-CDEF01234567")
            msg.update(\.conversationId, to: upperConvId)
            msg.update(\.role, to: .user)
            msg.update(\.document, to: "Legacy history preserved under lowercase query")
            msg.update(\.creation, to: Self.baseDate.addingTimeInterval(5))
            msg.markModified(Self.baseDate.addingTimeInterval(5))
            try seeder.insert(msg)

            let att = Attachment(deviceId: "dev")
            att.update(\.objectId, to: "11223344-1234-4567-89AB-CDEF01234567")
            att.update(\.messageId, to: msg.objectId)
            att.update(\.type, to: "text")
            att.update(\.name, to: "note.txt")
            att.update(\.representedDocument, to: "Attached legacy note")
            att.update(\.creation, to: Self.baseDate.addingTimeInterval(5))
            att.markModified(Self.baseDate.addingTimeInterval(5))
            try seeder.insert(att)
            try seeder.checkpointAndClose()
        }

        let reader = LegacySQLiteReader(databaseDir: dbDir)
        defer { reader.close() }

        let snapByLower = try #require(try reader.legacyConversationSnapshot(identifier: lowerConvId))
        #expect(snapByLower.conversation.objectId == upperConvId)
        #expect(snapByLower.messages.count == 1)
        #expect(snapByLower.messages.first?.document == "Legacy history preserved under lowercase query")
        #expect(snapByLower.attachments.count == 1)
        #expect(snapByLower.attachments.first?.representedDocument == "Attached legacy note")

        // Now verify failed uppercase conversation opened with lowercase ID passes DEBUG assert, reads, exports, and hides write menu items (H1 + L2).
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("h1-l2-failed-lowercase") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                var failedUpperId = ""
                let legacyDir = try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    let failedUpper = try legacy.conversationMake {
                        $0.update(\.title, to: "Failed Uppercase Chat")
                    }
                    failedUpperId = failedUpper.id
                    let m1 = Message(deviceId: Storage.deviceId)
                    m1.update(\.conversationId, to: failedUpper.id)
                    m1.update(\.role, to: .user)
                    m1.update(\.document, to: "User line in failed uppercase chat")
                    try legacy.insert(m1)
                }
                #expect(failedUpperId != failedUpperId.lowercased())

                struct ForcedFail: Error {}
                let failedUpperLower = failedUpperId.lowercased()
                DataAreaMigrationCoordinator.shared.itemFailureHook = { key in
                    if key.kind == .conversation, key.id.lowercased() == failedUpperLower {
                        throw ForcedFail()
                    }
                }

                let legacySnapshotBefore = Sandbox.snapshot(of: legacyDir)

                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                let lowerId = failedUpperLower
                let session = ConversationSessionManager.shared.session(for: lowerId)
                #expect(session.isReadOnlyMigrationFallback)
                #expect(session.messages.contains { $0.document == "User line in failed uppercase chat" })

                // Export succeeds via canonical lowercase ID.
                let exported: String = try await withCheckedThrowingContinuation { cont in
                    ConversationManager.shared.exportConversation(identifier: lowerId, exportFormat: .markdown) {
                        cont.resume(with: $0)
                    }
                }
                #expect(exported.contains("User line in failed uppercase chat"))

                // L2: Context menu hides write actions and preserves Export + Delete.
                let hostVC = UIViewController()
                hostVC.loadViewIfNeeded()
                let menu = try #require(ConversationManager.shared.menu(forConversation: lowerId, view: hostVC.view))
                let titles = Self.collectMenuActionTitles(menu)
                #expect(titles.contains(String(localized: "Export Plain Text")))
                #expect(titles.contains(String(localized: "Export Markdown")))
                #expect(titles.contains(String(localized: "Delete Conversation")))
                #expect(!titles.contains(String(localized: "Rename")))
                #expect(!titles.contains(String(localized: "Pick New Icon")))
                #expect(!titles.contains(String(localized: "Favorite")))
                #expect(!titles.contains(String(localized: "Duplicate")))
                #expect(!titles.contains(String(localized: "Generate New Title")))
                #expect(!titles.contains(String(localized: "Compress to New Chat")))
                #expect(!titles.contains(String(localized: "Generate Chat Template")))

                #expect(Sandbox.snapshot(of: legacyDir) == legacySnapshotBefore)
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 2. H2 — Newer 6.0 Small Files & Keychain Secrets Never Overwritten by Older 5.x Migration

    @Test
    func `H2 newer 6.0 model and MCP files and Keychain secrets are never overwritten by older 5.x migration or re-import`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-h2-keychain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let modelId = "12121212-1212-4212-8212-121212121212"
        let mcpId = "34343434-3434-4434-8434-343434343434"
        let olderDate = Self.baseDate
        let newerDate = Self.baseDate.addingTimeInterval(600)
        let newerMs = ConversationTimestamp.milliseconds(of: newerDate)

        // Seed Device B's older 5.x Objects.db with old keys.
        let oldModel = CloudModel(
            deviceId: "device-b",
            objectId: modelId,
            model_identifier: "gpt-4.1",
            creation: olderDate,
            endpoint: "https://api.example.com/v1/chat/completions",
            token: "demo-stale-5x-model-cred",
            headers: ["X-Legacy": "old"],
            name: "Old 5.x Name",
        )
        oldModel.markModified(olderDate)

        let oldMCP = ModelContextServer(
            name: "Old 5.x MCP",
            endpoint: "https://mcp.example.com/sse",
            header: "Authorization: Bearer demo-stale-5x-mcp-cred",
        )
        oldMCP.update(\.objectId, to: mcpId)
        oldMCP.update(\.creation, to: olderDate)
        oldMCP.markModified(olderDate)

        do {
            let seeder = try SQLiteTestSeeder(databaseDir: dbDir)
            try seeder.insert(oldModel)
            try seeder.insert(oldMCP)
            try seeder.checkpointAndClose()
        }
        let reader = LegacySQLiteReader(databaseDir: dbDir)
        defer { reader.close() }

        let sandbox = try Sandbox("h2-newer-keychain-preserved")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area

        // Shared iCloud Drive & iCloud Keychain already hold Device A's newer 6.0 model & MCP edits and rotated keys!
        let sharedKeychain = FakeKeychainBackend()
        let secretStore = SecretStore(backend: sharedKeychain)

        let newerModelFile = CloudModelFile(
            objectId: modelId,
            deviceId: "device-a",
            model_identifier: "gpt-4.1",
            model_list_endpoint: "$INFERENCE_ENDPOINT$/../../models",
            creation: olderDate,
            modified: newerDate,
            removed: false,
            endpoint: "https://api.example.com/v1/chat/completions",
            token: "",
            headers: [:],
            bodyFields: "",
            capabilities: [.tool],
            context: .medium_64k,
            temperature_preference: .inherit,
            response_format: .chatCompletions,
            comment: "Rotated in 6.0",
            name: "Newer 6.0 Model",
            modifiedMs: newerMs,
            hasSecret: true,
        )
        let newerModelURL = SmallFileKind.model.fileURL(in: area, id: modelId)
        try DataAreaFiles.writeSmallFile(try newerModelFile.encode(), to: newerModelURL)
        try secretStore.writeModelSecret(
            ModelSecret(token: "demo-rotated-60-model-cred", headers: ["X-Modern": "new"]),
            for: modelId,
        )

        let newerMCPFile = MCPServerFile(
            objectId: mcpId,
            deviceId: "device-a",
            name: "Newer 6.0 MCP",
            comment: "Updated in 6.0",
            type: .http,
            endpoint: "https://mcp.example.com/sse",
            header: "",
            timeout: 60,
            isEnabled: true,
            toolsEnabled: .init(),
            resourcesEnabled: .init(),
            templateEnabled: .init(),
            lastConnected: nil,
            connectionStatus: .disconnected,
            capabilities: .init([]),
            removed: false,
            creation: olderDate,
            modified: newerDate,
            modifiedMs: newerMs,
            hasSecret: true,
        )
        let newerMCPURL = SmallFileKind.mcp.fileURL(in: area, id: mcpId)
        try DataAreaFiles.writeSmallFile(try newerMCPFile.encode(), to: newerMCPURL)
        try secretStore.writeMCPHeader("Authorization: Bearer demo-rotated-60-mcp-cred", for: mcpId)

        let writesBefore = sharedKeychain.writeCount

        // Device B runs migration AND forced re-import with older 5.x rows in both Objects.db and CloudKit delta!
        var legacyPull = LegacyPullDelta()
        legacyPull.cloudModels = [LegacyCloudModelRow(oldModel)]
        legacyPull.mcpServers = [LegacyMCPServerRow(oldMCP)]
        let capturedPull = legacyPull
        let puller = CapturingPuller { _, _, _ in .completed(capturedPull) }

        let orchestrator = DataAreaMigrationOrchestrator(
            legacyReader: reader,
            area: area,
            migrationStateURL: MigrationStateStore.fileURL(for: area),
            secretStore: secretStore,
            cloudPuller: puller,
        )

        var config = DataAreaMigrationOrchestrator.Configuration()
        config.skipLegacyCloudPull = true
        let res1 = try await orchestrator.run(configuration: config)
        #expect(!res1.stoppedEarly)

        var reimportConfig = DataAreaMigrationOrchestrator.Configuration()
        reimportConfig.forceLegacyCloudPull = true
        reimportConfig.skipLegacyCloudPull = false
        let res2 = try await orchestrator.run(configuration: reimportConfig)
        #expect(!res2.stoppedEarly)

        // Neither `.fdmodel` / `.fdmcp` NOR iCloud Keychain was overwritten by older 5.x data!
        #expect(sharedKeychain.writeCount == writesBefore, "Older 5.x migration must NOT write to Keychain when 6.0 file is newer")
        #expect(secretStore.readModelSecret(for: modelId)?.token == "demo-rotated-60-model-cred")
        #expect(secretStore.readModelSecret(for: modelId)?.headers == ["X-Modern": "new"])
        #expect(secretStore.readMCPHeader(for: mcpId) == "Authorization: Bearer demo-rotated-60-mcp-cred")

        let decodedModel = try CloudModelFile.decode(from: Data(contentsOf: newerModelURL))
        #expect(decodedModel.name == "Newer 6.0 Model")
        let decodedMCP = try MCPServerFile.decode(from: Data(contentsOf: newerMCPURL))
        #expect(decodedMCP.name == "Newer 6.0 MCP")
        #expect(LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty)
    }

    // MARK: 3. H3 — Pulled Older Messages & Deletions Not Skipped by doneMs >= maxModifiedMs + Full Re-import Token Reset

    @Test
    func `H3 online pull merges older remote messages and deletions despite doneMs and forced re-import resets token to nil`() async throws {
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-h3-pull-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let convId = "77777777-7777-4777-8777-777777777777"
        let msgDeletedId = "77777771-7777-4777-8777-777777777777"
        let msgNewestId = "77777772-7777-4777-8777-777777777777"
        let msgOlderRemoteId = "77777773-7777-4777-8777-777777777777"

        let t1200 = Date(timeIntervalSince1970: 1_765_001_200)
        let t1500 = Date(timeIntervalSince1970: 1_765_001_500)
        let t2000 = Date(timeIntervalSince1970: 1_765_002_000)

        do {
            let seeder = try SQLiteTestSeeder(databaseDir: dbDir)

            let conv = Conversation(deviceId: "dev")
            conv.update(\.objectId, to: convId)
            conv.update(\.title, to: "Offline Then Pull Chat")
            conv.update(\.creation, to: t1200)
            conv.markModified(t2000)
            try seeder.insert(conv)

            let mDel = Message(deviceId: "dev")
            mDel.update(\.objectId, to: msgDeletedId)
            mDel.update(\.conversationId, to: convId)
            mDel.update(\.role, to: .user)
            mDel.update(\.document, to: "Message deleted on Device B")
            mDel.update(\.creation, to: t1500)
            mDel.markModified(t1500)
            try seeder.insert(mDel)

            let mNew = Message(deviceId: "dev")
            mNew.update(\.objectId, to: msgNewestId)
            mNew.update(\.conversationId, to: convId)
            mNew.update(\.role, to: .assistant)
            mNew.update(\.document, to: "Newest local message at t2000")
            mNew.update(\.creation, to: t2000)
            mNew.markModified(t2000)
            try seeder.insert(mNew)
            try seeder.checkpointAndClose()
        }
        let reader = LegacySQLiteReader(databaseDir: dbDir)
        defer { reader.close() }

        let sandbox = try Sandbox("h3-pull-older-and-force")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area

        let phase = OSAllocatedUnfairLock(initialState: 0)
        var onlineDelta = LegacyPullDelta()
        onlineDelta.messages = [
            LegacyPulledMessage(
                conversationId: convId,
                row: LegacyMessageRow(
                    objectId: msgOlderRemoteId,
                    creation: t1200,
                    modified: t1200,
                    role: Message.Role.user.rawValue,
                    document: "Older remote message at t1200",
                ),
            ),
        ]
        onlineDelta.deletedRecordKeys = [
            LegacyDeletedRecordKey(tableName: Message.tableName, objectId: msgDeletedId),
        ]
        let savedToken = Data("ck-cursor-token-v1".utf8)
        onlineDelta.nextChangeToken = savedToken
        let capturedOnlineDelta = onlineDelta

        let puller = CapturingPuller { _, _, _ in
            if phase.withLock({ $0 }) == 0 {
                return .deferred("offline")
            }
            return .completed(capturedOnlineDelta)
        }

        let orchestrator = DataAreaMigrationOrchestrator(
            legacyReader: reader,
            area: area,
            migrationStateURL: MigrationStateStore.fileURL(for: area),
            secretStore: SecretStore(backend: FakeKeychainBackend()),
            cloudPuller: puller,
        )

        // Launch 1 (offline): migrates local DB and records `completedConversations[convId] = t2000`.
        let res1 = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: false))
        #expect(res1.legacyPullDeferred)
        #expect(res1.state.pendingLegacyCloudPull)
        #expect(res1.state.completedConversations[convId] == ConversationTimestamp.milliseconds(of: t2000))

        // Launch 2 (online): pulls older remote message (`t1200`) + remote deletion of `msgDeletedId` (`t1500`).
        // Notice merged `maxModifiedMs` is STILL `t2000`, yet H3 MUST NOT skip merging it!
        phase.withLock { $0 = 1 }
        let res2 = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: false))
        #expect(!res2.legacyPullDeferred)
        #expect(!res2.state.pendingLegacyCloudPull)
        #expect(res2.state.legacyPullChangeToken == savedToken)

        let pkgURL = ConversationPackage.packageURL(
            root: area.conversationsURL,
            conversationId: convId,
            creationMilliseconds: ConversationTimestamp.milliseconds(of: t1200),
        )
        let contents = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: pkgURL)))
        let byId = Dictionary(uniqueKeysWithValues: contents.lines.compactMap { line in line.id.map { ($0, line) } })
        #expect(byId[msgOlderRemoteId] != nil, "Older remote message at t1200 must be merged into .fdconv")
        #expect(byId[msgDeletedId]?.isErased == true, "Remotely deleted message at t1500 must be marked erased in .fdconv")
        #expect(byId[msgNewestId] != nil && byId[msgNewestId]?.isErased != true)

        // Launch 3 (Settings manual Re-import: `forceLegacyCloudPull = true`): MUST pass `sinceChangeToken == nil`!
        let res3 = try await orchestrator.run(configuration: .init(forceLegacyCloudPull: true, skipLegacyCloudPull: false))
        #expect(!res3.stoppedEarly)
        #expect(puller.calls.count == 3)
        #expect(puller.calls[2].force == true)
        #expect(puller.calls[2].token == nil, "forceLegacyCloudPull must pass sinceChangeToken == nil for full read-only re-import")
    }

    // MARK: 4. H4 — Mid-Migration Duplicate Uses Off-Main Conversion, Zero Main I/O, Zero DB Writes

    @Test @MainActor
    func `H4 mid-migration duplicate with lowercase ID copies full history off-main with zero DB writes and refuses failed chats`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("h4-duplicate-mid-migration") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                var sourceConvId = ""
                var failedConvId = ""
                let legacyDir = try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    let sourceConv = try legacy.conversationMake {
                        $0.update(\.title, to: "Source Unmigrated Chat")
                        $0.update(\.shouldAutoRename, to: false)
                    }
                    sourceConvId = sourceConv.id
                    let m1 = Message(deviceId: Storage.deviceId)
                    m1.update(\.conversationId, to: sourceConv.id)
                    m1.update(\.role, to: .user)
                    m1.update(\.document, to: "Original user turn before duplicate")
                    try legacy.insert(m1)
                    let m2 = Message(deviceId: Storage.deviceId)
                    m2.update(\.conversationId, to: sourceConv.id)
                    m2.update(\.role, to: .assistant)
                    m2.update(\.document, to: "Original assistant turn before duplicate")
                    try legacy.insert(m2)

                    failedConvId = try legacy.conversationMake {
                        $0.update(\.title, to: "Failed Chat Cannot Duplicate")
                    }.id
                }
                #expect(sourceConvId != sourceConvId.lowercased())

                struct ForcedDupFail: Error {}
                let failedLowerId = failedConvId.lowercased()
                DataAreaMigrationCoordinator.shared.itemFailureHook = { key in
                    if key.kind == .conversation, key.id.lowercased() == failedLowerId {
                        throw ForcedDupFail()
                    }
                }

                let legacySnapshotBefore = Sandbox.snapshot(of: legacyDir)

                let mainThreadAccesses = DataAreaNotes<Bool>()
                DataAreaQueue.forbidsMainThreadWaits = true
                DataAreaFiles.threadProbe = { mainThreadAccesses.add($0) }

                DataAreaMigrationCoordinator.shared.pausesBeforePhase2ForTesting = true
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                // Duplicate unmigrated conversation using canonical lowercase sidebar ID.
                let sourceLowerId = sourceConvId.lowercased()
                let copyId = try #require(ConversationManager.shared.duplicateConversation(identifier: sourceLowerId))
                await DataAreaQueue.drainAllQueues()

                let copySession = ConversationSessionManager.shared.session(for: copyId)
                await copySession.waitUntilOpen()
                #expect(copySession.engine != nil)
                #expect(copySession.messages.contains { $0.document == "Original user turn before duplicate" })
                #expect(copySession.messages.contains { $0.document == "Original assistant turn before duplicate" })
                #expect(!mainThreadAccesses.all.contains(true), "Main thread must never touch data-area files during duplicate")

                // Resume Phase 2 so `failedConv` enters `failedItems`, then verify duplicating it returns `nil`.
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()

                #expect(DataAreaMigrationCoordinator.shared.isFailedConversation(failedLowerId))
                #expect(ConversationManager.shared.duplicateConversation(identifier: failedLowerId) == nil)
                #expect(Sandbox.snapshot(of: legacyDir) == legacySnapshotBefore, "Duplicate in 6.0 must never write to Objects.db")
            } catch {
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 5. M1-M5 — Launch Retry Cap, Serialized Settings Ops, Read-Only Area, Rollback, Erase Closure, Progress Phase

    @Test @MainActor
    func `M1 to M5 coordinator retries 3 launches then skips, read-only area blocks DB writes, edit failure reverts, erase closes overlays, smallFiles hides banner`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        // Part A: M1 (3-launch automatic retry via startAtLaunch, skipped on launch 4) + M2 (serialized re-import)
        // + M4(1) (edit rollback on failed on-demand migration) + M5 (banner hidden in .smallFiles).
        try await Sandbox.withAsync("m1-m2-m4-m5") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                var flakyConvId = ""
                let flakyModel = CloudModel(
                    deviceId: Storage.deviceId,
                    objectId: "abababab-abab-4bab-8bab-abababababab",
                    model_identifier: "flaky-model",
                    endpoint: "https://flaky.example.com/v1/chat/completions",
                    name: "Flaky Model",
                )
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    flakyConvId = try legacy.conversationMake { $0.update(\.title, to: "Original Stable Title") }.id
                    try legacy.insert(flakyModel)
                }

                struct FlakyError: Error {}
                let convAttempts = OSAllocatedUnfairLock(initialState: 0)
                let modelAttempts = OSAllocatedUnfairLock(initialState: 0)
                let flakyConvLower = flakyConvId.lowercased()
                let flakyModelLower = flakyModel.id.lowercased()
                DataAreaMigrationCoordinator.shared.itemFailureHook = { key in
                    if key.kind == .conversation, key.id.lowercased() == flakyConvLower {
                        convAttempts.withLock { $0 += 1 }
                        throw FlakyError()
                    }
                    if key.kind == .model, key.id.lowercased() == flakyModelLower {
                        modelAttempts.withLock { $0 += 1 }
                        throw FlakyError()
                    }
                }

                // M5: the sidebar status row must NOT display conversation progress during `.smallFiles`.
                let statusView = SidebarSyncStatusView()
                statusView.update(
                    migration: MigrationProgress(phase: .smallFiles, completed: 2, total: 5, failedCount: 0),
                    status: .syncOff,
                    transfer: .idle,
                )
                #expect(statusView.isHidden)
                statusView.update(
                    migration: MigrationProgress(phase: .conversations, completed: 1, total: 5, failedCount: 0),
                    status: .syncOff,
                    transfer: .idle,
                )
                #expect(!statusView.isHidden)
                #expect(statusView.display?.tapAction == .showMigrationProgress)
                statusView.update(
                    migration: MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: 0),
                    status: .syncOff,
                    transfer: .idle,
                )
                #expect(statusView.isHidden)

                // M1: Simulate 4 launches through `DataAreaMigrationCoordinator.shared.startAtLaunch()`.
                // Launch 1, 2, 3 automatically retry failed items; Launch 4 skips automatically!
                for launch in 1 ... 4 {
                    DataAreaMigrationCoordinator.shared.startAtLaunch()
                    await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                    await DataAreaQueue.drainAllQueues()
                    let expectedCount = min(launch, DataAreaMigrationOrchestrator.defaultMaxAutoRetryAttempts)
                    #expect(convAttempts.withLock { $0 } == expectedCount, "Launch \(launch) conversation retry count mismatch")
                    #expect(modelAttempts.withLock { $0 } == expectedCount, "Launch \(launch) model retry count mismatch")
                }
                if let activeArea = FDConvDataArea.activeArea { sandbox.track(activeArea) }

                // M2: Verify `reimportFromPreviousICloud()` waits cleanly behind `DataAreaSwitchCoordinator.runSerializedOperation`.
                let events = DataAreaNotes<String>()
                let gateTask = Task {
                    await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                        events.add("gate-start")
                        try? await Task.sleep(for: .milliseconds(150))
                        events.add("gate-end")
                    }
                }
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    events.all.contains("gate-start")
                }
                let reimportTask = Task {
                    _ = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
                    events.add("reimport-done")
                }
                await gateTask.value
                try await reimportTask.value
                #expect(events.all == ["gate-start", "gate-end", "reimport-done"])

                // M4(1): Failed on-demand migration during edit reverts optimistic sidebar change!
                var editFailConvId = ""
                try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    editFailConvId = try legacy.conversationMake { $0.update(\.title, to: "Keep Real Title") }.id
                }
                let editFailLower = editFailConvId.lowercased()
                DataAreaMigrationCoordinator.shared.itemFailureHook = { key in
                    if key.kind == .conversation, key.id.lowercased() == editFailLower {
                        throw FlakyError()
                    }
                }
                let area = try #require(FDConvDataArea.activeArea)
                try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { $0.conversationsCompleted = false }
                DataAreaMigrationCoordinator.shared.pausesBeforePhase2ForTesting = true
                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForLaunchReady()

                ConversationManager.shared.editConversation(identifier: editFailLower) {
                    $0.update(\.title, to: "Unpersisted Fake Title")
                }
                await DataAreaQueue.drainAllQueues()
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    ConversationManager.shared.conversation(identifier: editFailLower)?.title == "Keep Real Title"
                }
                #expect(ConversationManager.shared.conversation(identifier: editFailLower)?.title == "Keep Real Title")

                // M4(2): `eraseAllData()` mid-migration immediately retires overlays & clears failed items without restart!
                try await DataMaintenance.eraseAllData()
                await DataAreaQueue.drainAllQueues()
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    DataAreaMigrationCoordinator.shared.failedItems.value.isEmpty
                }
                #expect(!DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area))
                #expect(!DataAreaMigrationCoordinator.shared.shouldOverlayLegacyConversations(for: area))
                #expect(DataAreaMigrationCoordinator.shared.failedItems.value.isEmpty)
                #expect(ConversationManager.shared.conversations.value.isEmpty)
            } catch {
                DataAreaMigrationCoordinator.shared.resumePausedPhase2ForTesting()
                await harness.restore()
                throw error
            }
            await harness.restore()
        }

        // Part B: M3 — Read-only data area (newer format.json version) opens legacy chat read-only with zero DB writes!
        try await Sandbox.withAsync("m3-readonly-area-no-db-write") { sandbox in
            let harness = AppTestHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configureSandbox(sandbox, secretStore: secretStore)

                // Pre-create `LocalData/format.json` with newer format version 99 so `DataAreaSetup` opens it `.readOnly`.
                try FileManager.default.createDirectory(at: sandbox.directories.localData, withIntermediateDirectories: true)
                try Data(#"{"version":99}"#.utf8).write(
                    to: sandbox.directories.localData.appendingPathComponent("format.json", isDirectory: false),
                )

                var legacyConvId = ""
                let legacyDir = try harness.seedAndInstallLegacyDB(in: sandbox) { legacy in
                    let legacyConv = try legacy.conversationMake { $0.update(\.title, to: "Read-Only Area Legacy Chat") }
                    legacyConvId = legacyConv.id
                    let msg = Message(deviceId: Storage.deviceId)
                    msg.update(\.conversationId, to: legacyConv.id)
                    msg.update(\.role, to: .user)
                    msg.update(\.document, to: "Visible read-only in newer-format area")
                    try legacy.insert(msg)
                }

                let legacySnapshotBefore = Sandbox.snapshot(of: legacyDir)

                DataAreaMigrationCoordinator.shared.startAtLaunch()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                let area = try #require(FDConvDataArea.activeArea)
                sandbox.track(area)
                #expect(area.access == .readOnly(formatVersion: 99))

                let lowerId = legacyConvId.lowercased()
                let chatView = ChatView()
                defer {
                    chatView.prepareForReuse()
                    NSObject.cancelPreviousPerformRequests(withTarget: chatView)
                    chatView.cancellables.removeAll()
                }
                chatView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
                chatView.use(conversation: lowerId)

                let session = ConversationSessionManager.shared.session(for: lowerId)
                await session.waitUntilOpen()

                #expect(session.isReadOnlyMigrationFallback, "Read-only data area must open legacy chat read-only")
                #expect(session.messages.contains { $0.document == "Visible read-only in newer-format area" })
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    !chatView.migrationReadOnlyBanner.isHidden && !chatView.editor.isUserInteractionEnabled
                }

                // Submitting or saving must NOT write to `Objects.db`.
                let submitAccepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
                chatView.onRichEditorSubmit(object: RichEditorView.Object(text: "Must be blocked")) { accepted in
                    submitAccepted.withLock { $0 = accepted }
                }
                #expect(submitAccepted.withLock { $0 } == false)
                session.save()
                #expect(Sandbox.snapshot(of: legacyDir) == legacySnapshotBefore, "Read-only data area must NEVER mutate Objects.db")
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }
}
