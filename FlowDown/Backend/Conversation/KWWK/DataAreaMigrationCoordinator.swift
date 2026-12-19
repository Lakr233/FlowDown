import Combine
import Foundation
import os
import Storage

/// Outcome returned by Settings -> Data Control -> "Re-import from Previous iCloud".
struct DataAreaReimportOutcome: Equatable, Sendable {
    let deferred: Bool
    let result: MigrationRunResult
}

/// App-level coordinator for FlowDown 5.x -> 6.0 data-area migration (step 3, commit 7; mapping sections 1, 2.1, 5;
/// Ato review question 4 items 1-5; Ato 5817 reminders 1-5).
///
/// Responsibilities:
/// 1. Launch sequencing when `KWWKPathSwitch` is on:
///    - Phase 1 (small files: `Models/`, `MCP/`, `Templates/` + `SecretStore` + `LocalSecretFailures`) completes and
///      populates `ModelManager` / `MCPService` / `ChatTemplateManager` BEFORE revealing the conversation list.
///    - Conversation list opens immediately (deduplicated merge of indexed files + not-yet-migrated / failed legacy DB
///      conversations) while background CloudKit read-only pull + Phase 2 migrate conversations newest-to-oldest.
/// 2. Temporary read-only `sdb` overlay retirement:
///    - Retires small-file `sdb` overlay once `smallFilesCompleted == true` for the active area.
///    - Retires normal conversation `sdb` overlay once `conversationsCompleted == true` for the active area, keeping
///      ONLY conversations currently in `failedItems` visible from read-only `Objects.db` (read-only fallback mode).
/// 3. Mid-migration on-demand conversion (`ensureConversationMigrated` / `ensureConversationMigratedOnQueue`) for open,
///    send, rename/favorite/icon edit, and tombstone cleanup on delete.
/// 4. Live Combine publishers for the conversation list's subtle top progress bar (`progress`) and ChatView / Settings
///    failed-item indicators (`failedItems`).
/// 5. Clean stop & resume across `DataAreaSwitchCoordinator` root switches and live iCloud account changes.
///
/// With `KWWKPathSwitch` off, nothing here runs and 5.x behavior is 100% untouched.
final class DataAreaMigrationCoordinator: @unchecked Sendable {
    static let shared = DataAreaMigrationCoordinator()

    /// Published on main thread for `ConversationSelectionView`'s subtle top progress bar.
    let progress = CurrentValueSubject<MigrationProgress, Never>(MigrationProgress())
    /// Published on main thread for `ChatView` read-only fallback banners and Settings -> Items Not Updated.
    let failedItems = CurrentValueSubject<[MigrationFailureRecord], Never>([])

    private struct State {
        var isStarted = false
        var generation = 0
        var activeAreaIdentity: String?
        var activeAreaRootPath: String?
        var activeMigrationState: MigrationState?
        var launchTask: Task<Void, Never>?
        var backgroundTask: Task<MigrationRunResult?, Never>?
        var cloudPullerFactory: @Sendable () -> any LegacyCloudKitPulling = {
            LegacyCloudKitPuller(containerIdentifier: CloudKitConfig.containerIdentifier)
        }
        var configurationProvider: @Sendable () -> DataAreaMigrationOrchestrator.Configuration = {
            DataAreaMigrationOrchestrator.Configuration()
        }
        var beforeItemHook: (@Sendable (MigrationItemKey, Int) throws -> Void)?
        var itemFailureHook: (@Sendable (MigrationItemKey) throws -> Void)?
        var phase1DidCompleteObserver: (@Sendable (MigrationState) -> Void)?
        var pausePhase2Gate: CheckedContinuation<Void, Never>?
        var shouldPauseBeforePhase2 = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    private init() {}

    // MARK: Injectable Hooks (Tests)

    var cloudPullerFactory: @Sendable () -> any LegacyCloudKitPulling {
        get { state.withLock { $0.cloudPullerFactory } }
        set { state.withLock { $0.cloudPullerFactory = newValue } }
    }

