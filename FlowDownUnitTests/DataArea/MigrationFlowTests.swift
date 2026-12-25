import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

@Suite(.serialized, .globalAppState)
struct MigrationFlowTests {
    typealias Sandbox = DataAreaSandbox

    private static func allLabels(in view: UIView) -> [UILabel] {
        var result: [UILabel] = []
        if let label = view as? UILabel { result.append(label) }
        for sub in view.subviews {
            result.append(contentsOf: allLabels(in: sub))
        }
        return result
    }

    @MainActor
    private final class CoordinatorHarness {
        let origRootSource = FDConvSession.packageRootSource
        let origPrepare = ConversationManager.prepareDataAreaAtLaunch
        let origSyncEnabled = SyncSettings.isSyncEnabled
        let origGuide = ConversationManager.shouldShowGuideMessage
        let origModelSecrets = ModelManager.shared.secretStore
        let origMCPSecrets = MCPService.shared.secretStore
        let origMCPFactory = MCPService.shared.connectionFactory
        let origForbids = DataAreaQueue.forbidsMainThreadWaits
        let origDelay = DataAreaFiles.coordinationDelay
        let origThreadProbe = DataAreaFiles.threadProbe
        let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

        init() {
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        }

        func configure(
            _ sandbox: Sandbox,
            secretStore: SecretStore,
            hasLegacyDB: Bool,
            syncEnabled: Bool = false,
        ) {
            let directories = sandbox.directories
            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { enabled in
                DataAreaEnvironment(
                    ubiquityContainer: nil,
                    ubiquityIdentityToken: nil,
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
            SyncSettings.setSyncEnabled(syncEnabled)
            DataAreaMigrationCoordinator.shared.legacyDatabaseExistsProvider = { hasLegacyDB }
            DataAreaMigrationCoordinator.shared.configurationProvider = {
                var cfg = DataAreaMigrationOrchestrator.Configuration()
                cfg.skipLegacyCloudPull = true
                return cfg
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

    // MARK: 1. Trigger Condition Matrix & WelcomeFlow Mutual Exclusion

    /// What `migration.json` says, about whichever data area it was: it is one file for all of them. "There" is another one than
    /// the one in use, for example the data on this device once iCloud was turned on while the app was closed.
    ///
    /// | `migration.json` | old database                         | launch                                                    |
    /// |------------------|--------------------------------------|-----------------------------------------------------------|
    /// | anything         | none, erased, or of another account  | shows nothing, moves nothing                              |
    /// | says nothing     | there                                | first page, waits for "Continue"                          |
    /// | finished here    | there                                | shows nothing                                             |
    /// | begun here       | there                                | second page, goes on                                      |
    /// | finished there   | there, of nobody or of this account  | shows nothing, moves it into the one in use               |
    /// | begun there      | there, of nobody or of this account  | second page, goes on into the one in use                  |
    ///
    /// A data area that cannot be written: shows nothing, moves nothing. Only a first page that is there already stays.
    /// Whose the old database is comes before (`isOldDatabaseFinished`): `hasLegacyDatabase` is false for another account's.
    /// `FirstUpgradeGateTests` has the rows about "there", and what cannot be written, with a whole device.
    @Test
    func `trigger condition matrix covers clean install, already migrated, read-only, first upgrade, crash resume, and another data area`() {
        func decision(_ state: MigrationState, hasOldData: Bool = true, isReadOnly: Bool = false) -> MigrationLaunchDecision {
            DataAreaMigrationCoordinator.evaluateLaunchDecision(hasLegacyDatabase: hasOldData, isAreaReadOnly: isReadOnly, state: state)
        }
        // The launch does not tell them apart: the names are for the reader.
        for area in ["here", "there"] {
            let finished = MigrationState(targetAreaIdentity: area, smallFilesCompleted: true, conversationsCompleted: true)
            let begun = [
                MigrationState(targetAreaIdentity: area),
                MigrationState(targetAreaIdentity: area, completedSmallFiles: ["model:abc": 1000]),
                MigrationState(targetAreaIdentity: area, smallFilesCompleted: true),
                MigrationState(targetAreaIdentity: area, smallFilesCompleted: true, completedConversations: ["conv-1": 2000]),
                // What is new in the old database was found, and is not moved yet.
                MigrationState(targetAreaIdentity: area, conversationsCompleted: true, legacyPullCompletedOnce: true),
            ]
            #expect(decision(finished) == .notNeeded)
            for state in begun { #expect(decision(state) == .resumeProgress) }
            for state in begun + [finished] {
                #expect(decision(state, hasOldData: false) == .notNeeded)
                #expect(decision(state, isReadOnly: true) == .notNeeded)
            }
        }
        #expect(decision(MigrationState()) == .intro)
        #expect(decision(MigrationState(), hasOldData: false) == .notNeeded)
        #expect(decision(MigrationState(), isReadOnly: true) == .notNeeded)

        // Mutual exclusion with WelcomeFlow
        #expect(!MainController.shouldSuppressWelcome(for: .notNeeded))
        #expect(MainController.shouldSuppressWelcome(for: .pending))
        #expect(MainController.shouldSuppressWelcome(for: .intro))
        #expect(MainController.shouldSuppressWelcome(for: .resumeProgress))
    }

    @Test
    func `legacy iCloud catch-up is due only for migrated conversations whose previous history never merged`() {
        let areaId = "local-area-v1"
        var migrated = MigrationState(targetAreaIdentity: areaId, smallFilesCompleted: true, conversationsCompleted: true)

        // Pull deferred on 691/692 (offline, or cut off by the old 60 s wall clock) -> catch up.
        migrated.pendingLegacyCloudPull = true
        #expect(DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: migrated, areaIdentity: areaId, syncEnabled: true))
        #expect(DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: migrated, areaIdentity: areaId, syncEnabled: false))
        // Another data area -> its own migration handles it, not a catch-up.
        #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: migrated, areaIdentity: "other", syncEnabled: true))

        // Sync on and the history never pulled successfully -> catch up; with sync off there is nothing to read.
        migrated.pendingLegacyCloudPull = false
        #expect(DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: migrated, areaIdentity: areaId, syncEnabled: true))
        #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: migrated, areaIdentity: areaId, syncEnabled: false))

        // History merged once -> never again automatically (Settings re-import stays available).
        migrated.legacyPullCompletedOnce = true
        #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: migrated, areaIdentity: areaId, syncEnabled: true))

        // Not even when a rerun from Settings was deferred.
        migrated.pendingLegacyCloudPull = true
        #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: migrated, areaIdentity: areaId, syncEnabled: true))

        // Conversations not migrated yet -> the regular migration (pull first, then conversations) runs instead.
        var unfinished = MigrationState(targetAreaIdentity: areaId, smallFilesCompleted: true, conversationsCompleted: false)
        unfinished.pendingLegacyCloudPull = true
        #expect(!DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(state: unfinished, areaIdentity: areaId, syncEnabled: true))
    }

    // MARK: 2. Coordinator Interactive First-Upgrade Gate & Resume Without Main-Thread Waits

    @Test @MainActor
    func `first interactive upgrade pauses at intro until Continue, crash resume auto-resumes, and main thread never blocks`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("mig-flow-interactive-gate") { sandbox in
            let legacyDir = sandbox.folder.appendingPathComponent("LegacyGateDB", isDirectory: true)
            try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            do {
                let seeder = try SQLiteTestSeeder(databaseDir: legacyDir)
                let c1 = try seeder.conversationMake { $0.update(\.title, to: "Upgrade Chat 1") }
                let msg = Message(deviceId: Storage.deviceId)
                msg.update(\.conversationId, to: c1.id)
                msg.update(\.role, to: .user)
                msg.update(\.document, to: "Hello upgrade")
                try seeder.insert(msg)
                try seeder.checkpointAndClose()
            }
            let legacyReader = LegacySQLiteReader(databaseDir: legacyDir)
            let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: legacyReader))
            defer {
                AppEnvironment.restoreForTesting(previousEnv)
                legacyReader.close()
            }

            let harness = CoordinatorHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configure(sandbox, secretStore: secretStore, hasLegacyDB: true)

                let mainThreadAccesses = DataAreaNotes<Bool>()
                DataAreaQueue.forbidsMainThreadWaits = true
                DataAreaFiles.threadProbe = { mainThreadAccesses.add($0) }

                // Launch 1: interactive first upgrade -> publishes `.intro` and pauses before Phase 1!
                DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    DataAreaMigrationCoordinator.shared.launchDecision.value == .intro
                        && DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation
                }
                #expect(DataAreaMigrationCoordinator.shared.currentState?.smallFilesCompleted != true)

                // User taps "Continue" -> releases gate and completes Phase 1 + Phase 2!
                DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                let area = try #require(FDConvDataArea.activeArea)
                sandbox.track(area)

                #expect(DataAreaMigrationCoordinator.shared.currentState?.smallFilesCompleted == true)
                #expect(DataAreaMigrationCoordinator.shared.currentState?.conversationsCompleted == true)
                #expect(DataAreaMigrationCoordinator.shared.uiSnapshot.value.progress.phase == .completed)
                #expect(DataAreaMigrationCoordinator.shared.uiSnapshot.value.updatedConversationCount >= 1)

                // Launch 2: already completed -> publishes `.notNeeded` immediately!
                DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    DataAreaMigrationCoordinator.shared.launchDecision.value == .notNeeded
                }
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()

                // Launch 3: simulate crash after Phase 1 (`conversationsCompleted = false`) -> publishes `.resumeProgress`
                // and auto-resumes WITHOUT pausing at confirmation gate!
                try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) {
                    $0.conversationsCompleted = false
                }
                DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    DataAreaMigrationCoordinator.shared.launchDecision.value == .resumeProgress
                }
                #expect(!DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation)
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                #expect(DataAreaMigrationCoordinator.shared.currentState?.conversationsCompleted == true)

