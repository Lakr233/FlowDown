import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 6 (App-level switching, Settings UI, and DataMaintenance tests):
/// - Live switching Local <-> iCloud via `DataAreaSwitchCoordinator` under slowed I/O with zero main-thread waits.
/// - Live iCloud account switching via `.NSUbiquityIdentityDidChange` (same-account re-archived token preserves index;
///   different account switches live and isolates conversations/models/index per account).
/// - Settings UI (`DataControlController` & `MaintenanceController`): shows live sync status + Advanced Data
///   Protection footer + unreadable file warnings, offers "Reset and Delete iCloud Data", zero legacy Database rows,
///   and zero middle dots.
/// - `DataMaintenance.eraseAllData()`, `deleteICloudData()`, and `reset()` on 6.0 file + Keychain storage.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaSettingsMaintenanceTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    private static func allLabels(in view: UIView) -> [UILabel] {
        var result: [UILabel] = []
        if let label = view as? UILabel { result.append(label) }
        for sub in view.subviews {
            result.append(contentsOf: allLabels(in: sub))
        }
        return result
    }

    /// Waits for a newly created conversation's `FDConvSession` open + initial `prepareSystemPrompt()` save to finish
    /// writing before taking a byte-exact snapshot or running maintenance.
    @MainActor
    private static func waitForSessionFlushed(_ conversationId: Conversation.ID) async {
        for _ in 0 ..< 100 {
            await DataAreaQueue.drainAllQueues()
            if ConversationSessionManager.shared.cachedSession(for: conversationId)?.engine?.isOpening != true {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        await DataAreaQueue.drainAllQueues()
    }

    /// Captures and restores global app state around each test cleanly so suites never leak into one another.
    @MainActor
    private final class AppTestHarness {
        let origRootSource = FDConvSession.packageRootSource
        let origPrepare = ConversationManager.prepareDataAreaAtLaunch
        let origSyncEnabled = SyncSettings.isSyncEnabled
        let origGuide = ConversationManager.shouldShowGuideMessage
        let origModelSecrets = ModelManager.shared.secretStore
        let origMCPSecrets = MCPService.shared.secretStore
        let origMCPFactory = MCPService.shared.connectionFactory
        let origForbids = DataAreaQueue.forbidsMainThreadWaits
        let origDelay = DataAreaFiles.coordinationDelay
        let origSlowObserver = DataAreaQueue.slowMainThreadWaitObserver
        let origSlowThreshold = DataAreaQueue.slowMainThreadWait
        let origThreadProbe = DataAreaFiles.threadProbe
        let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        private var legacyReader: LegacySQLiteReader?
        private var previousEnv: AppEnvironment.Container?
        private var hasSwappedEnv = false

        init(sandbox: Sandbox? = nil) {
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            if let sandbox {
                let emptyDir = sandbox.folder.appendingPathComponent("EmptyLegacyDB-\(UUID().uuidString)", isDirectory: true)
                let reader = LegacySQLiteReader(databaseDir: emptyDir)
                legacyReader = reader
                previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
                hasSwappedEnv = true
            }
        }

        func installLegacyReader(_ reader: LegacySQLiteReader) {
            legacyReader?.close()
            legacyReader = reader
            let prev = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
            if !hasSwappedEnv {
                previousEnv = prev
                hasSwappedEnv = true
            }
        }

        func restore() async {
            DataAreaFiles.coordinationDelay = origDelay
            DataAreaFiles.threadProbe = origThreadProbe
            DataAreaQueue.slowMainThreadWaitObserver = origSlowObserver
            DataAreaQueue.slowMainThreadWait = origSlowThreshold
            DataAreaQueue.forbidsMainThreadWaits = origForbids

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
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate

            ConversationManager.shared.scanAll()
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            MCPService.shared.updateFromDatabase()
            ChatTemplateManager.shared.reloadFromStorage()
        }
    }

    // MARK: 1. Live Local <-> iCloud Switch Without Blocking Main Thread

    @Test @MainActor
    func `live Local to iCloud and back switching merges data, updates per-root index and small files, and never blocks main`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("live-switch-coordinator") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)
            let slowWaits = DataAreaNotes<(String, TimeInterval)>()
            let mainThreadAccesses = DataAreaNotes<Bool>()

            let envState = OSAllocatedUnfairLock<Bool>(initialState: true)
            let container = sandbox.container
            let directories = sandbox.directories

            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { syncEnabled in
                let iCloudAvailable = envState.withLock { $0 }
                return DataAreaEnvironment(
                    ubiquityContainer: iCloudAvailable ? container : nil,
                    ubiquityIdentityToken: Sandbox.tokenA,
                    syncEnabled: syncEnabled,
                    isDebug: false,
                )
            }
            FDConvSession.packageRootSource = .init(
                resolve: { try FDConvDataArea.conversationsRoot() },
                state: { FDConvDataArea.rootState() },
            )
            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            SyncSettings.setSyncEnabled(false)

            DataAreaQueue.forbidsMainThreadWaits = true
            DataAreaQueue.slowMainThreadWait = 0.1
            DataAreaQueue.slowMainThreadWaitObserver = { op, sec in slowWaits.add((op, sec)) }
            DataAreaFiles.threadProbe = { onMain in mainThreadAccesses.add(onMain) }
            DataAreaFiles.coordinationDelay = 0.05

            do {
                // Start on LocalDataArea.
                let initial = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(initial.area)
                #expect(initial.area.kind == .local)
                await ConversationManager.switchDataArea(to: initial.area)
                await SmallFilesCoordinator.shared.activate(area: initial.area, secretStore: secretStore)

                // Create local conversation, cloud model, MCP server, and template.
                let localConv = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Local Created Chat")
                    $0.update(\.shouldAutoRename, to: false)
                }
                let localModel = CloudModel(
                    deviceId: "dev",
                    model_identifier: "local/m1",
                    endpoint: "https://local.invalid/v1/chat/completions",
                    token: "local-secret-tok",
                    name: "Local Switch Model",
                )
                ModelManager.shared.insertCloudModel(localModel)
                let localMCP = MCPService.shared.create {
                    $0.update(\.name, to: "Local Switch MCP")
                    $0.update(\.endpoint, to: "https://local-mcp.invalid/mcp")
                    $0.update(\.header, to: #"{"Authorization":"Bearer mcp-local"}"#)
                }
                let localTemplate = ChatTemplate(
                    id: UUID(),
                    name: "Local Switch Template",
                    avatar: Data([1]),
                    prompt: "Prompt from local",
                    inheritApplicationPrompt: true,
                )
                ChatTemplateManager.shared.addTemplate(localTemplate)
                await Self.waitForSessionFlushed(localConv.id)

                // Switch Sync ON (Local -> iCloud)!
                let enableOutcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
                guard case let .switched(iCloudArea, mergeReport) = enableOutcome else {
                    Issue.record("expected switched outcome to iCloud, got \(enableOutcome)")
                    await harness.restore()
                    return
                }
                sandbox.track(iCloudArea)
                #expect(iCloudArea.kind == .iCloud)
                #expect(SyncSettings.isSyncEnabled == true)
                #expect(mergeReport.conversationsCopied >= 1)
                #expect(mergeReport.smallFilesCopied >= 3)
                #expect(FDConvDataArea.activeArea?.kind == .iCloud)
                #expect(SmallFilesCoordinator.shared.activeArea?.kind == .iCloud)
                #expect(F.exists(directories.indexFileURL(forIdentity: iCloudArea.identity)))

                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                #expect(ConversationManager.shared.conversations.value[localConv.id]?.title == "Local Created Chat")
                #expect(ModelManager.shared.cloudModel(identifier: localModel.id)?.name == "Local Switch Model")
                #expect(ModelManager.shared.cloudModel(identifier: localModel.id)?.token == "local-secret-tok")
                #expect(MCPService.shared.server(with: localMCP.id)?.name == "Local Switch MCP")
                #expect(ChatTemplateManager.shared.template(for: localTemplate.id)?.name == "Local Switch Template")
                #expect(DataAreaSyncStatusMonitor.shared.status.value == .synced)

                // Add a new conversation while on iCloud, then switch Sync OFF (iCloud -> Local)!
                let iCloudConv = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "iCloud Added Chat")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await Self.waitForSessionFlushed(iCloudConv.id)
                let iCloudSnapshotBeforeDisable = Sandbox.snapshot(of: iCloudArea.rootURL)

                let disableOutcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(false)
                guard case let .switched(localAgain, copyReport) = disableOutcome else {
                    Issue.record("expected switched outcome to local, got \(disableOutcome)")
                    await harness.restore()
                    return
                }
                sandbox.track(localAgain)
                #expect(localAgain.kind == .local)
                #expect(SyncSettings.isSyncEnabled == false)
                #expect(copyReport.conversationsCopied >= 2)
                #expect(Sandbox.snapshot(of: iCloudArea.rootURL) == iCloudSnapshotBeforeDisable, "turning sync OFF never mutates iCloud")
                #expect(DataAreaSyncStatusMonitor.shared.status.value == .syncOff)

                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                #expect(ConversationManager.shared.conversations.value[localConv.id]?.title == "Local Created Chat")
                #expect(ConversationManager.shared.conversations.value[iCloudConv.id]?.title == "iCloud Added Chat")
                #expect(ModelManager.shared.cloudModel(identifier: localModel.id)?.name == "Local Switch Model")

                // Turn sync ON while iCloud Drive is unavailable -> stays local, persists sync=true, reports `.iCloudDriveDisabled`.
                envState.withLock { $0 = false }
                let unavailableOutcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
                guard case let .stayedLocal(stayedArea, status) = unavailableOutcome else {
                    Issue.record("expected stayedLocal when iCloud Drive unavailable, got \(unavailableOutcome)")
                    await harness.restore()
                    return
                }
                #expect(SyncSettings.isSyncEnabled == true)
                #expect(stayedArea?.kind == .local)
                #expect(status == .iCloudDriveDisabled)
                #expect(DataAreaSyncStatusMonitor.shared.status.value == .iCloudDriveDisabled)

                #expect(slowWaits.all.isEmpty, "zero main-thread waits > 100ms during switches: \(slowWaits.all)")
                #expect(!mainThreadAccesses.all.contains(true), "zero coordinated file accesses on main thread")
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 2. Live Account Switch via .NSUbiquityIdentityDidChange

    @Test @MainActor
    func `simulated NSUbiquityIdentityDidChange preserves same account on token re-archive and switches live on second account`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("live-account-switch") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let containerA = sandbox.folder.appendingPathComponent("containerA", isDirectory: true)
            let containerB = sandbox.folder.appendingPathComponent("containerB", isDirectory: true)
            try FileManager.default.createDirectory(at: containerA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: containerB, withIntermediateDirectories: true)

            let tokenAv1 = try NSKeyedArchiver.archivedData(
                withRootObject: DataAreaSwitchTests.FakeUbiquityToken(accountId: "acct-A", archiveSalt: "v1"),
                requiringSecureCoding: false,
            )
            let tokenAv2 = try NSKeyedArchiver.archivedData(
                withRootObject: DataAreaSwitchTests.FakeUbiquityToken(accountId: "acct-A", archiveSalt: "v2"),
                requiringSecureCoding: false,
            )
            let tokenB = try NSKeyedArchiver.archivedData(
                withRootObject: DataAreaSwitchTests.FakeUbiquityToken(accountId: "acct-B", archiveSalt: "v2"),
                requiringSecureCoding: false,
            )

            // Pre-seed Account B with its own conversation so we verify Account B's data loads live after switch!
            let bRoot = containerB.appendingPathComponent("FlowDown", isDirectory: true)
            let bConvDir = bRoot.appendingPathComponent("Conversations", isDirectory: true)
            try FileManager.default.createDirectory(at: bConvDir, withIntermediateDirectories: true)
            let convBId = F.newId()
            let convBMs = F.creationMs + 20_000
            var convBFile = try F.jsonl(id: convBId, entries: [], creationMs: convBMs)
            convBFile = try ConversationFileWriter.appending(
                ConversationEntry(
                    id: F.newId(),
                    parentId: nil,
                    timestamp: ConversationTimestamp.string(milliseconds: convBMs + 1),
                    body: .sessionInfo(name: "Account B Exclusive Chat"),
                ),
                to: convBFile,
            )
            try ConversationPackage.write(
                jsonl: convBFile,
                attachments: [:],
                to: ConversationPackage.packageURL(root: bConvDir, conversationId: convBId, creationMilliseconds: convBMs),
            )

            let activeEnv = OSAllocatedUnfairLock<DataAreaEnvironment>(
                initialState: DataAreaEnvironment(ubiquityContainer: containerA, ubiquityIdentityToken: tokenAv1, syncEnabled: true, isDebug: false),
            )
            let directories = sandbox.directories
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { _ in activeEnv.withLock { $0 } }
            FDConvSession.packageRootSource = .init(
                resolve: { try FDConvDataArea.conversationsRoot() },
                state: { FDConvDataArea.rootState() },
            )
            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            SyncSettings.setSyncEnabled(true)

            do {
                let first = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(first.area)
                let identityA = first.area.identity
                await ConversationManager.switchDataArea(to: first.area)
                await SmallFilesCoordinator.shared.activate(area: first.area, secretStore: secretStore)

                let convA = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Account A Chat")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await DataAreaQueue.drainAllQueues()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                #expect(ConversationManager.shared.conversations.value[convA.id]?.title == "Account A Chat")

                let indexA = try #require(ConversationManager.shared.files.activeIndex)

                // 1. OS-upgrade re-archived token for SAME Account A -> stays on Account A, preserves identity & index!
                activeEnv.withLock {
                    $0 = DataAreaEnvironment(ubiquityContainer: containerA, ubiquityIdentityToken: tokenAv2, syncEnabled: true, isDebug: false)
                }
                NotificationCenter.default.post(name: .NSUbiquityIdentityDidChange, object: nil)
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    FDConvDataArea.activeResult?.state.ubiquityIdentityToken == tokenAv2
                }
                #expect(FDConvDataArea.activeArea?.identity == identityA)
                #expect(ConversationManager.shared.files.activeIndex === indexA, "index not rebuilt for same account")
                #expect(ConversationManager.shared.conversations.value[convA.id]?.title == "Account A Chat")

                // 2. Switch to Account B and post `.NSUbiquityIdentityDidChange` -> live switch without relaunch!
                activeEnv.withLock {
                    $0 = DataAreaEnvironment(ubiquityContainer: containerB, ubiquityIdentityToken: tokenB, syncEnabled: true, isDebug: false)
                }
                NotificationCenter.default.post(name: .NSUbiquityIdentityDidChange, object: nil)
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    FDConvDataArea.activeArea?.rootURL.standardizedFileURL.path == bRoot.standardizedFileURL.path
                        && ConversationManager.shared.conversations.value[convBId]?.title == "Account B Exclusive Chat"
                }
                let areaB = try #require(FDConvDataArea.activeArea)
                sandbox.track(areaB)
                #expect(areaB.identity != identityA)
                #expect(ConversationManager.shared.conversations.value[convA.id] == nil, "Account A chat isolated from Account B")
                #expect(ConversationManager.shared.conversations.value[convBId]?.title == "Account B Exclusive Chat")
                #expect(F.exists(directories.indexFileURL(forIdentity: identityA)))
                #expect(F.exists(directories.indexFileURL(forIdentity: areaB.identity)))
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 3. Settings UI (DataControlController & MaintenanceController)

    @Test @MainActor
    func `Settings DataControl shows 6.0 sync status, warnings, ADP footer, and has no legacy Database rows`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        await ConversationManager.shared.files.resetAndStopReconciler()
        let harness = AppTestHarness()
        let monitor = DataAreaSyncStatusMonitor.shared
        monitor.syncEnabledProvider = { false }
        monitor.activeAreaProvider = { nil }
        monitor.downloadingCountProvider = { 0 }
        monitor.unreadableSummaryProvider = { .empty }

        do {
            SyncSettings.setSyncEnabled(true)
            #expect(SettingController.SettingContent.MaintenanceController.canDeleteICloudDataOnReset() == true)

            let vc6 = SettingController.SettingContent.DataControlController()
            vc6.loadViewIfNeeded()
            // Drain initial `start()` refresh and any queued main-queue manager notifications before driving synthetic statuses.
            try? await Task.sleep(for: .milliseconds(50))
            _ = await monitor.refreshNow()

            #expect(vc6.syncToggleRow != nil)
            #expect(vc6.syncFooterView != nil)
            #expect(!Self.allLabels(in: vc6.view).compactMap(\.text).contains(String(localized: "Sync Status")))
            #expect(vc6.unreadableWarningContainer?.isHidden == true, "warning hidden when unreadable count is 0")

            // Verify Advanced Data Protection footer text is present and legacy Database section is absent.
            let labels6 = Self.allLabels(in: vc6.view).compactMap(\.text)
            let footerText = DataSyncFooterModel.footerText(
                migration: DataAreaMigrationCoordinator.shared.progress.value,
                status: monitor.status.value,
                transfer: monitor.transfer.value,
            )
            #expect(labels6.contains(footerText))
            #expect(!labels6.contains { $0 == String(localized: "Import Database") })
            #expect(!labels6.contains { $0 == String(localized: "Export Database") })
            #expect(!labels6.contains { $0 == String(localized: "Database") })
            // "Migrate Data" and "Delete Old Data" live on the Maintenance page, not on the Data page.
            #expect(!labels6.contains(String(localized: "Migrate Data")))
            #expect(!labels6.contains(String(localized: "Delete Old Data")))
            #expect(labels6.contains(String(localized: "Maintenance")))
            let maintenance = SettingController.SettingContent.MaintenanceController()
            maintenance.loadViewIfNeeded()
            let maintenanceLabels = Self.allLabels(in: maintenance.view).compactMap(\.text)
            #expect(maintenanceLabels.contains(String(localized: "Migrate Data")))
            #expect(maintenanceLabels.contains(String(localized: "Delete Old Data")))
            #expect(maintenance.reimportICloudRow != nil)
            #expect(maintenance.deleteLegacyDataRow != nil)
            #expect(labels6.contains { $0 == String(localized: "Maintenance") })

            // Verify live status updates propagate to the footer's first sentence.
            for status: DataAreaSyncStatus in [
                .notSignedIn,
                .iCloudDriveDisabled,
                .readOnlyNewerFormat(version: 2),
                .storageFull,
                .downloading(count: 2),
                .synced,
            ] {
                monitor.status.send(status)
                let expected = DataSyncFooterModel.footerText(
                    migration: DataAreaMigrationCoordinator.shared.progress.value,
                    status: status,
                    transfer: monitor.transfer.value,
                )
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    vc6.syncFooterView?.titleLabel.text == expected
                }
            }

            // While conversations move, the footer uses the sidebar wording.
            monitor.status.send(.synced)
            monitor.transfer.send(DataAreaSyncTransfer(uploadingConversations: 3, downloadingConversations: 0))
            try await ConvTest.waitUntil(timeout: .seconds(3)) {
                vc6.syncFooterView?.titleLabel.text == DataSyncFooterModel.footerText(
                    migration: DataAreaMigrationCoordinator.shared.progress.value,
                    status: .synced,
                    transfer: DataAreaSyncTransfer(uploadingConversations: 3, downloadingConversations: 0),
                )
            }
            monitor.transfer.send(.idle)
            try await ConvTest.waitUntil(timeout: .seconds(3)) {
                vc6.syncFooterView?.titleLabel.text == DataSyncFooterModel.footerText(
                    migration: DataAreaMigrationCoordinator.shared.progress.value,
                    status: .synced,
                    transfer: .idle,
                )
            }

            // Verify unreadable files warning row becomes visible when counts > 0 and hides again when 0.
            let warningSummary = DataAreaUnreadableSummary(conversations: 1, models: 2, mcpServers: 1, templates: 1)
            monitor.unreadableSummary.send(warningSummary)
            try await ConvTest.waitUntil(timeout: .seconds(3)) {
                vc6.unreadableWarningContainer?.isHidden == false
                    && vc6.unreadableWarningRow?.value == "5"
            }
            #expect(vc6.unreadableWarningRow?.descriptionLabel.text == warningSummary.localizedDescription)

            // Verify ZERO middle dots (` · ` or `•`) in any rendered label across the entire Settings page!
            for text in Self.allLabels(in: vc6.view).compactMap(\.text) {
                #expect(!text.contains(" · "), "forbidden middle dot in Settings label: \(text)")
                #expect(!text.contains("•"), "forbidden bullet dot in Settings label: \(text)")
            }

            monitor.unreadableSummary.send(.empty)
            try await ConvTest.waitUntil(timeout: .seconds(3)) {
                vc6.unreadableWarningContainer?.isHidden == true
            }
        } catch {
            await harness.restore()
            throw error
        }
        await harness.restore()
    }

    // MARK: 4. DataMaintenance.eraseAllData() (6.0)

    @Test @MainActor
    func `eraseAllData in 6.0 writes markers including DB overlay, wipes FlowDown Keychain keeping OAuth, cleans local state, leaves Objects.db untouched`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("maintenance-erase-all") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let setup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
            let area = setup.area
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            let fakeAppGroupDir = sandbox.folder.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
            let fakeLocalModelDir = sandbox.folder.appendingPathComponent("LocalModels", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeAppGroupDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: fakeLocalModelDir, withIntermediateDirectories: true)
            try Data("app-group-copy".utf8).write(to: fakeAppGroupDir.appendingPathComponent("m.plist"))
            try Data("local-weights".utf8).write(to: fakeLocalModelDir.appendingPathComponent("weights.bin"))
            let fakeDownloadTempDir = sandbox.folder.appendingPathComponent("LocalModelsTemp", isDirectory: true)
            let unfinishedDownload = fakeDownloadTempDir.appendingPathComponent("0a1b2c/partial", isDirectory: true)
            try FileManager.default.createDirectory(at: unfinishedDownload, withIntermediateDirectories: true)
            try Data("half-a-model".utf8).write(to: unfinishedDownload.appendingPathComponent("weights.bin"))
            let evalDeleted = OSAllocatedUnfairLock<Bool>(initialState: false)

            // Seed pre-6.0 read-only legacy DB overlay rows that must NOT be modified in `Objects.db` yet MUST be hidden via markers!
            let legacyDir = sandbox.folder.appendingPathComponent("LegacyEraseDB", isDirectory: true)
            try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            var dbConvId = ""
            let dbModel = CloudModel(deviceId: "dev", model_identifier: "legacy/db-m", endpoint: "https://legacy.invalid", token: "legacy-tok")
            var dbMCPId = ""
            let dbTemplateId = UUID()
            do {
                let seeder = try SQLiteTestSeeder(databaseDir: legacyDir)
                dbConvId = try seeder.conversationMake { $0.update(\.title, to: "Legacy DB Chat") }.id
                try seeder.insert(dbModel)
                dbMCPId = try seeder.modelContextServerMake {
                    $0.update(\.name, to: "Legacy DB MCP")
                    $0.update(\.endpoint, to: "https://legacy-mcp.invalid")
                }.id
                let dbTemplateRecord = ChatTemplateRecord(
                    deviceId: "dev",
                    objectId: dbTemplateId.uuidString,
                    name: "Legacy DB Template",
                    avatar: Data(),
                    prompt: "legacy",
                    inheritApplicationPrompt: true,
                    sortIndex: 0,
                )
                try seeder.insert(dbTemplateRecord)
                try seeder.checkpointAndClose()
            }
            let legacySnapshotBefore = Sandbox.snapshot(of: legacyDir)
            let legacyReader = LegacySQLiteReader(databaseDir: legacyDir)
            harness.installLegacyReader(legacyReader)

            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { sandbox.directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { _ in sandbox.environment(iCloud: true, syncEnabled: true) }
            FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }

            DataMaintenance.secretStore = secretStore
            DataMaintenance.appGroupCloudModelsURL = { fakeAppGroupDir }
            DataMaintenance.localModelDirProvider = { fakeLocalModelDir }
            DataMaintenance.localModelDownloadTempDirProvider = { fakeDownloadTempDir }
            DataMaintenance.evaluationDeleteHandler = { evalDeleted.withLock { $0 = true } }

            do {
                await ConversationManager.switchDataArea(to: area)
                await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)

                // Seed 6.0 data-area items + Keychain secrets + unrelated OAuth Keychain entry + transient Local state.
                let fileConv = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "File Chat To Erase")
                    $0.update(\.shouldAutoRename, to: false)
                }
                let fileModel = CloudModel(deviceId: "dev", model_identifier: "six/m1", endpoint: "https://six.invalid", token: "six-secret-1")
                ModelManager.shared.insertCloudModel(fileModel)
                let fileMCP = MCPService.shared.create {
                    $0.update(\.name, to: "Six MCP")
                    $0.update(\.endpoint, to: "https://six-mcp.invalid")
                    $0.update(\.header, to: #"{"Authorization":"Bearer six-hdr"}"#)
                }
                let fileTemplate = ChatTemplate(id: UUID(), name: "Six Template", avatar: Data([1]), prompt: "six", inheritApplicationPrompt: true)
                ChatTemplateManager.shared.addTemplate(fileTemplate)
                await Self.waitForSessionFlushed(fileConv.id)

                // Unrelated `MCPOAuthKeychainStore` service entry must remain untouched by `SecretStore.clearAllFlowDownSecrets()`.
                backend.setRaw(Data("oauth-preserved".utf8), service: MCPOAuthKeychainStore.shared.service, account: "srv-oauth", synchronizable: false)

                // Transient Local state files.
                try FileManager.default.createDirectory(at: sandbox.directories.replyDrafts, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: sandbox.directories.replyDrafts.appendingPathComponent("draft.json"))
                try Data("[]".utf8).write(to: sandbox.directories.pendingDeletions)
                try Data("[]".utf8).write(to: PendingConversationEdits.fileURL(root: area.conversationsURL))
                try LocalSecretFailures.recordFailure(kind: .model, id: fileModel.id, in: sandbox.directories.secretFailures)

                // Run 6.0 `DataMaintenance.eraseAllData()`!
                try await DataMaintenance.eraseAllData()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

                // Verify markers written for BOTH 6.0 file IDs AND pre-6.0 DB overlay IDs, and packages/files removed.
                #expect(F.exists(ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: fileConv.id)))
                #expect(F.exists(ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: dbConvId)))
                #expect(FDConvStore.packages(root: area.conversationsURL).isEmpty)

                #expect(SmallFileStore.hasDeletionMarker(id: fileModel.id, kind: .model, in: area))
                #expect(SmallFileStore.hasDeletionMarker(id: dbModel.id, kind: .model, in: area))
                #expect(SmallFileStore.hasDeletionMarker(id: fileMCP.id, kind: .mcp, in: area))
                #expect(SmallFileStore.hasDeletionMarker(id: dbMCPId, kind: .mcp, in: area))
                #expect(SmallFileStore.hasDeletionMarker(id: fileTemplate.id.uuidString, kind: .template, in: area))
                #expect(SmallFileStore.hasDeletionMarker(id: dbTemplateId.uuidString, kind: .template, in: area))
                #expect(DataAreaItems.list(in: area.modelsURL).isEmpty)
                #expect(DataAreaItems.list(in: area.mcpURL).isEmpty)
                #expect(DataAreaItems.list(in: area.templatesURL).isEmpty)

                // Both FlowDown Keychain services wiped; `MCPOAuthKeychainStore` service untouched!
                #expect(backend.allEntries(forService: SecretStore.modelSecretService).isEmpty)
                #expect(backend.allEntries(forService: SecretStore.mcpHeaderService).isEmpty)
                #expect(backend.storedItem(service: MCPOAuthKeychainStore.shared.service, account: "srv-oauth", synchronizable: false)?.data == Data("oauth-preserved".utf8))

                // Local state, App Group copies, local models, and evaluation sessions cleaned!
                #expect(!F.exists(sandbox.directories.pendingDeletions))
                #expect(!F.exists(PendingConversationEdits.fileURL(root: area.conversationsURL)))
                #expect(!F.exists(sandbox.directories.secretFailures))
                #expect((try? FileManager.default.contentsOfDirectory(atPath: sandbox.directories.replyDrafts.path))?.isEmpty == true)
                #expect((try? FileManager.default.contentsOfDirectory(atPath: fakeAppGroupDir.path))?.isEmpty == true)
                #expect((try? FileManager.default.contentsOfDirectory(atPath: fakeLocalModelDir.path))?.isEmpty == true)
                #expect((try? FileManager.default.contentsOfDirectory(atPath: fakeDownloadTempDir.path))?.isEmpty == true)
                #expect(evalDeleted.withLock { $0 } == true)

                // `Objects.db` was NEVER modified or erased!
                #expect(Sandbox.snapshot(of: legacyDir) == legacySnapshotBefore)
                #expect(legacyReader.conversationWith(identifier: dbConvId) != nil)
                #expect(legacyReader.cloudModel(with: dbModel.id) != nil)
                #expect(legacyReader.modelContextServerWith(dbMCPId) != nil)
                #expect(legacyReader.templateList().contains { $0.objectId == dbTemplateId.uuidString })

                // Reloaded UI lists are empty!
                #expect(ConversationManager.shared.conversations.value.isEmpty)
                #expect(ModelManager.shared.cloudModels.value.isEmpty)
                #expect(MCPService.shared.servers.value.isEmpty)
                #expect(ChatTemplateManager.shared.templates.isEmpty)
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 5. DataMaintenance.deleteICloudData() (6.0)

    @Test @MainActor
    func `deleteICloudData in 6.0 wipes iCloud area and FlowDown Keychain with zero legacy CloudKit deletion, and leaves LocalData and OAuth untouched`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("maintenance-delete-icloud") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let icloudSetup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
            let localArea = localSetup.area
            let icloudArea = icloudSetup.area

            _ = try F.package(id: F.newId(), entries: ["local-keep"], root: localArea.conversationsURL)
            _ = try F.package(id: F.newId(), entries: ["icloud-wipe"], root: icloudArea.conversationsURL)
            let localBefore = Sandbox.snapshot(of: localArea.rootURL)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)
            try secretStore.writeModelSecret(ModelSecret(token: "icloud-tok", headers: [:]), for: "m1")
            try secretStore.writeMCPHeader("Bearer icloud-mcp", for: "s1")
            backend.setRaw(Data("oauth-safe".utf8), service: MCPOAuthKeychainStore.shared.service, account: "s1", synchronizable: false)

            DataMaintenance.secretStore = secretStore
            DataMaintenance.iCloudAreaRootProvider = { icloudArea.rootURL }

            do {
                try await DataMaintenance.deleteICloudData()

                #expect(!F.exists(icloudArea.rootURL), "iCloud data area folder wiped")
                #expect(Sandbox.snapshot(of: localArea.rootURL) == localBefore, "LocalData must remain 100% untouched")
                #expect(backend.allEntries(forService: SecretStore.modelSecretService).isEmpty)
                #expect(backend.allEntries(forService: SecretStore.mcpHeaderService).isEmpty)
                #expect(backend.storedItem(service: MCPOAuthKeychainStore.shared.service, account: "s1", synchronizable: false)?.data == Data("oauth-safe".utf8))
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 6. DataMaintenance.reset() (6.0)

    @Test @MainActor
    func `reset in 6.0 clears only local fallback secrets keeping synchronizable Keychain and wipes local files`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("maintenance-reset") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)
            // Seed BOTH synchronizable (iCloud Keychain) AND local fallback items, plus OAuth!
            backend.setRaw(Data(#"{"headers":{},"token":"sync-kept"}"#.utf8), service: SecretStore.modelSecretService, account: "m-sync", synchronizable: true)
            backend.setRaw(Data(#"{"headers":{},"token":"local-gone"}"#.utf8), service: SecretStore.modelSecretService, account: "m-local", synchronizable: false)
            backend.setRaw(Data(#"{"header":"sync-hdr"}"#.utf8), service: SecretStore.mcpHeaderService, account: "s-sync", synchronizable: true)
            backend.setRaw(Data(#"{"header":"local-hdr"}"#.utf8), service: SecretStore.mcpHeaderService, account: "s-local", synchronizable: false)
            backend.setRaw(Data("oauth-safe".utf8), service: MCPOAuthKeychainStore.shared.service, account: "s-oauth", synchronizable: false)

            let fakeRoot = sandbox.folder.appendingPathComponent("ResetHost", isDirectory: true)
            let docs = fakeRoot.appendingPathComponent("Documents", isDirectory: true)
            let lib = fakeRoot.appendingPathComponent("Library", isDirectory: true)
            let tmp = fakeRoot.appendingPathComponent("tmp", isDirectory: true)
            let dbDir = docs.appendingPathComponent("Objects.db", isDirectory: true)
            let appGroupDir = fakeRoot.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
            try StorageUnitTestSupport.writeFiles([
                "Documents/Objects.db/database.db": Data("db".utf8),
                "Documents/Models.Local/model/w.bin": Data("w".utf8),
                "Library/Preferences/test.plist": Data("p".utf8),
                "Library/Application Support/FlowDown/Local/state.json": Data("{}".utf8),
                "Library/Application Support/FlowDown/LocalData/format.json": Data(#"{"version":1}"#.utf8),
                "Library/Application Support/FlowDown/Index/local/index.sqlite": Data("idx".utf8),
                "Library/Application Support/Conversations/old.fdconv/conversation.jsonl": Data("c".utf8),
                "Library/Caches/cache.dat": Data("c".utf8),
                "tmp/work.tmp": Data("t".utf8),
                "AppGroup/Models/Cloud/m.plist": Data("ag".utf8),
            ], in: fakeRoot)

            let suiteName = "fd6.c6.reset.\(UUID().uuidString)"
            let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
            isolatedDefaults.set(true, forKey: SyncSettings.syncEnabledDefaultsKey)
            let cachesCleaned = OSAllocatedUnfairLock<Bool>(initialState: false)
            let legacyResetCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
            let terminated = OSAllocatedUnfairLock<Bool>(initialState: false)

            DataMaintenance.secretStore = secretStore
            DataMaintenance.appGroupCloudModelsURL = { appGroupDir }
            DataMaintenance.resetTargetsProvider = {
                DataMaintenance.ResetTargets(
                    documents: [docs],
                    library: [lib],
                    temporary: tmp,
                    databaseDir: dbDir,
                    defaults: UserDefaults(suiteName: suiteName)!,
                    domain: suiteName,
                    cleanCaches: { cachesCleaned.withLock { $0 = true } },
                    legacyDatabaseReset: { legacyResetCalled.withLock { $0 = true } },
                )
            }
            DataMaintenance.terminationHandler = { terminated.withLock { $0 = true } }

            do {
                await DataMaintenance.reset()

                // Local fallback secrets cleared; synchronizable iCloud Keychain & OAuth preserved!
                #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "m-local", synchronizable: false) == nil)
                #expect(backend.storedItem(service: SecretStore.mcpHeaderService, account: "s-local", synchronizable: false) == nil)
                #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "m-sync", synchronizable: true) != nil)
                #expect(backend.storedItem(service: SecretStore.mcpHeaderService, account: "s-sync", synchronizable: true) != nil)
                #expect(backend.storedItem(service: MCPOAuthKeychainStore.shared.service, account: "s-oauth", synchronizable: false) != nil)

                // Local files, App Group copies, caches, and defaults cleared while kept dirs stay intact until `legacyDatabaseReset`.
                #expect(cachesCleaned.withLock { $0 } == true)
                #expect(F.exists(dbDir.appendingPathComponent("database.db")), "Objects.db stays until legacyDatabaseReset")
                #expect(F.exists(lib.appendingPathComponent("Preferences/test.plist")), "Preferences directory stays intact")
                #expect(!F.exists(lib.appendingPathComponent("Application Support/FlowDown")))
                #expect(!F.exists(lib.appendingPathComponent("Application Support/Conversations")))
                #expect(!F.exists(lib.appendingPathComponent("Caches/cache.dat")))
                #expect(!F.exists(tmp.appendingPathComponent("work.tmp")))
                #expect(!F.exists(docs.appendingPathComponent("Models.Local")))
                #expect(F.exists(appGroupDir))
                #expect((try? FileManager.default.contentsOfDirectory(atPath: appGroupDir.path))?.isEmpty == true)
                #expect(isolatedDefaults.object(forKey: SyncSettings.syncEnabledDefaultsKey) == nil)
                #expect(legacyResetCalled.withLock { $0 } == true)
                #expect(terminated.withLock { $0 } == true)
            } catch {
                isolatedDefaults.removePersistentDomain(forName: suiteName)
                await harness.restore()
                throw error
            }
            isolatedDefaults.removePersistentDomain(forName: suiteName)
            await harness.restore()
        }
    }
}