    var configurationProvider: @Sendable () -> DataAreaMigrationOrchestrator.Configuration {
        get { state.withLock { $0.configurationProvider } }
        set { state.withLock { $0.configurationProvider = newValue } }
    }

    var beforeItemHook: (@Sendable (MigrationItemKey, Int) throws -> Void)? {
        get { state.withLock { $0.beforeItemHook } }
        set { state.withLock { $0.beforeItemHook = newValue } }
    }

    var itemFailureHook: (@Sendable (MigrationItemKey) throws -> Void)? {
        get { state.withLock { $0.itemFailureHook } }
        set { state.withLock { $0.itemFailureHook = newValue } }
    }

    var phase1DidCompleteObserver: (@Sendable (MigrationState) -> Void)? {
        get { state.withLock { $0.phase1DidCompleteObserver } }
        set { state.withLock { $0.phase1DidCompleteObserver = newValue } }
    }

    /// Test helper: when true, launch pauses right after Phase 1 + list reveal and before starting Phase 2 so tests
    /// can deterministically exercise mid-migration user actions (open, send, edit, delete) on unmigrated conversations.
    var pausesBeforePhase2ForTesting: Bool {
        get { state.withLock { $0.shouldPauseBeforePhase2 } }
        set { state.withLock { $0.shouldPauseBeforePhase2 = newValue } }
    }

    func resumePausedPhase2ForTesting() {
        let cont = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.shouldPauseBeforePhase2 = false
            defer { s.pausePhase2Gate = nil }
            return s.pausePhase2Gate
        }
        cont?.resume()
    }

    // MARK: Overlay Retirement & Failed-Item Queries

    /// Whether `ModelManager`, `MCPService`, and `ChatTemplateManager` should overlay legacy read-only `sdb` rows.
    /// Retires (`false`) once Phase 1 (`smallFilesCompleted`) completes for `area` (Ato 5817 item 2).
    func shouldOverlayLegacySmallFiles(for area: (any DataArea)?) -> Bool {
        guard ConversationSessionManager.usesConversationFile() else { return true }
        guard let area else { return true }
        return state.withLock { s in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(area.identity)
            else { return true }
            return !migrationState.smallFilesCompleted
        }
    }

    /// Whether `ConversationManager` should overlay normal legacy read-only `sdb` conversation rows.
    /// Retires (`false`) once Phase 2 (`conversationsCompleted`) completes for `area` (Ato 5817 item 2).
    func shouldOverlayLegacyConversations(for area: (any DataArea)?) -> Bool {
        guard ConversationSessionManager.usesConversationFile() else { return true }
        guard let area else { return true }
        return state.withLock { s in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(area.identity)
            else { return true }
            return !migrationState.conversationsCompleted
        }
    }

    /// Lowercased ids of conversations currently listed in `failedItems` for `area`.
    func failedConversationIds(for area: (any DataArea)?) -> Set<String> {
        guard ConversationSessionManager.usesConversationFile(), let area else { return [] }
        return state.withLock { s in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(area.identity)
            else { return [] }
            return migrationState.failedConversationIds
        }
    }

    /// Whether `identifier` is currently a failed-migration conversation that must open in read-only fallback mode.
    func isFailedConversation(_ identifier: Conversation.ID, for area: (any DataArea)? = nil) -> Bool {
        guard ConversationSessionManager.usesConversationFile() else { return false }
        let resolvedArea = area ?? currentActiveArea()
        guard let resolvedArea else { return false }
        let key = MigrationState.failureKey(kind: .conversation, id: identifier)
        return state.withLock { s in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(resolvedArea.identity)
            else { return false }
            return migrationState.failedItems[key] != nil
        }
    }

    /// Current cached migration state snapshot (primarily for diagnostics and tests).
    var currentState: MigrationState? {
        state.withLock { $0.activeMigrationState }
    }

