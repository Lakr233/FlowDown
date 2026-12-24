import CloudKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 6.1 regression tests covering all 4 high-severity and 3 medium-severity findings from Ato's
/// commit 6 review (`review-c6-ato-5807.md`):
/// 1. High 1: `DataMaintenance.eraseAllData()` Keychain isolation (local preserves synchronizable iCloud Keychain;
///    iCloud wipes both), `FDConvDataArea.prepare()` when `activeArea == nil`, and undownloaded `.icloud`
///    conversation placeholders queued in `Local/pending-deletions.json` + download requested so they never resurrect.
/// 2. High 2: `DataMaintenance.deleteICloudData()` throwing `iCloudUnavailable` when `iCloudRoot == nil` without
///    touching Keychain, and recovering the active area + watchers + reconciler on mid-way file or CloudKit failure.
/// 3. High 3: `DataAreaSyncStatusMonitor` never reporting `.synced` on a local area, triggering serialized
///    Local -> iCloud merge & switch when iCloud Drive becomes available, and auto-switching on foreground return.
/// 4. High 4: early `ConversationIndexReconciler.stop()` mid-cold-rebuild never deadlocking
///    `ConversationManager.switchDataArea(to:)` or `AsyncSerialGate`; `WelcomeSyncPage` rolling back
///    `SyncEngine.isSyncEnabled` on failure; `enableSyncLocked`/`disableSyncLocked` serializing `prepare()`.
/// 5. Medium 1-3: `reconcileNow()` local scan preserving `NSMetadataQuery` `storageFull`; manager list updates
///    running lightweight refresh without environment/CloudKit probes; disable-sync with undownloaded placeholders
///    returning `waitingForDownload` + 8-language alert verification; `handleAccountIdentityChange` reactivating
///    the previous area when `reopen` fails.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaSettingsReviewFixesTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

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

    @MainActor
    private final class AppTestHarness {
        let origRootSource = FDConvSession.packageRootSource
        let origPrepare = ConversationManager.prepareDataAreaAtLaunch
        let origScannerFactory = ConversationManager.makePackageScanner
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

        private let emptyLegacyReader: LegacySQLiteReader
        private let previousEnv: AppEnvironment.Container?

        init(sandbox: Sandbox) {
            ChatSelection.shared.select(.none)
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            let emptyDir = sandbox.folder.appendingPathComponent("EmptyLegacyDB-\(UUID().uuidString)", isDirectory: true)
            let reader = LegacySQLiteReader(databaseDir: emptyDir)
            emptyLegacyReader = reader
            previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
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

            emptyLegacyReader.close()
            AppEnvironment.restoreForTesting(previousEnv)

            SyncSettings.setSyncEnabled(origSyncEnabled)
            ConversationManager.shouldShowGuideMessage = origGuide
            FDConvSession.packageRootSource = origRootSource
            ConversationManager.prepareDataAreaAtLaunch = origPrepare
            ConversationManager.makePackageScanner = origScannerFactory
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

    /// Fake scanner that signals when `start(onUpdate:)` is entered and intentionally withholds discovery until
    /// released or stopped, letting tests deterministically interrupt a cold rebuild before `onInitialBatch`.
    private final class StallingScanner: DataAreaPackageScanner, @unchecked Sendable {
        private struct State {
            var started = false
            var stopped = false
            var onUpdate: (@Sendable (DataAreaDiscovery) -> Void)?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let onStarted: @Sendable () -> Void

        init(onStarted: @escaping @Sendable () -> Void = {}) {
            self.onStarted = onStarted
        }

        var isStarted: Bool { state.withLock { $0.started } }
        var isStopped: Bool { state.withLock { $0.stopped } }

        func scan() -> DataAreaDiscovery { DataAreaDiscovery() }

        func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta _: @escaping @Sendable (DataAreaDelta) -> Void) {
            state.withLock { s in
                s.started = true
                s.onUpdate = onUpdate
            }
            onStarted()
        }

        func triggerScan() {}

        func stop() {
            state.withLock { s in
                s.stopped = true
                s.onUpdate = nil
            }
        }
    }

    private static func localizedStrings(for localization: String) throws -> [String: String] {
        let url = try #require(
            Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: localization),
            "missing Localizable.strings for \(localization)",
        )
        let dict = try #require(NSDictionary(contentsOf: url) as? [String: String])
        return dict
    }

    // MARK: 1. High 1 — eraseAllData Keychain Isolation, prepare() when nil & Placeholder Deletion

    @Test @MainActor
    func `high 1 eraseAllData preserves synchronizable Keychain on local area, prepares when nil, and prevents placeholder resurrection`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c61-high1-erase-all") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let fakeAppGroupDir = sandbox.folder.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
            let fakeLocalModelDir = sandbox.folder.appendingPathComponent("LocalModels", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeAppGroupDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: fakeLocalModelDir, withIntermediateDirectories: true)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            DataMaintenance.secretStore = secretStore
            DataMaintenance.appGroupCloudModelsURL = { fakeAppGroupDir }
            DataMaintenance.localModelDirProvider = { fakeLocalModelDir }
            DataMaintenance.evaluationDeleteHandler = { _ in }

            do {
                // --- Part A: Local data area (`syncEnabled == false`) preserves `synchronizable: true` iCloud Keychain ---
                let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
                let localArea = localSetup.area
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { _ in sandbox.environment(iCloud: false, syncEnabled: false) }
                FDConvSession.packageRootSource = .init(resolve: { localArea.conversationsURL }, state: { .ready(localArea.conversationsURL) })
                SyncSettings.setSyncEnabled(false)

                await ConversationManager.switchDataArea(to: localArea)
                await SmallFilesCoordinator.shared.activate(area: localArea, secretStore: secretStore)

                let localConv = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Local Erase Chat")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await Self.waitForSessionFlushed(localConv.id)

                backend.setRaw(Data(#"{"headers":{},"token":"sync-kept"}"#.utf8), service: SecretStore.modelSecretService, account: "m-sync", synchronizable: true)
                backend.setRaw(Data(#"{"headers":{},"token":"local-gone"}"#.utf8), service: SecretStore.modelSecretService, account: "m-local", synchronizable: false)
                backend.setRaw(Data(#"{"header":"sync-hdr"}"#.utf8), service: SecretStore.mcpHeaderService, account: "s-sync", synchronizable: true)
                backend.setRaw(Data(#"{"header":"local-hdr"}"#.utf8), service: SecretStore.mcpHeaderService, account: "s-local", synchronizable: false)
                backend.setRaw(Data("oauth-safe".utf8), service: MCPOAuthKeychainStore.shared.service, account: "s-oauth", synchronizable: false)

                let localPackage = try #require(FDConvStore.existingPackage(conversationId: localConv.id, root: localArea.conversationsURL))
                try await DataMaintenance.eraseAllData()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

                #expect(!F.exists(localPackage))
                // With sync off the erase is for this device only. A marker would delete the chat in iCloud once sync is on again.
                #expect(!F.exists(ConversationDeletion.markerURL(root: localArea.conversationsURL, conversationId: localConv.id)))
                #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "m-local", synchronizable: false) == nil)
                #expect(backend.storedItem(service: SecretStore.mcpHeaderService, account: "s-local", synchronizable: false) == nil)
                #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "m-sync", synchronizable: true)?.data == Data(#"{"headers":{},"token":"sync-kept"}"#.utf8))
                #expect(backend.storedItem(service: SecretStore.mcpHeaderService, account: "s-sync", synchronizable: true)?.data == Data(#"{"header":"sync-hdr"}"#.utf8))
                #expect(backend.storedItem(service: MCPOAuthKeychainStore.shared.service, account: "s-oauth", synchronizable: false)?.data == Data("oauth-safe".utf8))

                // --- Part B: `activeArea == nil` calls `FDConvDataArea.prepare()` first and wipes both Keychain stores on iCloud ---
                await ConversationManager.shared.files.resetAndStopReconciler()
                await SmallFilesCoordinator.shared.deactivate()
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { _ in sandbox.environment(iCloud: true, syncEnabled: true) }
                FDConvSession.packageRootSource = .init(
                    resolve: { try FDConvDataArea.conversationsRoot() },
                    state: { FDConvDataArea.rootState() },
                )
                SyncSettings.setSyncEnabled(true)

                // Pre-seed a conversation directly inside the iCloud container before `prepare()` has run!
                let icloudConvRoot = sandbox.container
                    .appendingPathComponent("FlowDown", isDirectory: true)
                    .appendingPathComponent("Conversations", isDirectory: true)
                try FileManager.default.createDirectory(at: icloudConvRoot, withIntermediateDirectories: true)
                let preSeededId = F.newId()
                _ = try F.package(id: preSeededId, entries: ["before-prepare"], root: icloudConvRoot, creationMs: F.creationMs + 1000)

                backend.setRaw(Data(#"{"headers":{},"token":"icloud-local-gone"}"#.utf8), service: SecretStore.modelSecretService, account: "m-local-2", synchronizable: false)
                #expect(FDConvDataArea.activeArea == nil)
                #expect(SmallFilesCoordinator.shared.activeArea == nil)

                try await DataMaintenance.eraseAllData()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

                let preparedArea = try #require(FDConvDataArea.activeArea)
                sandbox.track(preparedArea)
                #expect(preparedArea.kind == .iCloud)
                #expect(F.exists(ConversationDeletion.markerURL(root: preparedArea.conversationsURL, conversationId: preSeededId)))
                #expect(backend.allEntries(forService: SecretStore.modelSecretService).isEmpty)
                #expect(backend.allEntries(forService: SecretStore.mcpHeaderService).isEmpty)
                #expect(backend.storedItem(service: MCPOAuthKeychainStore.shared.service, account: "s-oauth", synchronizable: false)?.data == Data("oauth-safe".utf8))

                // --- Part C: Undownloaded `.icloud` conversation placeholder queued in `pending-deletions.json` & never resurrects ---
                let downloads = DataAreaNotes<String>()
                let customICloudRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
                let customICloudArea = ICloudDataArea(
                    rootURL: customICloudRoot,
                    identity: preparedArea.identity,
                    versions: FakeVersionProvider(),
                    download: { downloads.add($0.lastPathComponent) },
                )
                sandbox.register(customICloudArea)
                DataAreaRegistry.registerLocalState(sandbox.directories.local, forConversationsRoot: customICloudArea.conversationsURL)
                DataAreaRegistry.registerIndexDirectory(sandbox.directories.index, forConversationsRoot: customICloudArea.conversationsURL)
                FDConvSession.packageRootSource = .init(
                    resolve: { customICloudArea.conversationsURL },
                    state: { .ready(customICloudArea.conversationsURL) },
                )

                let realPlaceholderConvId = F.newId()
                let placeholderCreatedMs = F.creationMs + 5000
                let placeholderRelPath = ConversationPackage.relativePath(
                    conversationId: realPlaceholderConvId,
                    creationMilliseconds: placeholderCreatedMs,
                )
                let placeholderPkgURL = customICloudArea.conversationsURL.appendingPathComponent(placeholderRelPath, isDirectory: true)
                let placeholderDiskFile = try F.placeholder(for: placeholderPkgURL)

                // Seed a stale pending deletion to verify step 3 removes old local entries before recording fresh ones.
                try FDConvStore.addPendingDeletion(
                    FDConvStore.PendingDeletion(conversationId: F.newId(), package: "2020-01/2020-01-01/00-00-00-stale000.fdconv", marked: true, deletedAt: 100),
                    in: sandbox.directories.pendingDeletions,
                )

                await ConversationManager.switchDataArea(to: customICloudArea)
                await SmallFilesCoordinator.shared.activate(area: customICloudArea, secretStore: secretStore)
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

                try await DataMaintenance.eraseAllData()
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

                #expect(F.exists(placeholderDiskFile), "eraseAllData must never delete `.icloud` placeholders directly")
                let pendingAfterErase = FDConvStore.pendingDeletions(in: sandbox.directories.pendingDeletions)
                #expect(pendingAfterErase.count == 1)
                #expect(pendingAfterErase.first?.isPlaceholder == true)
                #expect(pendingAfterErase.first?.package == placeholderRelPath)
                #expect(downloads.all.contains(placeholderPkgURL.lastPathComponent), "eraseAllData must request download of placeholder")
                #expect(!ConversationManager.shared.conversations.value.keys.contains { $0.contains(placeholderRelPath) }, "erased placeholder must stay hidden in sidebar")
                #expect(ConversationManager.shared.conversations.value[realPlaceholderConvId] == nil)

                // Simulate iCloud finishing download of the placeholder package (created BEFORE eraseAllData).
                try FileManager.default.removeItem(at: placeholderDiskFile)
                var downloadedJsonl = try F.jsonl(id: realPlaceholderConvId, entries: [], creationMs: placeholderCreatedMs)
                downloadedJsonl = try ConversationFileWriter.appending(
                    ConversationEntry(
                        id: F.newId(),
                        parentId: nil,
                        timestamp: ConversationTimestamp.string(milliseconds: placeholderCreatedMs + 1),
                        body: .sessionInfo(name: "Must Not Resurrect"),
                    ),
                    to: downloadedJsonl,
                )
                try ConversationPackage.write(jsonl: downloadedJsonl, attachments: [:], to: placeholderPkgURL)

                let activeReconciler = try #require(ConversationManager.shared.files.activeReconciler)
                _ = activeReconciler.reconcileNow()
                await activeReconciler.waitUntilIdle()
                try? await Task.sleep(for: .milliseconds(50))

                #expect(F.exists(ConversationDeletion.markerURL(root: customICloudArea.conversationsURL, conversationId: realPlaceholderConvId)))
                #expect(!F.exists(placeholderPkgURL), "downloaded package must be deleted once real-UUID marker is written")
                #expect(FDConvStore.pendingDeletions(in: sandbox.directories.pendingDeletions).isEmpty)
                #expect(ConversationManager.shared.conversations.value[realPlaceholderConvId] == nil, "downloaded erased conversation must never resurrect")
                #expect(!ConversationManager.shared.conversations.value.values.contains { $0.title == "Must Not Resurrect" })
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 2. High 2 — deleteICloudData Non-Silent Nil Root & Mid-Way Failure Recovery

    @Test @MainActor
    func `high 2 deleteICloudData throws iCloudUnavailable when root is nil and recovers active area after mid-way failure`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c61-high2-delete-icloud-recovery") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }
            DataMaintenance.secretStore = secretStore

            do {
                // --- Part A: `iCloudRoot == nil` throws `DataMaintenanceError.iCloudUnavailable` without touching Keychain ---
                let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: true))
                let localArea = localSetup.area
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { _ in DataAreaEnvironment(ubiquityContainer: nil, ubiquityIdentityToken: nil, syncEnabled: true, isDebug: false) }
                FDConvSession.packageRootSource = .init(resolve: { localArea.conversationsURL }, state: { .ready(localArea.conversationsURL) })
                SyncSettings.setSyncEnabled(true)

                await ConversationManager.switchDataArea(to: localArea)
                await SmallFilesCoordinator.shared.activate(area: localArea, secretStore: secretStore)

                backend.setRaw(Data(#"{"headers":{},"token":"keep-me"}"#.utf8), service: SecretStore.modelSecretService, account: "m-keep", synchronizable: true)
                backend.setRaw(Data(#"{"header":"keep-hdr"}"#.utf8), service: SecretStore.mcpHeaderService, account: "s-keep", synchronizable: false)
                DataMaintenance.iCloudAreaRootProvider = { nil }

                var unavailableThrown = false
                do {
                    try await DataMaintenance.deleteICloudData(willReset: true)
                } catch let error as DataMaintenanceError {
                    if case .iCloudUnavailable = error {
                        unavailableThrown = true
                        let desc = try #require(error.errorDescription)
                        #expect(!desc.isEmpty)
                        #expect(!desc.contains(" · ") && !desc.contains("•"))
                    }
                }
                #expect(unavailableThrown, "deleteICloudData must throw DataMaintenanceError.iCloudUnavailable when iCloudRoot == nil")
                #expect(backend.storedItem(service: SecretStore.modelSecretService, account: "m-keep", synchronizable: true) != nil)
                #expect(backend.storedItem(service: SecretStore.mcpHeaderService, account: "s-keep", synchronizable: false) != nil)
                #expect(SmallFilesCoordinator.shared.activeArea?.rootURL == localArea.rootURL)
                #expect(ConversationManager.shared.files.activeReconciler != nil)

                // --- Part B: Mid-way Keychain deletion error when `wasUsingICloud == true` recovers active area
                //     and NEVER touches legacy 5.x CloudKit ---
                DataMaintenance.iCloudAreaRootProvider = nil
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { sync in sandbox.environment(iCloud: true, syncEnabled: sync) }
                FDConvSession.packageRootSource = .init(
                    resolve: { try FDConvDataArea.conversationsRoot() },
                    state: { FDConvDataArea.rootState() },
                )
                SyncSettings.setSyncEnabled(true)

                let icloudOpened = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(icloudOpened.area)
                await ConversationManager.switchDataArea(to: icloudOpened.area)
                await SmallFilesCoordinator.shared.activate(area: icloudOpened.area, secretStore: secretStore)

                backend.forcedDeleteError = errSecInteractionNotAllowed

                var keychainFailed = false
                do {
                    try await DataMaintenance.deleteICloudData(willReset: true)
                } catch is KeychainError {
                    keychainFailed = true
                }
                backend.forcedDeleteError = nil
                #expect(keychainFailed)
                #expect(FDConvDataArea.activeArea?.kind == .iCloud, "active iCloud area must be reopened after mid-way failure")
                #expect(SmallFilesCoordinator.shared.activeArea?.kind == .iCloud, "SmallFilesCoordinator must be reactivated")
                #expect(ConversationManager.shared.files.activeReconciler != nil, "reconciler must be restarted")

                // Verify the app remains fully operational after recovery (creating a new chat succeeds).
                let recoveredChat = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "After Recovery Chat")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await Self.waitForSessionFlushed(recoveredChat.id)
                #expect(ConversationManager.shared.conversations.value[recoveredChat.id]?.title == "After Recovery Chat")

                // --- Part C: Mid-way file deletion error when `wasUsingICloud == true` recovers active area & keeps data ---
                let lockedContainer = sandbox.folder.appendingPathComponent("locked-container", isDirectory: true)
                try FileManager.default.createDirectory(at: lockedContainer, withIntermediateDirectories: true)
                defer { _ = chmod(lockedContainer.path, 0o755) }

                FDConvDataArea.environmentProvider = { sync in
                    DataAreaEnvironment(
                        ubiquityContainer: lockedContainer,
                        ubiquityIdentityToken: Sandbox.tokenA,
                        syncEnabled: sync,
                        isDebug: false,
                    )
                }
                let lockedOpened = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(lockedOpened.area)
                await ConversationManager.switchDataArea(to: lockedOpened.area)
                await SmallFilesCoordinator.shared.activate(area: lockedOpened.area, secretStore: secretStore)

                let preservedChat = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Preserved On Delete Failure")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await Self.waitForSessionFlushed(preservedChat.id)
                let preservedRelPath = try #require(ConversationManager.shared.packageRelativePath(for: preservedChat.id))
                let preservedPkgURL = lockedOpened.area.conversationsURL.appendingPathComponent(preservedRelPath, isDirectory: true)
                let preservedDayURL = preservedPkgURL.deletingLastPathComponent()
                defer {
                    _ = chmod(lockedContainer.path, 0o755)
                    _ = chmod(preservedDayURL.path, 0o755)
                    _ = chmod(preservedPkgURL.path, 0o755)
                }

                // Make the package, its day folder, and parent container read-only (`0o555`) so
                // `FileManager.removeItem(at: iCloudRoot)` fails mid-way without deleting the package while
                // keeping it readable for `FDConvDataArea.reopen` recovery.
                #expect(chmod(preservedPkgURL.path, 0o555) == 0)
                #expect(chmod(preservedDayURL.path, 0o555) == 0)
                #expect(chmod(lockedContainer.path, 0o555) == 0)
                var fileDeleteFailed = false
                do {
                    try await DataMaintenance.deleteICloudData(willReset: true)
                } catch {
                    fileDeleteFailed = true
                }
                _ = chmod(lockedContainer.path, 0o755)
                _ = chmod(preservedDayURL.path, 0o755)
                _ = chmod(preservedPkgURL.path, 0o755)

                #expect(fileDeleteFailed)
                #expect(FDConvDataArea.activeArea?.rootURL.standardizedFileURL.path == lockedOpened.area.rootURL.standardizedFileURL.path)
                #expect(SmallFilesCoordinator.shared.activeArea?.rootURL.standardizedFileURL.path == lockedOpened.area.rootURL.standardizedFileURL.path)
                #expect(ConversationManager.shared.files.activeReconciler != nil)
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    ConversationManager.shared.conversations.value[preservedChat.id]?.title == "Preserved On Delete Failure"
                }
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 3. High 3 — Sync Status Never Falsely Reports .synced on Local & Auto-Switches on Foreground

    @Test @MainActor
    func `high 3 monitor never reports synced on local area and auto-merges and switches to iCloud on foreground return`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c61-high3-auto-switch") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let iCloudAvailable = OSAllocatedUnfairLock<Bool>(initialState: false)
            let container = sandbox.container
            let directories = sandbox.directories
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { syncEnabled in
                let available = iCloudAvailable.withLock { $0 }
                return DataAreaEnvironment(
                    ubiquityContainer: available ? container : nil,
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
            SyncSettings.setSyncEnabled(true)

            do {
                // Start with sync ON while iCloud Drive is OFF -> active area is LocalDataArea.
                let initial = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(initial.area)
                #expect(initial.area.kind == .local)
                await ConversationManager.switchDataArea(to: initial.area)
                await SmallFilesCoordinator.shared.activate(area: initial.area, secretStore: secretStore)

                let localChat1 = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Local Chat Before Drive Enabled")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await Self.waitForSessionFlushed(localChat1.id)

                let monitor = DataAreaSyncStatusMonitor.shared
                monitor.resetForTesting()
                monitor.start()
                #expect(await monitor.refreshNow() == .iCloudDriveDisabled)

                // --- Part A: When iCloud Drive becomes available while on Local, `refreshNow()` returns `.switching`
                //     (NEVER `.synced`), kicks off merge & switch, and transitions to `.synced` only once on `.iCloud`! ---
                struct SwitchGateState: Sendable {
                    var entered = false
                    var released = false
                    var continuation: CheckedContinuation<Void, Never>?
                }
                let switchGate = OSAllocatedUnfairLock(initialState: SwitchGateState())
                monitor.autoSwitchHandler = {
                    await withCheckedContinuation { cont in
                        let resumeNow = switchGate.withLock { s -> Bool in
                            s.entered = true
                            if s.released { return true }
                            s.continuation = cont
                            return false
                        }
                        if resumeNow { cont.resume() }
                    }
                    await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
                }

                iCloudAvailable.withLock { $0 = true }
                let immediateStatus = await monitor.refreshNow()
                #expect(immediateStatus == .switching, "monitor must NEVER report .synced while still on LocalDataArea")
                #expect(monitor.status.value == .switching)
                #expect(FDConvDataArea.activeArea?.kind == .local)

                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    switchGate.withLock { $0.entered }
                }
                switchGate.withLock { s -> CheckedContinuation<Void, Never>? in
                    s.released = true
                    defer { s.continuation = nil }
                    return s.continuation
                }?.resume()

                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    FDConvDataArea.activeArea?.kind == .iCloud
                        && monitor.status.value == .synced
                        && ConversationManager.shared.conversations.value[localChat1.id]?.title == "Local Chat Before Drive Enabled"
                }
                if let icloudArea = FDConvDataArea.activeArea { sandbox.track(icloudArea) }
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                #expect(ConversationManager.shared.conversations.value[localChat1.id]?.title == "Local Chat Before Drive Enabled")

                // --- Part B: Returning to foreground (`willEnterForegroundNotification`) auto-switches both ways! ---
                monitor.autoSwitchHandler = {
                    await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
                }

                // Disable iCloud Drive in System Settings and return to foreground -> switches back to LocalDataArea.
                iCloudAvailable.withLock { $0 = false }
                NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    FDConvDataArea.activeArea?.kind == .local
                        && monitor.status.value == .iCloudDriveDisabled
                }

                // Create a new local conversation while Drive is off.
                let localChat2 = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Local Chat Merged On Foreground")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await Self.waitForSessionFlushed(localChat2.id)

                // Re-enable iCloud Drive in System Settings (no `.NSUbiquityIdentityDidChange`) and return to foreground!
                iCloudAvailable.withLock { $0 = true }
                NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
                try await ConvTest.waitUntil(timeout: .seconds(10)) {
                    FDConvDataArea.activeArea?.kind == .iCloud
                        && monitor.status.value == .synced
                        && ConversationManager.shared.conversations.value[localChat2.id]?.title == "Local Chat Merged On Foreground"
                }
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                #expect(ConversationManager.shared.conversations.value[localChat2.id]?.title == "Local Chat Merged On Foreground")
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 4. High 4 — Early Stop Mid-Cold-Rebuild, WelcomeSyncPage Rollback & Prepare Serialization

    @Test @MainActor
    func `high 4 stopping reconciler mid-cold-rebuild never deadlocks switchDataArea, WelcomeSyncPage rolls back, and setSyncEnabled waits for prepare`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c61-high4-reconciler-welcome") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }

            do {
                // --- Part A1: `reconciler.start(initialFullBuild: true, ...)` called after `stop()` fires fallback immediately ---
                let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
                let localArea = localSetup.area
                let stoppedIndex = try ConversationIndex(
                    fileURL: sandbox.folder.appendingPathComponent("already-stopped-index.sqlite"),
                    rootIdentity: localArea.identity,
                )
                let preStoppedReconciler = ConversationIndexReconciler(area: localArea, index: stoppedIndex, scanner: StallingScanner())
                preStoppedReconciler.stop()
                let fallbackFired = OSAllocatedUnfairLock<Bool>(initialState: false)
                preStoppedReconciler.start(
                    initialFullBuild: true,
                    onInitialBatch: { _, _ in Issue.record("stopped reconciler must never emit initial batch") },
                    onStoppedBeforeInitialBatch: { fallbackFired.withLock { $0 = true } },
                )
                #expect(fallbackFired.withLock { $0 } == true)
                stoppedIndex.close()

                // --- Part A2: Stopping reconciler mid-cold-rebuild never deadlocks `switchDataArea(to:)` or `AsyncSerialGate` ---
                let scannerStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
                let stallingScanner = StallingScanner {
                    scannerStarted.withLock { $0 = true }
                }
                ConversationManager.makePackageScanner = { _ in stallingScanner }

                // Ensure fresh index so `switchDataArea(to:)` enters the cold-rebuild branch (`index.needsFullRebuild == true`).
                let indexFile = ConversationIndex.defaultFileURL(for: localArea)
                try? FileManager.default.removeItem(at: indexFile)

                let switchCompleted = OSAllocatedUnfairLock<Bool>(initialState: false)
                let switchTask = Task {
                    await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                        await ConversationManager.switchDataArea(to: localArea)
                    }
                    switchCompleted.withLock { $0 = true }
                }

                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    scannerStarted.withLock { $0 } && ConversationManager.shared.files.activeReconciler != nil
                }

                // Interrupt mid-cold-rebuild before any discovery batch arrives!
                ConversationManager.shared.files.activeReconciler?.stop()

                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    switchCompleted.withLock { $0 }
                }
                await switchTask.value

                // Verify `AsyncSerialGate` is NOT deadlocked: a subsequent serialized operation runs immediately.
                let gateFollowUpRan = OSAllocatedUnfairLock<Bool>(initialState: false)
                await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                    gateFollowUpRan.withLock { $0 = true }
                }
                #expect(gateFollowUpRan.withLock { $0 } == true)
                ConversationManager.makePackageScanner = nil

                // --- Part B: `WelcomeSyncPage.performEnableSync()` rolls back `SyncEngine.isSyncEnabled` cleanly on failure ---
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { sync in sandbox.environment(iCloud: true, syncEnabled: sync) }
                FDConvSession.packageRootSource = .init(
                    resolve: { try FDConvDataArea.conversationsRoot() },
                    state: { FDConvDataArea.rootState() },
                )
                SyncSettings.setSyncEnabled(false)

                let reopenedLocal = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(reopenedLocal.area)
                await ConversationManager.switchDataArea(to: reopenedLocal.area)
                await SmallFilesCoordinator.shared.activate(area: reopenedLocal.area, secretStore: secretStore)

                // Inject a failing `directoriesProvider` so `setSyncEnabled(true)` fails mid-switch!
                FDConvDataArea.directoriesProvider = { throw CocoaError(.fileWriteNoPermission) }
                await WelcomeSyncPage.performEnableSync()
                #expect(SyncSettings.isSyncEnabled == false, "WelcomeSyncPage must roll back SyncSettings.isSyncEnabled on failure")

                // --- Part C: `setSyncEnabled(true)` serializes completion of `FDConvDataArea.prepare()` when `activeResult == nil` ---
                await ConversationManager.shared.files.resetAndStopReconciler()
                await SmallFilesCoordinator.shared.deactivate()
                FDConvDataArea.resetForTesting()
                let prepareEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
                let directories = sandbox.directories
                let container = sandbox.container
                FDConvDataArea.directoriesProvider = {
                    if !prepareEntered.withLock({ $0 }) {
                        prepareEntered.withLock { $0 = true }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    return directories
                }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { sync in
                    DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: Sandbox.tokenA, syncEnabled: sync, isDebug: false)
                }
                FDConvSession.packageRootSource = .init(
                    resolve: { try FDConvDataArea.conversationsRoot() },
                    state: { FDConvDataArea.rootState() },
                )
                SyncSettings.setSyncEnabled(false)

                // Seed a local conversation before concurrent startup `prepare()` + `setSyncEnabled(true)`.
                let localConvId = F.newId()
                _ = try F.package(id: localConvId, entries: ["from-startup-race"], root: directories.localData.appendingPathComponent("Conversations", isDirectory: true))

                #expect(FDConvDataArea.activeResult == nil)
                let startupPrepare = Task.detached(priority: .userInitiated) {
                    _ = try? FDConvDataArea.prepare()
                }
                let outcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
                await startupPrepare.value

                guard case let .switched(switchedArea, report) = outcome else {
                    Issue.record("expected switched outcome to iCloud after serializing prepare(), got \(outcome)")
                    await harness.restore()
                    return
                }
                sandbox.track(switchedArea)
                #expect(switchedArea.kind == .iCloud)
                #expect(report.conversationsCopied >= 1)
                #expect(FDConvDataArea.activeArea?.kind == .iCloud)
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 5. Medium 1-3 — Quota Preservation, Lightweight Refresh, Undownloaded Disable Alert & Reopen Recovery

    @Test @MainActor
    func `medium 1 to 3 preserve storageFull across reconcileNow, avoid probes on manager updates, warn on incomplete disable copy, and recover on reopen failure`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c61-medium123") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }

            do {
                // --- Medium 2: `reconcileNow()` local scan does NOT clear `NSMetadataQuery`-triggered `storageFull` ---
                let icloudSetup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
                let icloudArea = icloudSetup.area
                let localArea = LocalDataArea(rootURL: sandbox.directories.localData, versions: FakeVersionProvider())

                let quotaIndex = try ConversationIndex(
                    fileURL: sandbox.folder.appendingPathComponent("quota-preserve-index.sqlite"),
                    rootIdentity: icloudArea.identity,
                )
                let quotaReconciler = ConversationIndexReconciler(area: icloudArea, index: quotaIndex)
                defer {
                    quotaReconciler.stopAndWait()
                    quotaIndex.close()
                }

                let quotaErr = NSError(
                    domain: NSCocoaErrorDomain,
                    code: CocoaError.ubiquitousFileNotUploadedDueToQuota.rawValue,
                )
                let pkgURL = icloudArea.conversationsURL.appendingPathComponent("2026-12/2026-12-15/08-04-27-a1b2c3d4.fdconv/conversation.jsonl")
                let quotaDiscovery = UbiquitousMetadataPackageScanner.discovery(
                    from: [
                        UbiquitousMetadataPackageScanner.MetadataItemSnapshot(
                            url: pkgURL,
                            downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent,
                            uploadingError: quotaErr,
                        ),
                    ],
                    conversationsURL: icloudArea.conversationsURL,
                    deletedURL: icloudArea.deletedURL,
                )
                #expect(quotaDiscovery.reportsStorageQuotaStatus == true)
                #expect(quotaDiscovery.hasStorageQuotaError == true)

                _ = quotaReconciler.reconcile(discovery: quotaDiscovery)
                #expect(DataAreaStorageQuotaTracker.shared.isStorageFull(for: icloudArea) == true)

                // Local directory scan (`reconcileNow()`) does NOT inspect uploading errors (`reportsStorageQuotaStatus == false`):
                // it MUST NOT clear the active `storageFull` status!
                let localScanDiscovery = LocalDirectoryPackageScanner.scanDirectories(
                    conversationsURL: icloudArea.conversationsURL,
                    deletedURL: icloudArea.deletedURL,
                )
                #expect(localScanDiscovery.reportsStorageQuotaStatus == false)
                _ = quotaReconciler.reconcileNow()
                #expect(DataAreaStorageQuotaTracker.shared.isStorageFull(for: icloudArea) == true, "reconcileNow() must not clear NSMetadataQuery storageFull")

                // Only a clean metadata discovery (`reportsStorageQuotaStatus == true`, `hasStorageQuotaError == false`) clears it.
                let cleanMetadataDiscovery = UbiquitousMetadataPackageScanner.discovery(
                    from: [],
                    conversationsURL: icloudArea.conversationsURL,
                    deletedURL: icloudArea.deletedURL,
                )
                #expect(cleanMetadataDiscovery.reportsStorageQuotaStatus == true)
                _ = quotaReconciler.reconcile(discovery: cleanMetadataDiscovery)
                #expect(DataAreaStorageQuotaTracker.shared.isStorageFull(for: icloudArea) == false)

                // --- Medium 1: Manager list changes use debounced lightweight refresh (ZERO environment/CKAccountStatus probes) ---
                let envProbeCount = OSAllocatedUnfairLock<Int>(initialState: 0)
                let ckProbeCount = OSAllocatedUnfairLock<Int>(initialState: 0)
                let unreadableState = OSAllocatedUnfairLock<DataAreaUnreadableSummary>(initialState: .empty)
                let downloadingState = OSAllocatedUnfairLock<Int>(initialState: 0)

                let monitor = DataAreaSyncStatusMonitor.shared
                monitor.resetForTesting()
                monitor.syncEnabledProvider = { true }
                monitor.activeAreaProvider = { localArea }
                monitor.environmentProvider = { _ in
                    envProbeCount.withLock { $0 += 1 }
                    return DataAreaEnvironment(ubiquityContainer: nil, ubiquityIdentityToken: nil, syncEnabled: true, isDebug: false)
                }
                monitor.accountStatusProbe = {
                    ckProbeCount.withLock { $0 += 1 }
                    return .noAccount
                }
                monitor.unreadableSummaryProvider = { unreadableState.withLock { $0 } }
                monitor.downloadingCountProvider = { downloadingState.withLock { $0 } }

                monitor.start()
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    monitor.status.value == .notSignedIn
                }
                let baselineEnvProbes = envProbeCount.withLock { $0 }
                let baselineCKProbes = ckProbeCount.withLock { $0 }

                // Trigger updates across all 4 manager publishers + bump unreadable summary.
                unreadableState.withLock { $0 = DataAreaUnreadableSummary(conversations: 2, models: 1, mcpServers: 0, templates: 0) }
                ConversationManager.shared.conversations.send(ConversationManager.shared.conversations.value)
                ModelManager.shared.cloudModels.send(ModelManager.shared.cloudModels.value)
                MCPService.shared.servers.send(MCPService.shared.servers.value)
                ChatTemplateManager.shared.reloadFromStorage()

                // Wait past the 100 ms debounce and verify unreadable counts refreshed with ZERO new environment/CK probes!
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    monitor.unreadableSummary.value.totalCount == 3
                }
                try? await Task.sleep(for: .milliseconds(150))
                #expect(envProbeCount.withLock { $0 } == baselineEnvProbes, "manager updates must not re-probe ubiquity container")
                #expect(ckProbeCount.withLock { $0 } == baselineCKProbes, "manager updates must not re-probe CKAccountStatus")
                #expect(monitor.status.value == .notSignedIn)

                // On an active iCloud area, lightweight refresh toggles `.synced` <-> `.downloading(count:)` without probing!
                monitor.activeAreaProvider = { icloudArea }
                downloadingState.withLock { $0 = 2 }
                monitor.refreshCountsOnly()
                #expect(monitor.status.value == .downloading(count: 2))
                downloadingState.withLock { $0 = 0 }
                monitor.refreshCountsOnly()
                #expect(monitor.status.value == .synced)
                #expect(envProbeCount.withLock { $0 } == baselineEnvProbes)
                #expect(ckProbeCount.withLock { $0 } == baselineCKProbes)
                monitor.resetForTesting()

                // --- Medium 3a: Disable-sync with undownloaded placeholder returns non-empty `waitingForDownload`
                //     and all 3 new 6.1 strings exist across all 8 languages with zero middle dots / jargon ---
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { sync in sandbox.environment(iCloud: true, syncEnabled: sync) }
                FDConvSession.packageRootSource = .init(
                    resolve: { try FDConvDataArea.conversationsRoot() },
                    state: { FDConvDataArea.rootState() },
                )
                SyncSettings.setSyncEnabled(true)

                let activeICloud = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(activeICloud.area)
                await ConversationManager.switchDataArea(to: activeICloud.area)
                await SmallFilesCoordinator.shared.activate(area: activeICloud.area, secretStore: secretStore)

                let waitingRelPath = ConversationPackage.relativePath(conversationId: F.newId(), creationMilliseconds: F.creationMs + 9000)
                _ = try F.placeholder(for: activeICloud.area.conversationsURL.appendingPathComponent(waitingRelPath, isDirectory: true))

                let disableOutcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(false)
                guard case let .switched(switchedLocal, copyReport) = disableOutcome else {
                    Issue.record("expected .switched outcome when disabling sync, got \(disableOutcome)")
                    await harness.restore()
                    return
                }
                sandbox.track(switchedLocal)
                #expect(switchedLocal.kind == .local)
                #expect(copyReport.waitingForDownload.contains(waitingRelPath))

                let newKeys = [
                    "iCloud data cannot be accessed right now. Check your iCloud settings and try again.",
                    "Some Items Could Not Be Copied",
                    "Some items in iCloud have not finished downloading and were not copied to this device. Turn iCloud Sync back on while online to access them.",
                ]
                let languages = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "es", "fr"]
                let forbiddenJargon = ["cloudkit", "sqlite", "jsonl", "ubiquity", "data area"]
                for lang in languages {
                    let table = try Self.localizedStrings(for: lang)
                    for key in newKeys {
                        let translated = try #require(table[key], "missing translation for key '\(key)' in \(lang)")
                        #expect(!translated.isEmpty, "empty translation for key '\(key)' in \(lang)")
                        #expect(!translated.contains(" · "), "forbidden middle dot in \(lang): \(translated)")
                        #expect(!translated.contains("•"), "forbidden bullet dot in \(lang): \(translated)")
                        let lowered = translated.lowercased()
                        for jargon in forbiddenJargon {
                            #expect(!lowered.contains(jargon), "forbidden technical word '\(jargon)' in \(lang): \(translated)")
                        }
                    }
                }

                // --- Medium 3b: `handleAccountIdentityChange()` reactivates original area when `reopen` fails ---
                let containerA = sandbox.folder.appendingPathComponent("acctA", isDirectory: true)
                let containerB = sandbox.folder.appendingPathComponent("acctB", isDirectory: true)
                try FileManager.default.createDirectory(at: containerA, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: containerB, withIntermediateDirectories: true)
                // Place a regular file at `containerB/FlowDown` so `DataAreaSetup.run` fails trying to create/open the directory!
                let blockingFile = containerB.appendingPathComponent("FlowDown", isDirectory: false)
                try Data("not-a-directory".utf8).write(to: blockingFile)

                let envState = OSAllocatedUnfairLock<DataAreaEnvironment>(
                    initialState: DataAreaEnvironment(ubiquityContainer: containerA, ubiquityIdentityToken: Sandbox.tokenA, syncEnabled: true, isDebug: false),
                )
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { _ in envState.withLock { $0 } }
                SyncSettings.setSyncEnabled(true)

                let openedA = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(post: false)
                }
                sandbox.track(openedA.area)
                let identityA = openedA.area.identity
                await ConversationManager.switchDataArea(to: openedA.area)
                await SmallFilesCoordinator.shared.activate(area: openedA.area, secretStore: secretStore)

                let chatA = ConversationManager.shared.createNewConversation {
                    $0.update(\.title, to: "Account A Survives Failed Reopen")
                    $0.update(\.shouldAutoRename, to: false)
                }
                await Self.waitForSessionFlushed(chatA.id)

                // Switch environment to broken Account B and trigger live account change: `reopen` throws,
                // so Account A's reconciler and `SmallFilesCoordinator` MUST be reactivated!
                envState.withLock {
                    $0 = DataAreaEnvironment(ubiquityContainer: containerB, ubiquityIdentityToken: Sandbox.tokenB, syncEnabled: true, isDebug: false)
                }
                await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()

                #expect(FDConvDataArea.activeArea?.identity == identityA)
                #expect(SmallFilesCoordinator.shared.activeArea?.identity == identityA, "SmallFilesCoordinator must reactivate original area after reopen failure")
                #expect(ConversationManager.shared.files.activeReconciler != nil, "reconciler must reactivate original area after reopen failure")
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                #expect(ConversationManager.shared.conversations.value[chatA.id]?.title == "Account A Survives Failed Reopen")
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 6. CI Fix A — ConversationSelectionView Suppresses Auto-Create During Serialized Transitions

    @Test @MainActor
    func `conversationSelectionView suppresses initialConversation during serialized transitions and refreshes via whenTransitionFinished`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("c61-selection-transition-guard") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }

            do {
                let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
                let localArea = localSetup.area
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { _ in sandbox.environment(iCloud: false, syncEnabled: false) }
                FDConvSession.packageRootSource = .init(
                    resolve: { localArea.conversationsURL },
                    state: { .ready(localArea.conversationsURL) },
                )
                SyncSettings.setSyncEnabled(false)

                await ConversationManager.switchDataArea(to: localArea)
                await SmallFilesCoordinator.shared.activate(area: localArea, secretStore: secretStore)
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()
                #expect(ConversationManager.shared.conversations.value.isEmpty)

                struct GateState: Sendable {
                    var entered = false
                    var released = false
                    var continuation: CheckedContinuation<Void, Never>?
                }
                let gate = OSAllocatedUnfairLock(initialState: GateState())
                let releaseGate: @Sendable () -> Void = {
                    gate.withLock { s -> CheckedContinuation<Void, Never>? in
                        s.released = true
                        defer { s.continuation = nil }
                        return s.continuation
                    }?.resume()
                }

                // Hold `DataAreaSwitchCoordinator.shared` in a serialized transition (simulating `eraseAllData()`).
                let transitionTask = Task {
                    await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                        await withCheckedContinuation { cont in
                            let resumeNow = gate.withLock { s -> Bool in
                                s.entered = true
                                if s.released { return true }
                                s.continuation = cont
                                return false
                            }
                            if resumeNow { cont.resume() }
                        }
                    }
                }
                defer { releaseGate() }

                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    gate.withLock { $0.entered }
                }
                #expect(DataAreaSwitchCoordinator.shared.isTransitioning == true)

                // Re-enable production auto-create behavior and verify `ConversationSelectionView.updateDataSource()`
                // NEVER calls `initialConversation()` while the coordinator transition is active!
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = true
                defer { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false }

                let selectionView = ConversationSelectionView()
                selectionView.updateDataSource()
                ConversationManager.shared.conversations.send([:])
                ChatSelection.shared.select(.none)
                try? await Task.sleep(for: .milliseconds(60))

                #expect(selectionView.loadingIndicator.isAnimating == true)
                #expect(ConversationManager.shared.conversations.value.isEmpty, "must NOT auto-create initial conversation during serialized transition")
                #expect(FDConvStore.packages(root: localArea.conversationsURL).isEmpty)

                let idleCallbackFired = OSAllocatedUnfairLock<Bool>(initialState: false)
                DataAreaSwitchCoordinator.shared.whenTransitionFinished {
                    idleCallbackFired.withLock { $0 = true }
                }

                // Release the serialized transition -> `whenTransitionFinished` fires and selectionView stops loading.
                releaseGate()
                await transitionTask.value

                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    idleCallbackFired.withLock { $0 }
                        && !DataAreaSwitchCoordinator.shared.isTransitioning
                        && !selectionView.loadingIndicator.isAnimating
                        && !ConversationManager.shared.conversations.value.isEmpty
                }
                #expect(idleCallbackFired.withLock { $0 } == true)
                #expect(DataAreaSwitchCoordinator.shared.isTransitioning == false)
                #expect(selectionView.loadingIndicator.isAnimating == false)
                for convId in ConversationManager.shared.conversations.value.keys {
                    await Self.waitForSessionFlushed(convId)
                }
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 7. Sidebar Rows Are Never Cleared While Sync Or Migration Catch-Up Rebuilds The List (砍砍 6195)

    @Test @MainActor
    func `conversationSelectionView keeps its rows in place during a serialized transition and diffs them afterwards`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("sidebar-hold-rows-transition") { sandbox in
            let harness = AppTestHarness(sandbox: sandbox)

            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            ConversationManager.shouldShowGuideMessage = false
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
            MCPService.shared.connectionFactory = { _ in MCPTestSpy() }

            do {
                let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
                let localArea = localSetup.area
                FDConvDataArea.resetForTesting()
                FDConvDataArea.directoriesProvider = { sandbox.directories }
                FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
                FDConvDataArea.environmentProvider = { _ in sandbox.environment(iCloud: false, syncEnabled: false) }
                FDConvSession.packageRootSource = .init(
                    resolve: { localArea.conversationsURL },
                    state: { .ready(localArea.conversationsURL) },
                )
                SyncSettings.setSyncEnabled(false)

                await ConversationManager.switchDataArea(to: localArea)
                await SmallFilesCoordinator.shared.activate(area: localArea, secretStore: secretStore)
                await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

                let manager = ConversationManager.shared
                let made = (0 ..< 3).map { index in
                    let conv = manager.createNewConversation()
                    manager.editConversation(identifier: conv.id) { $0.update(\.title, to: "Held \(index)") }
                    return conv.id
                }
                manager.scanAll()

                let selectionView = ConversationSelectionView()
                selectionView.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
                selectionView.updateDataSource()
                selectionView.layoutIfNeeded()
                let before = selectionView.dataSource.snapshot().itemIdentifiers
                #expect(Set(before).isSuperset(of: made))

                struct GateState: Sendable {
                    var entered = false
                    var released = false
                    var continuation: CheckedContinuation<Void, Never>?
                }
                let gate = OSAllocatedUnfairLock(initialState: GateState())
                let releaseGate: @Sendable () -> Void = {
                    gate.withLock { s -> CheckedContinuation<Void, Never>? in
                        s.released = true
                        defer { s.continuation = nil }
                        return s.continuation
                    }?.resume()
                }
                // Hold the serialized gate the way a sync switch, re-import or migration retry does.
                let transitionTask = Task {
                    await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                        await withCheckedContinuation { cont in
                            let resumeNow = gate.withLock { s -> Bool in
                                s.entered = true
                                if s.released { return true }
                                s.continuation = cont
                                return false
                            }
                            if resumeNow { cont.resume() }
                        }
                    }
                }
                defer { releaseGate() }
                try await ConvTest.waitUntil(timeout: .seconds(5)) { gate.withLock { $0.entered } }

                // The manager publishes an interim empty list while the index is rebuilt.
                manager.conversations.send([:])
                selectionView.updateDataSource()
                try? await Task.sleep(for: .milliseconds(60))

                #expect(selectionView.dataSource.snapshot().itemIdentifiers == before, "rows are neither cleared nor reordered")
                #expect(selectionView.isHoldingRows)
                #expect(selectionView.loadingIndicator.isAnimating == false, "no spinner over rows already shown")
                // Held rows still draw their titles while the manager's list is empty.
                #expect(selectionView.listedConversations[made[0]]?.title == "Held 0")
                releaseGate()
                await transitionTask.value
                manager.scanAll()
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    !DataAreaSwitchCoordinator.shared.isTransitioning && !selectionView.isHoldingRows
                        && Set(selectionView.dataSource.snapshot().itemIdentifiers).isSuperset(of: made)
                }
                #expect(selectionView.dataSource.snapshot().itemIdentifiers == before, "same rows, same order after the rebuild")
                for convId in manager.conversations.value.keys {
                    await Self.waitForSessionFlushed(convId)
                }
            } catch {
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }
}