                // Launch 4: clean install (`hasLegacyDB == false`) -> publishes `.notNeeded`, never pauses!
                try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) {
                    $0.smallFilesCompleted = false
                    $0.conversationsCompleted = false
                    $0.completedSmallFiles = [:]
                    $0.completedConversations = [:]
                }
                DataAreaMigrationCoordinator.shared.legacyDatabaseExistsProvider = { false }
                DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    DataAreaMigrationCoordinator.shared.launchDecision.value == .notNeeded
                }
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                #expect(!DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation)
                #expect(!mainThreadAccesses.all.contains(true))
            } catch {
                DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration()
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 3. View-State Mapping Matrix

    @Test
    func `view state mapping covers Phase 1, cloud pull, Phase 2, sync-off, offline skip, All Set, partial failure, and paused`() {
        // Phase 1 (.smallFiles): disables primary, NO secondary dismiss button, hides cloud row when sync OFF
        let phase1 = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .smallFiles, completed: 2, total: 5, failedCount: 0),
            smallFilesCompleted: false,
            conversationsCompleted: false,
            showsLegacyCloudStep: false,
        ))
        #expect(phase1.title == String(localized: "Moving Your Data"))
        #expect(phase1.steps.map(\.kind) == [.smallFiles, .conversations])
        #expect(phase1.steps[0].status == .running(detail: nil))
        #expect(phase1.steps[1].status == .pending)
        #expect(phase1.actionBar.primaryTitle == String(localized: "Updating…"))
        #expect(!phase1.actionBar.isPrimaryEnabled)
        #expect(phase1.actionBar.secondaryTitle == nil)

        // Phase 2 with 0 total uses a spinner (never fabricates fake percentage)
        let phase2Zero = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .conversations, completed: 0, total: 0, failedCount: 0),
        ))
        #expect(phase2Zero.steps[1].status == .running(detail: nil))
        #expect(phase2Zero.steps[1].fraction == nil)

        // Legacy Cloud Pull (.pullingLegacyCloud): indeterminate, shows 3 rows, enables Continue in Background
        let pulling = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .pullingLegacyCloud, completed: 0, total: 0, failedCount: 0),
            smallFilesCompleted: true,
            showsLegacyCloudStep: true,
        ))
        #expect(pulling.steps.map(\.kind) == [.smallFiles, .conversations, .legacyCloud])
        #expect(pulling.steps[0].status == .completed)
        #expect(pulling.steps[1].status == .pending)
        #expect(pulling.steps[2].status == .running(detail: nil))
        #expect(pulling.steps[2].fraction == nil)
        #expect(pulling.actionBar.isPrimaryEnabled)
        #expect(pulling.actionBar.primaryTitle == String(localized: "Continue in Background"))
        #expect(pulling.actionBar.primaryAction == .continueInBackground)
        #expect(pulling.actionBar.secondaryTitle == nil)

        // Conversations already migrated by an earlier run (pull deferred, 6.0.0 691/692) stay done while the previous
        // iCloud history is read again: they are ready to use.
        let catchUpPulling = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .pullingLegacyCloud, completed: 0, total: 0, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullDeferred: true,
        ))
        #expect(catchUpPulling.steps.map(\.status) == [.completed, .completed, .running(detail: nil)])
        // What the pull brought belongs to the previous iCloud, not to this device: first models and the like.
        let catchUpSmallFiles = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .smallFiles, completed: 1, total: 2, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullCompleted: true,
            isMovingPulledHistory: true,
        ))
        #expect(catchUpSmallFiles.steps.map(\.status) == [.completed, .completed, .running(detail: nil)])
        // Then the pulled conversations migrate with a count.
        let catchUpConversations = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .conversations, completed: 3, total: 9, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullCompleted: true,
            isMovingPulledHistory: true,
        ))
        #expect(catchUpConversations.steps.map(\.status) == [.completed, .completed, .running(detail: "3 / 9")])

        // Phase 2 (.conversations) with offline skipped cloud pull
        let phase2 = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .conversations, completed: 128, total: 300, failedCount: 0),
            smallFilesCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullDeferred: true,
        ))
        #expect(phase2.steps[1].status == .running(detail: "128 / 300"))
        #expect(phase2.steps[1].fraction == 128.0 / 300.0)
        #expect(phase2.steps[2].status == .skippedOffline)
        #expect(phase2.actionBar.isPrimaryEnabled)
        #expect(phase2.actionBar.primaryTitle == String(localized: "Continue in Background"))

        // All Moved (0 conversations)
        let completeZero = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: false,
            updatedConversationCount: 0,
            isFirstUpgrade: true,
        ))
        #expect(completeZero.title == String(localized: "All Moved"))
        #expect(completeZero.subtitle == String(localized: "Everything from the earlier version is now in this version."))
        #expect(completeZero.actionBar.primaryTitle == String(localized: "Get Started"))
        #expect(completeZero.actionBar.isPrimaryEnabled)
        #expect(completeZero.actionBar.secondaryTitle == nil)

        // Update Paused, the previous iCloud history not read
        let completeOne = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .completed, completed: 1, total: 1, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullDeferred: true,
            updatedConversationCount: 1,
        ))
        #expect(completeOne.title == String(localized: "Update Paused"))
        #expect(completeOne.subtitle == String(localized: "Check your internet connection and iCloud settings, then try again."))

        // All Moved (42 conversations)
        let completeMany = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .completed, completed: 42, total: 42, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullCompleted: true,
            updatedConversationCount: 42,
            isFirstUpgrade: true,
        ))
        #expect(completeMany.title == String(localized: "All Moved"))
        #expect(completeMany.subtitle == String(localized: "Everything from the earlier version is now in this version."))
        #expect(completeMany.steps.allSatisfy { $0.status == .completed })
        #expect(completeMany.actionBar.primaryTitle == String(localized: "Get Started"))
        #expect(completeMany.actionBar.secondaryTitle == nil)

        // Partial Failure (1 item failed -> singular phrasing)
        let partialOne = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .completed, completed: 41, total: 42, failedCount: 1),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullCompleted: true,
            updatedConversationCount: 41,
            smallFileFailedCount: 0,
            conversationFailedCount: 1,
            totalFailedCount: 1,
        ))
        #expect(partialOne.subtitle == String(localized: "Your original data is untouched. 1 item could not be updated and remains readable."))

        // Partial Failure (2 items failed)
        let partial = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .completed, completed: 40, total: 42, failedCount: 2),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullCompleted: true,
            updatedConversationCount: 40,
            smallFileFailedCount: 0,
            conversationFailedCount: 2,
            totalFailedCount: 2,
            isFirstUpgrade: true,
        ))
        #expect(partial.title == String(localized: "All Set"))
        #expect(partial.subtitle == String(localized: "Your original data is untouched. \(2) items could not be updated and remain readable."))
        #expect(partial.steps[1].status == .warning(count: 2))
        #expect(partial.actionBar.primaryTitle == String(localized: "Retry Unupdated Items"))
        #expect(partial.actionBar.isPrimaryEnabled)
        #expect(partial.actionBar.primaryAction == .retryFailedItems)
        #expect(partial.actionBar.secondaryTitle == String(localized: "Get Started"))
        #expect(partial.actionBar.secondaryAction == .getStarted)

        // Stopped before Phase 1 was complete -> Try Again + Later, too: nobody is kept out of the app.
        let stoppedEarly = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: 0),
            smallFilesCompleted: false,
        ))
        #expect(stoppedEarly.title == String(localized: "Update Paused"))
        #expect(stoppedEarly.subtitle == String(localized: "The update paused before finishing. You can try again now."))
        #expect(stoppedEarly.actionBar.primaryTitle == String(localized: "Try Again"))
        #expect(stoppedEarly.actionBar.isPrimaryEnabled)
        #expect(stoppedEarly.actionBar.secondaryAction == .dismissLater)

        // Stopped AFTER Phase 1 complete -> Try Again + Later
        let stoppedPhase2 = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .stopped, completed: 10, total: 42, failedCount: 0),
            smallFilesCompleted: true,
        ))
        #expect(stoppedPhase2.actionBar.primaryTitle == String(localized: "Try Again"))
        #expect(stoppedPhase2.actionBar.secondaryTitle == String(localized: "Later"))
        #expect(stoppedPhase2.actionBar.secondaryAction == .dismissLater)
    }

    @Test
    func `offline re-import maps to Update Paused with Try Again and Skipped Offline and so does a regular offline upgrade`() {
        // Offline Settings re-import (completed with deferred cloud pull and 0 failures) -> Paused + Try Again + Later
        let offlineReimport = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullDeferred: true,
            legacyCloudPullCompleted: false,
            updatedConversationCount: 0,
            isReimportMode: true,
        ))
        #expect(offlineReimport.title == String(localized: "Update Paused"))
        #expect(offlineReimport.subtitle == String(localized: "Check your internet connection and iCloud settings, then try again."))
        #expect(offlineReimport.steps.map(\.kind) == [.smallFiles, .conversations, .legacyCloud])
        #expect(offlineReimport.steps[1].status == .completed)
        #expect(offlineReimport.steps[2].status == .skippedOffline)
        #expect(offlineReimport.actionBar.primaryTitle == String(localized: "Try Again"))
        #expect(offlineReimport.actionBar.isPrimaryEnabled)
        #expect(offlineReimport.actionBar.primaryAction == .tryAgain)
        #expect(offlineReimport.actionBar.secondaryTitle == String(localized: "Later"))
        #expect(offlineReimport.actionBar.secondaryAction == .dismissLater)

        // Regular launch upgrade completed offline (isReimportMode == false): what iCloud has is still to come
        let offlineUpgrade = MigrationProgressViewState.make(from: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .completed, completed: 3, total: 3, failedCount: 0),
            smallFilesCompleted: true,
            conversationsCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullDeferred: true,
            legacyCloudPullCompleted: false,
            updatedConversationCount: 3,
            isReimportMode: false,
            isFirstUpgrade: true,
        ))
        #expect(offlineUpgrade.title == String(localized: "Update Paused"))
        #expect(offlineUpgrade.steps[2].status == .skippedOffline)
        #expect(offlineUpgrade.actionBar.primaryTitle == String(localized: "Try Again"))
        #expect(offlineUpgrade.actionBar.secondaryTitle == String(localized: "Later"))
    }

    @Test @MainActor
    func `obstructed MainController retries presentation, one without a window never answers for the person, and retryFailedItems clears isReimportMode`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        try await Sandbox.withAsync("mig-flow-gate-safety") { sandbox in
            let legacyDir = sandbox.folder.appendingPathComponent("LegacySafetyDB", isDirectory: true)
            try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            do {
                let seeder = try SQLiteTestSeeder(databaseDir: legacyDir)
                let c1 = try seeder.conversationMake { $0.update(\.title, to: "Background Safe Chat") }
                let msg = Message(deviceId: Storage.deviceId)
                msg.update(\.conversationId, to: c1.id)
                msg.update(\.role, to: .user)
                msg.update(\.document, to: "Hello background")
                try seeder.insert(msg)
                try seeder.checkpointAndClose()
            }
            let legacyReader = LegacySQLiteReader(databaseDir: legacyDir)
            let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: legacyReader))
            defer {
                AppEnvironment.restoreForTesting(previousEnv)
                legacyReader.close()
            }

            let harness = CoordinatorHarness()
            do {
                let secretStore = SecretStore(backend: FakeKeychainBackend())
                harness.configure(sandbox, secretStore: secretStore, hasLegacyDB: true)

                // 1. In tests a first upgrade goes on by itself.
                AppDelegate.startMigration(isRunningTests: true)
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
                let area = try #require(FDConvDataArea.activeArea)
                sandbox.track(area)

                #expect(!DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation)
                #expect(DataAreaMigrationCoordinator.shared.currentState?.smallFilesCompleted == true)
                #expect(DataAreaMigrationCoordinator.shared.currentState?.conversationsCompleted == true)

                // 2. retryFailedItems() clears stale isReimportMode left over from an earlier Settings re-import.
                DataAreaMigrationCoordinator.shared.prepareForReimport()
                try await ConvTest.waitUntil(timeout: .seconds(2)) {
                    DataAreaMigrationCoordinator.shared.uiSnapshot.value.isReimportMode
                }
                _ = try await DataAreaMigrationCoordinator.shared.retryFailedItems()
                try await ConvTest.waitUntil(timeout: .seconds(2)) {
                    !DataAreaMigrationCoordinator.shared.uiSnapshot.value.isReimportMode
                }

                // 3. Obstructed MainController retains pendingLaunchMigrationEntry and retries once obstruction clears.
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
                let controller = MainController()
                controller.hasScheduledLaunchExperience = true
                controller.hasScheduledWelcome = true
                controller.launchMigrationPresentationDelay = 0.02
                controller.launchMigrationRetryInterval = 0.03
                var presentedEntries: [MigrationFlow.Entry] = []
                controller.launchMigrationPresenter = { _, entry in
                    presentedEntries.append(entry)
                    return true
                }
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
                defer {
                    controller.chatView.cancellables.removeAll()
                    window.isHidden = true
                    window.rootViewController = nil
                }

                let blocker = UIViewController()
                blocker.modalPresentationStyle = .pageSheet
                controller.present(blocker, animated: false)
                try await ConvTest.waitUntil(timeout: .seconds(2)) { controller.presentedViewController != nil }

                controller.handleLaunchMigrationDecision(.intro)
                try await Task.sleep(nanoseconds: 80_000_000)
                #expect(!controller.hasPresentedLaunchMigration)
                #expect(controller.pendingLaunchMigrationEntry == .intro)
                #expect(presentedEntries.isEmpty)

                // Dismiss obstructing modal -> MainController retries and presents without hanging!
                await withCheckedContinuation { continuation in
                    blocker.dismiss(animated: false) { continuation.resume() }
                }
                try await ConvTest.waitUntil(timeout: .seconds(3)) {
                    controller.hasPresentedLaunchMigration && presentedEntries == [.intro]
                }
                #expect(controller.pendingLaunchMigrationEntry == nil)

                // 4. A MainController without a window neither shows the page nor lets the upgrade begin, also when it goes away
                // (a scene the system closed). The one of the next window shows it.
                try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) {
                    $0.targetAreaIdentity = nil
                    $0.smallFilesCompleted = false
                    $0.conversationsCompleted = false
                    $0.completedSmallFiles = [:]
                    $0.completedConversations = [:]
                    $0.failedItems = [:]
                    $0.pendingLegacyCloudPull = false
                    $0.legacyPullCompletedOnce = false
                }
                AppDelegate.startMigration(isRunningTests: false)
                try await ConvTest.waitUntil(timeout: .seconds(5)) {
                    DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation
                }
                weak var gone: MainController?
                do {
                    let detached = MainController()
                    detached.hasScheduledWelcome = true
                    detached.launchMigrationPresentationDelay = 0.02
                    detached.launchMigrationRetryInterval = 0.02
                    detached.launchMigrationPresenter = { _, _ in
                        Issue.record("shown without a window")
                        return true
                    }
                    detached.handleLaunchMigrationDecision(.intro)
                    try await Task.sleep(for: .milliseconds(200))
                    #expect(detached.pendingLaunchMigrationEntry == .intro)
                    detached.chatView.cancellables.removeAll()
                    gone = detached
                }
                try await ConvTest.waitUntil(timeout: .seconds(5)) { gone == nil }
                #expect(DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation)
                #expect(MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).completedConversations.isEmpty)

                let next = MainController()
                next.hasScheduledWelcome = true
                next.launchMigrationPresentationDelay = 0.02
                var shownNext: [MigrationFlow.Entry] = []
                next.launchMigrationPresenter = { _, entry in
                    shownNext.append(entry)
                    return true
                }
                window.rootViewController = next
                next.view.layoutIfNeeded()
                defer { next.chatView.cancellables.removeAll() }
                try await ConvTest.waitUntil(timeout: .seconds(5)) { shownNext == [.intro] }
                DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration()
                await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
                await DataAreaQueue.drainAllQueues()
            } catch {
                DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration()
                await harness.restore()
                throw error
            }
            await harness.restore()
        }
    }

    // MARK: 4. UI Components & Sidebar Banner Tap Smoke Tests

    @Test @MainActor
    func `intro and progress pages match WelcomeFlow styling with zero leading icons and sidebar banner handles taps`() throws {
        let introFlow = MigrationFlow(entry: .intro)
        let intro = MigrationIntroPage(flow: introFlow)
        intro.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        intro.view.layoutIfNeeded()

        #expect(intro.navigationItem.hidesBackButton)
        #expect(intro.tableView.style == .insetGrouped)
        #expect(intro.tableView.numberOfRows(inSection: 0) == 3)
        #expect(intro.actionBar.primaryButton.configuration?.title == String(localized: "Continue"))
        #expect(intro.actionBar.primaryButton.isEnabled)
        #expect(intro.actionBar.secondaryButton.isHidden)

        for row in 0 ..< 3 {
            let cell = try #require(intro.tableView.cellForRow(at: IndexPath(row: row, section: 0)))
            let config = cell.contentConfiguration as? UIListContentConfiguration
            #expect(config?.image == nil, "MigrationIntroPage rows must have zero decorative leading icons")
        }
        for text in Self.allLabels(in: intro.view).compactMap(\.text) {
            #expect(!text.contains("\u{00B7}"))
            #expect(!text.contains("\u{2022}"))
        }

        let progressFlow = MigrationFlow(entry: .progress)
        let progressPage = MigrationProgressPage(flow: progressFlow, isReimport: false)
        progressPage.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        progressPage.view.layoutIfNeeded()
        #expect(progressPage.navigationItem.hidesBackButton)

        // Apply Phase 2 state and verify progress bar, rows without leading icons, and Continue in Background button
        progressPage.apply(snapshot: MigrationFlowSnapshot(
            progress: MigrationProgress(phase: .conversations, completed: 15, total: 50, failedCount: 0),
            smallFilesCompleted: true,
            showsLegacyCloudStep: true,
            legacyCloudPullCompleted: true,
        ))
        progressPage.view.layoutIfNeeded()

        #expect((0 ..< progressPage.tableView.numberOfSections).map(progressPage.tableView.numberOfRows(inSection:)) == [2, 1])
        let conversations = try #require(progressPage.tableView.cellForRow(at: IndexPath(row: 1, section: 0)) as? MigrationStepCell)
        #expect(!conversations.bar.isHidden)
        #expect(conversations.bar.fraction == 0.3)
        #expect(conversations.detailLabel.text == "15 / 50")
        #expect(progressPage.actionBar.primaryButton.isEnabled)
        #expect(progressPage.actionBar.primaryButton.configuration?.title == String(localized: "Continue in Background"))
        #expect(progressPage.actionBar.secondaryButton.isHidden)
        for text in Self.allLabels(in: progressPage.view).compactMap(\.text) {
            #expect(!text.contains("\u{00B7}"))
            #expect(!text.contains("\u{2022}"))
        }

        // Sidebar status row tap (migration in progress) opens the progress page, like the old top banner.
        let statusRow = SidebarSyncStatusView()
        statusRow.update(
            migration: MigrationProgress(phase: .conversations, completed: 137, total: 369, failedCount: 0),
            status: .synced,
            transfer: .idle,
        )
        var tappedActions: [SidebarSyncStatusDisplay.TapAction] = []
        statusRow.onTap = { tappedActions.append($0) }
        statusRow.handleTap()
        #expect(tappedActions == [.showMigrationProgress])
        #expect(statusRow.accessibilityTraits.contains(.button))
    }

    // MARK: 5. 8-Language Compiled Localization Audit (Zero Middle Dots, Zero Jargon, Brand Name Rules)

    @Test
    func `all 30 MigrationFlow strings pass 8-language audit with zero middle dots, zero jargon, and strict brand names`() throws {
        let bundle = Bundle(for: MainController.self)
        let languages = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "es", "fr"]
        let keys = [
            "Update FlowDown Data",
            "Your models, templates, and conversations will move to the new file format. Your earlier data stays untouched.",
            "Models and Services",
            "Templates and Tools",
            "Conversations and Attachments",
            "Syncing on devices running earlier versions is not affected.",
            "Continue",
            "Updating Data",
            "All Set",
            "Update Paused",
            "Updating models, templates, and tools.",
            "Reading history from previous iCloud sync.",
            "Updating your conversations. You can wait here or continue in the background.",
            "All your data is ready.",
            "Updated 1 conversation. All your data is ready.",
            "Updated %lld conversations. All your data is ready.",
            "Your original data is untouched. 1 item could not be updated and remains readable.",
            "Your original data is untouched. %lld items could not be updated and remain readable.",
            "The update paused before finishing. You can try again now.",
            "Check your internet connection and iCloud settings, then try again.",
            "Models, Templates, and Tools",
            "Previous iCloud History",
            "Conversations",
            "Skipped Offline",
            "Updating…",
            "Continue in Background",
            "Retry Unupdated Items",
            "Try Again",
            "Later",
            "Get Started",
        ]
        // Exact cognates where a non-English translation legitimately equals the English word.
        let allowedSameAsEnglish: Set<String> = ["fr:Conversations"]
        let forbiddenJargon = [
            "database", "sqlite", "cloudkit", "keychain", "jsonl", ".fdconv",
            "migration", "migrate",
            "\u{6570}\u{636E}\u{5E93}", "\u{8CC7}\u{6599}\u{5EAB}",
            "\u{8FC1}\u{79FB}", "\u{9077}\u{79FB}",
            "\u{30DE}\u{30A4}\u{30B0}\u{30EC}\u{30FC}\u{30B7}\u{30E7}\u{30F3}",
            "\u{B9C8}\u{C774}\u{ADF8}\u{B808}\u{C774}\u{C158}",
            "datenbank", "base de datos", "base de donn\u{00E9}es",
        ]
        let zhBrand = "\u{6D6E}\u{671B}"
        // Since the page says that the data moves, these use that word in Chinese.
        let movedInChinese: Set<String> = [
            "All Set",
            "Update Paused",
            "Your original data is untouched. 1 item could not be updated and remains readable.",
            "Your original data is untouched. %lld items could not be updated and remain readable.",
            "The update paused before finishing. You can try again now.",
            "Updating…",
            "Retry Unupdated Items",
        ]

        for lang in languages {
            let lprojPath = try #require(bundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try #require(Bundle(path: lprojPath))
            for key in keys {
                let translated = langBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
                #expect(translated != "__MISSING__", "Missing key '\(key)' in \(lang)")
                #expect(!translated.isEmpty, "Empty translation for '\(key)' in \(lang)")
                if lang != "en", !allowedSameAsEnglish.contains("\(lang):\(key)") {
                    #expect(translated != key, "Untranslated English fallback for '\(key)' in \(lang)")
                }
                #expect(!translated.contains("\u{00B7}"), "Forbidden middle dot in \(lang): \(translated)")
                #expect(!translated.contains("\u{2022}"), "Forbidden bullet dot in \(lang): \(translated)")
                #expect(!translated.contains("\u{30FB}"), "Forbidden katakana middle dot in \(lang): \(translated)")

                let lowered = translated.lowercased()
                for jargon in forbiddenJargon where !(movedInChinese.contains(key) && ["\u{8FC1}\u{79FB}", "\u{9077}\u{79FB}"].contains(jargon)) {
                    #expect(!lowered.contains(jargon), "Forbidden jargon '\(jargon)' in \(lang): \(translated)")
                }

                if lang == "zh-Hans" || lang == "zh-Hant" {
                    #expect(!lowered.contains("flowdown"), "Chinese localization must use \(zhBrand), not FlowDown: \(translated)")
                    #expect(
                        !translated.contains(" \(zhBrand)") && !translated.contains("\(zhBrand) "),
                        "Spaced Chinese brand name in \(lang): \(translated)",
                    )
                    if key == "Update FlowDown Data" {
                        #expect(translated.contains(zhBrand))
                    }
                } else {
                    #expect(!translated.contains(zhBrand), "Non-Chinese localization must not use \(zhBrand): \(translated)")
                    if key == "Update FlowDown Data" {
                        #expect(translated.contains("FlowDown"))
                    }
                }
            }
        }
    }
}