    /// True once `startAtLaunch()` or an explicit migration action has initialized the coordinator.
    var hasStarted: Bool {
        state.withLock { $0.isStarted }
    }

    // MARK: Launch Orchestration (Phase 1 -> Reveal List -> Background CloudKit Pull + Phase 2)

    /// Starts the 6.0 launch pipeline off the main thread when `KWWKPathSwitch` is on (returns immediately):
    /// 1. Prepares the data area off-main.
    /// 2. Runs Phase 1 (small files + Keychain) and reloads `ModelManager` / `MCPService` / `ChatTemplateManager`
    ///    BEFORE revealing the conversation list (Ato question 4 item 1).
    /// 3. Reveals the conversation list via `ConversationManager.attachDataAreaForLaunch`.
    /// 4. Runs background read-only CloudKit pull (if needed) + Phase 2 conversations newest-to-oldest.
    func startAtLaunch() {
        guard ConversationSessionManager.usesConversationFile() else { return }
        let listToken = ConversationManager.shared.files.startListing()
        let (gen, previousBg, previousLaunch) = state.withLock { s -> (Int, Task<MigrationRunResult?, Never>?, Task<Void, Never>?) in
            s.isStarted = true
            s.generation += 1
            let oldBg = s.backgroundTask
            let oldLaunch = s.launchTask
            s.backgroundTask = nil
            s.launchTask = nil
            return (s.generation, oldBg, oldLaunch)
        }
        previousBg?.cancel()
        previousLaunch?.cancel()

        let prepare = ConversationManager.prepareDataAreaAtLaunch
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await runLaunchPipeline(prepare: prepare, listToken: listToken, generation: gen)
        }
        state.withLock { s in
            if s.generation == gen { s.launchTask = task }
        }
    }

    /// Awaits completion of the launch pipeline (Phase 1 + SmallFiles reload + conversation list reveal).
    func waitForLaunchReady() async {
        let task = state.withLock { $0.launchTask }
        await task?.value
    }

    /// Awaits completion of both launch and any active background Phase 2 migration task.
    func waitForBackgroundMigration() async {
        await waitForLaunchReady()
        let bg = state.withLock { $0.backgroundTask }
        _ = await bg?.value
    }

    private func runLaunchPipeline(
        prepare: @escaping @Sendable () throws -> Void,
        listToken: Int,
        generation: Int,
    ) async {
        do {
            try prepare()
        } catch {
            Logger.app.errorFile("[Migration] cannot open data area at launch: \(error)")
        }
        guard isCurrentGeneration(generation), ConversationManager.shared.files.isCurrentGeneration(listToken) else {
            return
        }
        guard let root = try? FDConvSession.packageRoot(), let area = DataAreaRegistry.area(containing: root) else {
            FDConvSession.removeDeletedPackages()
            await MainActor.run {
                ConversationManager.shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: listToken) {
                    ConversationManager.shared.scanAll()
                }
            }
            return
        }

        let stateURL = MigrationStateStore.fileURL(for: area)
        let initialState = MigrationStateStore.read(from: stateURL)
        applyStateSnapshot(initialState, for: area)

        let localModels = await MainActor.run { FDConvSession.localModelNames() }
        let secretStore = ModelManager.shared.secretStore

        // Phase 1: Migrate local small files FIRST (fast, local-only, never blocks on 60 s CloudKit network wait)
        // so default model and Keychain keys are ready BEFORE showing the conversation list (Ato Q4 item 1).
        let config = state.withLock { $0.configurationProvider() }
        let hasSecretFailures = !LocalSecretFailures.all(in: LocalSecretFailures.fileURL(for: area)).isEmpty
        let needsPhase1 = !area.access.isReadOnly
            && (!initialState.matchesAreaIdentity(area.identity)
                || !initialState.smallFilesCompleted
                || initialState.hasRetriableSmallFileFailures(maxAutoRetryAttempts: config.maxAutoRetryAttempts)
                || hasSecretFailures)
        if needsPhase1 {
            let phase1Orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: nil,
                publishProgress: false,
            )
            do {
                let phase1Result = try await phase1Orchestrator.runPhase1SmallFilesOnly(configuration: config)
                applyStateSnapshot(phase1Result.state, for: area)
            } catch {
                Logger.app.errorFile("[Migration] Phase 1 small-file migration stopped: \(error)")
                applyStateSnapshot(MigrationStateStore.read(from: stateURL), for: area)
            }
        }

        guard isCurrentGeneration(generation) else { return }

        // Reload all three small-file managers BEFORE revealing the conversation list so default model & keys are live.
        await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)
        let afterPhase1 = state.withLock { $0.activeMigrationState } ?? MigrationStateStore.read(from: stateURL)
        let observer = state.withLock { $0.phase1DidCompleteObserver }
        observer?(afterPhase1)

        guard isCurrentGeneration(generation) else { return }

        // Reveal the conversation list (deduplicated merge of indexed files + not-yet-migrated / failed legacy rows).
        await ConversationManager.attachDataAreaForLaunch(area: area, token: listToken)

        guard isCurrentGeneration(generation) else { return }

        // Start background CloudKit pull + Phase 2 (conversations newest-to-oldest).
        startBackgroundMigrationIfNeeded(for: area, generation: generation, phase1AlreadyRanThisLaunch: needsPhase1)
    }

    private func waitIfPausedBeforePhase2ForTesting(generation: Int) async {
        let shouldPause = state.withLock { $0.shouldPauseBeforePhase2 && $0.generation == generation }
        guard shouldPause, !Task.isCancelled else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                guard s.shouldPauseBeforePhase2, s.generation == generation, !Task.isCancelled else { return true }
                s.pausePhase2Gate = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Starts background CloudKit pull + Phase 2 migration for `area` if any work remains.
    private func startBackgroundMigrationIfNeeded(
        for area: any DataArea,
        generation: Int,
        phase1AlreadyRanThisLaunch: Bool = false,
    ) {
        guard !area.access.isReadOnly else { return }
        let stateURL = MigrationStateStore.fileURL(for: area)
        let diskState = MigrationStateStore.read(from: stateURL)
        applyStateSnapshot(diskState, for: area)

        let config = state.withLock { $0.configurationProvider() }
        let hasRetriableConversations = diskState.failedItems.values.contains {
            $0.kind == .conversation && $0.attempts < config.maxAutoRetryAttempts
        }
        let hasRetriableSmallFiles = !phase1AlreadyRanThisLaunch
            && diskState.hasRetriableSmallFileFailures(maxAutoRetryAttempts: config.maxAutoRetryAttempts)
        let needsWork = !diskState.matchesAreaIdentity(area.identity)
            || !diskState.smallFilesCompleted
            || !diskState.conversationsCompleted
            || hasRetriableConversations
            || hasRetriableSmallFiles
            || diskState.pendingLegacyCloudPull
            || (SyncEngine.isSyncEnabled && !diskState.legacyPullCompletedOnce)
        guard needsWork else {
            publishProgress(MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: diskState.failedItems.count))
            return
        }

        let task = Task.detached(priority: .utility) { [weak self] () -> MigrationRunResult? in
            guard let self else { return nil }
            // Optionally pause before Phase 2 starts so unit tests can exercise mid-migration actions deterministically
            // after `waitForLaunchReady()` returns.
            await waitIfPausedBeforePhase2ForTesting(generation: generation)
            guard isCurrentGeneration(generation), !Task.isCancelled else { return nil }
            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let secretStore = ModelManager.shared.secretStore
            let reconciler = ConversationManager.shared.files.activeReconciler
            var runConfig = state.withLock { $0.configurationProvider() }
            if phase1AlreadyRanThisLaunch {
                runConfig.skipSmallFilesWhenNoPullChanges = true
            }
            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: true,
            )
            do {
                let result = try await orchestrator.run(configuration: runConfig)
                guard isCurrentGeneration(generation) else { return result }
                applyStateSnapshot(result.state, for: area)
                if result.legacyPullHadSmallFileChanges || result.smallFilesMigrated > 0 {
                    await SmallFilesCoordinator.shared.reloadNow()
                }
                await MainActor.run {
                    ConversationManager.shared.scanAll()
                    DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
                }
                if !result.stoppedEarly {
                    publishProgress(MigrationProgress(
                        phase: .completed,
                        completed: 0,
                        total: 0,
                        failedCount: result.state.failedItems.count,
                    ))
                }
                return result
            } catch {
                Logger.app.errorFile("[Migration] background migration ended with error: \(error)")
                let latest = MigrationStateStore.read(from: stateURL)
                applyStateSnapshot(latest, for: area)
                publishProgress(MigrationProgress(phase: .stopped, completed: 0, total: 0, failedCount: latest.failedItems.count))
                return nil
            }
        }
        state.withLock { s in
            if s.generation == generation {
                s.backgroundTask = task
            } else {
                task.cancel()
            }
        }
    }

    // MARK: On-Demand Mid-Migration Single-Conversation Conversion (Ato Q4 item 3)

    /// Migrates one not-yet-migrated conversation on-demand asynchronously on `DataAreaQueue.conversation(id)`.
    @discardableResult
    func ensureConversationMigrated(id: Conversation.ID) async throws -> SingleConversationMigrationOutcome {
        guard ConversationSessionManager.usesConversationFile() else { return .notFoundInLegacyDB }
        let area: (any DataArea)? = try await DataAreaQueue.shared.perform {
            if let active = FDConvDataArea.activeArea { return active }
            guard let root = try? FDConvSession.packageRoot() else { return nil }
            return DataAreaRegistry.area(containing: root)
        }
        guard let area else { return .notFoundInLegacyDB }
        let localModels = await MainActor.run { FDConvSession.localModelNames() }
        return try await DataAreaQueue.conversation(id.lowercased()).perform {
            try self.ensureConversationMigratedOnQueue(
                id: id,
                area: area,
                storage: sdb,
                localModels: localModels,
            )
        }
    }

    /// Synchronous on-demand migration for callers ALREADY executing on `DataAreaQueue.conversation(id)`
    /// (`FDConvSession.openOnQueue` and `ConversationManager.describeConversationOnQueue`).
    /// Never modifies `Objects.db`; verifies the written package and records completion in `Local/migration.json`.
    @discardableResult
    func ensureConversationMigratedOnQueue(
        id: Conversation.ID,
        area: any DataArea,
        storage: Storage,
        localModels: [String: String],
    ) throws -> SingleConversationMigrationOutcome {
        guard ConversationSessionManager.usesConversationFile() else { return .notFoundInLegacyDB }
        let stateURL = MigrationStateStore.fileURL(for: area)
        let reconciler = ConversationManager.shared.files.activeReconciler
        let failureHook = state.withLock { $0.itemFailureHook }
        do {
            let outcome = try DataAreaMigrationOrchestrator.migrateSingleConversationOnQueue(
                id: id,
                area: area,
                storage: storage,
                migrationStateURL: stateURL,
                localModels: localModels,
                reconciler: reconciler,
                itemFailureHook: failureHook,
            )
            let updated = MigrationStateStore.read(from: stateURL)
            if state.withLock({ $0.isStarted || $0.activeMigrationState != nil }) {
                applyStateSnapshot(updated, for: area)
            }
            return outcome
        } catch {
            let updated = MigrationStateStore.read(from: stateURL)
            applyStateSnapshot(updated, for: area)
            throw error
        }
    }

    // MARK: Settings Actions ("Re-import from Previous iCloud" & "Try Again")

    /// Forces a read-only CloudKit pull from the legacy `FlowDownSync` zone and idempotently merges any missing or
    /// newer items into the active 6.0 data area (table 5). Never modifies `Objects.db` or uploads to CloudKit.
    /// Serialized through `DataAreaSwitchCoordinator` so it never races with sync switches, account changes, or erase
    /// (Ato 5824 M2).
    func reimportFromPreviousICloud() async throws -> DataAreaReimportOutcome {
        guard ConversationSessionManager.usesConversationFile() else {
            return DataAreaReimportOutcome(deferred: false, result: MigrationRunResult())
        }
        return try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in
            await stopAndWait()

            let area = try await resolveActiveAreaForAction()
            if case let .readOnly(version) = area.access {
                throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
            }

            let gen = state.withLock { s -> Int in
                s.isStarted = true
                s.generation += 1
                return s.generation
            }

            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let secretStore = ModelManager.shared.secretStore
            let reconciler = ConversationManager.shared.files.activeReconciler
            var config = state.withLock { $0.configurationProvider() }
            config.forceLegacyCloudPull = true
            config.skipLegacyCloudPull = false

            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: true,
            )
            let result = try await orchestrator.run(configuration: config)
            if isCurrentGeneration(gen) {
                applyStateSnapshot(result.state, for: area)
            }
            await SmallFilesCoordinator.shared.reloadNow()
            if let reconciler {
                await reconciler.drain()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            await MainActor.run {
                ConversationManager.shared.scanAll()
                DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
            }
            publishProgress(MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: result.state.failedItems.count))
            return DataAreaReimportOutcome(deferred: result.legacyPullDeferred, result: result)
        }
    }

    /// Manually retries all failed items (ignoring the 3-attempt automatic cap; `includeExhaustedRetries: true`).
    /// Serialized through `DataAreaSwitchCoordinator` to prevent re-entrancy or races with area switches (Ato 5824 M2).
    @discardableResult
    func retryFailedItems() async throws -> MigrationRunResult {
        guard ConversationSessionManager.usesConversationFile() else {
            return MigrationRunResult()
        }
        return try await DataAreaSwitchCoordinator.shared.runSerializedOperation { [self] in
            await stopAndWait()

            let area = try await resolveActiveAreaForAction()
            if case let .readOnly(version) = area.access {
                throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
            }

            let stateURL = MigrationStateStore.fileURL(for: area)
            let previouslyFailedConvIds = MigrationStateStore.read(from: stateURL).failedConversationIds

            let gen = state.withLock { s -> Int in
                s.isStarted = true
                s.generation += 1
                return s.generation
            }

            let localModels = await MainActor.run { FDConvSession.localModelNames() }
            let secretStore = ModelManager.shared.secretStore
            let reconciler = ConversationManager.shared.files.activeReconciler
            var config = state.withLock { $0.configurationProvider() }
            config.includeExhaustedRetries = true
            config.skipLegacyCloudPull = !MigrationStateStore.read(from: stateURL).pendingLegacyCloudPull

            let orchestrator = makeOrchestrator(
                area: area,
                secretStore: secretStore,
                localModels: localModels,
                reconciler: reconciler,
                publishProgress: true,
            )
            let result = try await orchestrator.run(configuration: config)
            if isCurrentGeneration(gen) {
                applyStateSnapshot(result.state, for: area)
            }
            await SmallFilesCoordinator.shared.reloadNow()
            if let reconciler {
                await reconciler.drain()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }

            let recoveredIds = previouslyFailedConvIds.subtracting(result.state.failedConversationIds)
            await MainActor.run {
                for recoveredLowerId in recoveredIds {
                    for existingId in ConversationManager.shared.conversations.value.keys
                        where existingId.lowercased() == recoveredLowerId
                    {
                        ConversationSessionManager.shared.invalidateSession(for: existingId)
                    }
                    ConversationSessionManager.shared.invalidateSession(for: recoveredLowerId)
                }
                ConversationManager.shared.scanAll()
                DataAreaSyncStatusMonitor.shared.refreshCountsOnly()
            }
            publishProgress(MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: result.state.failedItems.count))
            return result
        }
    }

    // MARK: Root Switching, Deletion & Maintenance Coordination

    /// Stops any active launch or background migration pass and waits for it to exit cleanly before a data-area switch.
    func stopAndWait() async {
        let (launchTask, bgTask, pausedGate) = state.withLock { s -> (Task<Void, Never>?, Task<MigrationRunResult?, Never>?, CheckedContinuation<Void, Never>?) in
            s.generation += 1
            let lt = s.launchTask
            let bt = s.backgroundTask
            let gate = s.pausePhase2Gate
            s.launchTask = nil
            s.backgroundTask = nil
            s.pausePhase2Gate = nil
            return (lt, bt, gate)
        }
        pausedGate?.resume()
        launchTask?.cancel()
        bgTask?.cancel()
        await launchTask?.value
        _ = await bgTask?.value
        publishProgress(MigrationProgress(phase: .idle, completed: 0, total: 0, failedCount: failedItems.value.count))
    }

    /// Called by `DataAreaSwitchCoordinator.activateArea(_:)` after switching to a new active data area.
    func handleActiveAreaChanged(to area: any DataArea) {
        guard ConversationSessionManager.usesConversationFile() else { return }
        let (started, gen) = state.withLock { s -> (Bool, Int) in
            s.activeAreaIdentity = area.identity
            s.activeAreaRootPath = area.rootURL.standardizedFileURL.path
            s.generation += 1
            return (s.isStarted, s.generation)
        }
        let diskState = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
        if started {
            applyStateSnapshot(diskState, for: area)
            startBackgroundMigrationIfNeeded(for: area, generation: gen)
        } else if diskState.matchesAreaIdentity(area.identity) {
            applyStateSnapshot(diskState, for: area)
        } else {
            state.withLock { $0.activeMigrationState = nil }
            publishFailedItems([])
        }
    }

    /// Removes one item from `failedItems` (for example when the user deletes a failed conversation).
    func clearFailedItem(kind: MigrationItemKind, id: String, for area: (any DataArea)? = nil) {
        guard ConversationSessionManager.usesConversationFile() else { return }
        guard let targetArea = area ?? currentActiveArea() else { return }
        let failKey = MigrationState.failureKey(kind: kind, id: id)
        let stateURL = MigrationStateStore.fileURL(for: targetArea)
        let shouldUpdate = state.withLock { s -> Bool in
            guard let migrationState = s.activeMigrationState,
                  migrationState.matchesAreaIdentity(targetArea.identity)
            else { return false }
            return migrationState.failedItems[failKey] != nil
        }
        guard shouldUpdate else { return }
        DataAreaQueue.shared.enqueue { [weak self] in
            if let updated = try? MigrationStateStore.update(at: stateURL, { $0.failedItems.removeValue(forKey: failKey) }) {
                self?.applyStateSnapshot(updated, for: targetArea)
            }
        }
    }

    /// Marks migration completed and clears all `failedItems` for `area` after `DataMaintenance.eraseAllData()` writes
    /// deletion markers for every legacy DB item, closing temporary read-only overlays immediately (Ato 5824 M4).
    func markMigrationCompletedAfterEraseOnQueue(for area: any DataArea) {
        let stateURL = MigrationStateStore.fileURL(for: area)
        if let updated = try? MigrationStateStore.update(at: stateURL, { state in
            state.prepareForAreaIdentity(area.identity)
            state.smallFilesCompleted = true
            state.conversationsCompleted = true
            state.failedItems.removeAll()
        }) {
            applyStateSnapshot(updated, for: area)
        } else {
            var fallback = MigrationState()
            fallback.targetAreaIdentity = area.identity
            fallback.smallFilesCompleted = true
            fallback.conversationsCompleted = true
            applyStateSnapshot(fallback, for: area)
        }
        publishProgress(MigrationProgress(phase: .completed, completed: 0, total: 0, failedCount: 0))
    }

    /// Resets coordinator state and test hooks back to production defaults (tests).
    func resetForTesting() async {
        await stopAndWait()
        state.withLock { s in
            s = State()
        }
        await MainActor.run {
            progress.send(MigrationProgress())
            failedItems.send([])
        }
    }

    // MARK: Internals

    private func isCurrentGeneration(_ token: Int) -> Bool {
        state.withLock { $0.generation == token }
    }

    private func currentActiveArea() -> (any DataArea)? {
        if let area = SmallFilesCoordinator.shared.activeArea { return area }
        if let area = FDConvDataArea.activeArea { return area }
        if let root = FDConvSession.packageRootWithoutWaiting() {
            return DataAreaRegistry.area(containing: root)
        }
        return nil
    }

    private func resolveActiveAreaForAction() async throws -> any DataArea {
        if let area = currentActiveArea() { return area }
        return try await DataAreaQueue.shared.perform {
            try FDConvDataArea.prepare().area
        }
    }

    private func makeOrchestrator(
        area: any DataArea,
        secretStore: SecretStore,
        localModels: [String: String],
        reconciler: ConversationIndexReconciler?,
        publishProgress shouldPublishProgress: Bool,
    ) -> DataAreaMigrationOrchestrator {
        let puller = state.withLock { $0.cloudPullerFactory() }
        let beforeItem = state.withLock { $0.beforeItemHook }
        let itemFailure = state.withLock { $0.itemFailureHook }
        let expectedRootPath = area.rootURL.standardizedFileURL.path
        let migrationStateURL = MigrationStateStore.fileURL(for: area)
        let currentAreaIdentity: @Sendable () -> String = {
            guard let liveArea = FDConvDataArea.activeArea ?? SmallFilesCoordinator.shared.activeArea else {
                return DataAreaRegistry.area(containing: area.rootURL)?.identity ?? ""
            }
            // Detect both identity changes (account switch / sign-out) and root path switches.
            if liveArea.rootURL.standardizedFileURL.path != expectedRootPath {
                return liveArea.identity + "::" + liveArea.rootURL.standardizedFileURL.path
            }
            return liveArea.identity
        }
        let onPhase1Completed: @Sendable (MigrationState) async -> Void = { [weak self] updatedState in
            guard let self else { return }
            applyStateSnapshot(updatedState, for: area)
        }
        let onProgress: (@Sendable (MigrationProgress) -> Void)?
        if shouldPublishProgress {
            onProgress = { [weak self] update in
                guard let self else { return }
                publishProgress(update)
            }
        } else {
            onProgress = nil
        }
        return DataAreaMigrationOrchestrator(
            storage: sdb,
            area: area,
            migrationStateURL: migrationStateURL,
            secretStore: secretStore,
            localModels: localModels,
            cloudPuller: puller,
            reconciler: reconciler,
            currentAreaIdentity: currentAreaIdentity,
            onPhase1Completed: onPhase1Completed,
            onProgress: onProgress,
            beforeItem: beforeItem,
            itemFailureHook: itemFailure,
        )
    }

    private func applyStateSnapshot(_ migrationState: MigrationState, for area: any DataArea) {
        let sortedFailures = migrationState.failedItems.values.sorted { lhs, rhs in
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            if lhs.title != rhs.title { return lhs.title < rhs.title }
            return lhs.id < rhs.id
        }
        state.withLock { s in
            s.activeAreaIdentity = area.identity
            s.activeAreaRootPath = area.rootURL.standardizedFileURL.path
            s.activeMigrationState = migrationState
        }
        publishFailedItems(sortedFailures)
    }

    private func publishProgress(_ update: MigrationProgress) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if progress.value != update {
                progress.send(update)
            }
        }
    }

    private func publishFailedItems(_ items: [MigrationFailureRecord]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if failedItems.value != items {
                failedItems.send(items)
            }
        }
    }
}
