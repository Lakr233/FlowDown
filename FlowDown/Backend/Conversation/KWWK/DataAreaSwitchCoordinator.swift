import Foundation
import os
import Storage

/// Outcome of toggling iCloud Sync via `DataAreaSwitchCoordinator.setSyncEnabled(_:)` (step 3, commit 6).
enum DataAreaSwitchOutcome: Sendable {
    case switched(area: any DataArea, report: DataAreaMergeReport)
    case stayedLocal(area: (any DataArea)?, status: DataAreaSyncStatus)
    case alreadyActive(area: (any DataArea)?)
}

/// Non-reentrant async FIFO gate serializing data-area switches, live account changes, erase, delete, and reset so
/// two operations can never interleave or race across `await` suspension points.
final class AsyncSerialGate: @unchecked Sendable {
    private struct State {
        var locked = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var idleCallbacks: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isLocked: Bool {
        state.withLock { $0.locked }
    }

    func whenIdle(_ callback: @escaping @Sendable () -> Void) {
        let runNow = state.withLock { s -> Bool in
            guard s.locked else { return true }
            s.idleCallbacks.append(callback)
            return false
        }
        if runNow {
            callback()
        }
    }

    func withLock<T>(_ operation: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { s -> Bool in
                if !s.locked {
                    s.locked = true
                    return true
                }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    private func release() {
        let (next, callbacks) = state.withLock { s -> (CheckedContinuation<Void, Never>?, [@Sendable () -> Void]) in
            if !s.waiters.isEmpty {
                return (s.waiters.removeFirst(), [])
            }
            s.locked = false
            let pending = s.idleCallbacks
            s.idleCallbacks.removeAll()
            return (nil, pending)
        }
        next?.resume()
        for callback in callbacks {
            callback()
        }
    }
}

/// Serializes live data-area transitions for FlowDown 6.0 (step 3, commit 6):
/// - Sync toggle ON (Local -> iCloud merge) and OFF (iCloud -> Local copy, leaving iCloud untouched).
/// - Live iCloud account / sign-in / sign-out switches on `.NSUbiquityIdentityDidChange`.
/// - Serialized maintenance operations (`DataMaintenance.eraseAllData`, `deleteICloudData`, `reset`).
///
/// Every file operation, container lookup, and merge runs strictly off the main thread.
final class DataAreaSwitchCoordinator: @unchecked Sendable {
    static let shared = DataAreaSwitchCoordinator()

    private let gate = AsyncSerialGate()

    private init() {}

    /// True while a serialized data-area switch, live account change, erase, delete, or reset is running.
    var isTransitioning: Bool {
        gate.isLocked
    }

    /// Invokes `work` on the main actor once all queued serialized data-area transitions finish.
    func whenTransitionFinished(_ work: @escaping @MainActor @Sendable () -> Void) {
        gate.whenIdle {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    }

    /// Runs `operation` mutually exclusively with all sync toggles, live account switches, and maintenance actions.
    func runSerializedOperation<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        try await gate.withLock {
            try await operation()
        }
    }

    /// Persists the iCloud Sync preference and switches the active 6.0 data area off-main (with two-way merge when
    /// turning ON, or non-destructive iCloud -> Local copy when turning OFF).
    @discardableResult
    func setSyncEnabled(_ enabled: Bool) async throws -> DataAreaSwitchOutcome {
        try await gate.withLock {
            await DataAreaSyncStatusMonitor.shared.setSwitching(true)
            do {
                let outcome: DataAreaSwitchOutcome = if enabled {
                    try await enableSyncLocked()
                } else {
                    try await disableSyncLocked()
                }
                await MainActor.run {
                    DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
                }
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                return outcome
            } catch {
                await MainActor.run {
                    DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
                }
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                throw error
            }
        }
    }

    /// Handles `.NSUbiquityIdentityDidChange` live while the app is running: checks account identity via
    /// `DataAreaState.sameAccount(as:)` (unarchived `isEqual`, preserving index across OS-upgrade token re-archiving),
    /// and switches active root, index, and small-file coordinator live when the account or availability changed.
    func handleAccountIdentityChange() async {
        await gate.withLock {
            guard let current = FDConvDataArea.activeResult else { return }
            // Before anything else: what waits from Files is for the account that is left.
            FilesRequestRunner.shared.stop()
            let directories: LocalDirectories
            let environment: DataAreaEnvironment
            do {
                (directories, environment) = try await DataAreaQueue.shared.perform {
                    (try FDConvDataArea.directoriesProvider(), FDConvDataArea.currentEnvironment())
                }
            } catch {
                Logger.app.errorFile("[DataAreaSwitch] cannot inspect environment after account change: \(error)")
                return
            }

            let chosen = DataAreaChooser.choose(
                environment,
                directories: directories,
                versions: FDConvDataArea.versionProviderFactory(),
            )
            let candidateToken = chosen.kind == .iCloud ? environment.ubiquityIdentityToken : nil
            let candidateState = DataAreaState(
                kind: chosen.kind,
                identity: chosen.identity,
                formatVersion: current.state.formatVersion,
                ubiquityIdentityToken: candidateToken,
            )

            if current.state.sameAccount(as: candidateState) {
                // Same account (e.g. OS-upgrade re-archived token bytes): keep active area & index untouched,
                // refreshing stored token bytes in `state.json` if needed.
                if current.state.ubiquityIdentityToken != candidateToken {
                    var updated = current.state
                    updated.ubiquityIdentityToken = candidateToken
                    let updatedSnapshot = updated
                    do {
                        try await DataAreaQueue.shared.perform {
                            try updatedSnapshot.write(to: directories.state)
                        }
                        FDConvDataArea.updateActiveState(updatedSnapshot)
                    } catch {
                        Logger.app.errorFile("[DataAreaSwitch] cannot update refreshed identity token: \(error)")
                    }
                }
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                return
            }

            Logger.app.infoFile("[DataAreaSwitch] live account change detected: \(current.state.identity) -> \(chosen.identity)")
            await DataAreaSyncStatusMonitor.shared.setSwitching(true)

            let previousSelection = await stopActiveSessionsAndWatchers()
            if current.area.kind == .iCloud {
                DataAreaStorageQuotaTracker.shared.clear(forAreaRoot: current.area.rootURL)
            }

            // If the user already had sync ON on Local (because they were previously signed out or iCloud Drive was off)
            // and just signed in / turned iCloud Drive ON, merge their local data into iCloud so nothing is stranded.
            if current.area.kind == .local, chosen.kind == .iCloud, environment.syncEnabled {
                do {
                    _ = try await mergeLocalIntoICloudOffMain(
                        directories: directories,
                        environment: environment,
                    )
                } catch {
                    Logger.app.errorFile("[DataAreaSwitch] cannot merge local data on iCloud sign-in: \(error)")
                }
            }

            do {
                let next = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
                }
                await activateArea(next.area, preferredSelection: previousSelection)
            } catch {
                Logger.app.errorFile("[DataAreaSwitch] cannot reopen data area after account change: \(error)")
                // Reactivate the previous area so reconciler and small-file watchers recover instead of staying stopped
                // (Ato 5807 Medium 3).
                await activateArea(current.area, preferredSelection: previousSelection)
            }

            await MainActor.run {
                DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
            }
            _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
        }
    }

    // MARK: Internals

    private func ensureInitialAreaPreparedOffMain() async {
        guard FDConvDataArea.activeResult == nil else { return }
        _ = try? await DataAreaQueue.shared.perform {
            try FDConvDataArea.prepare()
        }
    }

    private func enableSyncLocked() async throws -> DataAreaSwitchOutcome {
        await ensureInitialAreaPreparedOffMain()
        let previousSyncEnabled = SyncSettings.isSyncEnabled
        let previousArea = FDConvDataArea.activeArea ?? SmallFilesCoordinator.shared.activeArea
        let (directories, environment) = try await DataAreaQueue.shared.perform {
            (try FDConvDataArea.directoriesProvider(), FDConvDataArea.currentEnvironment(syncEnabled: true))
        }
        SyncSettings.setSyncEnabled(true)

        guard environment.ubiquityContainer != nil, environment.ubiquityIdentityToken != nil else {
            // Stay on LocalDataArea; clear switching flag and refresh status so UI immediately shows
            // `.notSignedIn` or `.iCloudDriveDisabled`.
            if FDConvDataArea.activeResult == nil {
                do {
                    let result = try await DataAreaQueue.shared.perform {
                        try FDConvDataArea.reopen(environment: environment, directories: directories, post: false)
                    }
                    await activateArea(result.area)
                } catch {
                    SyncSettings.setSyncEnabled(previousSyncEnabled)
                    throw error
                }
            }
            await MainActor.run {
                DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
            }
            let status = await DataAreaSyncStatusMonitor.shared.refreshNow()
            return .stayedLocal(area: FDConvDataArea.activeArea, status: status)
        }

        if let active = FDConvDataArea.activeArea, active.kind == .iCloud {
            return .alreadyActive(area: active)
        }

        let previousSelection = await stopActiveSessionsAndWatchers()

        do {
            let report = try await mergeLocalIntoICloudOffMain(
                directories: directories,
                environment: environment,
            )
            let next = try await DataAreaQueue.shared.perform {
                try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
            }
            await activateArea(next.area, preferredSelection: previousSelection)
            return .switched(area: next.area, report: report)
        } catch {
            SyncSettings.setSyncEnabled(previousSyncEnabled)
            if let previousArea {
                await activateArea(previousArea, preferredSelection: previousSelection)
            }
            throw error
        }
    }

    private func disableSyncLocked() async throws -> DataAreaSwitchOutcome {
        await ensureInitialAreaPreparedOffMain()
        let previousSyncEnabled = SyncSettings.isSyncEnabled
        let (directories, environment) = try await DataAreaQueue.shared.perform {
            (try FDConvDataArea.directoriesProvider(), FDConvDataArea.currentEnvironment(syncEnabled: false))
        }
        SyncSettings.setSyncEnabled(false)
        BackgroundSyncCoordinator.shared.handleSyncStateChanged(isEnabled: false, areaKind: .local)

        let currentArea = FDConvDataArea.activeArea ?? SmallFilesCoordinator.shared.activeArea
        guard let iCloudArea = currentArea, iCloudArea.kind == .iCloud else {
            return .alreadyActive(area: currentArea)
        }

        // What was changed in Files belongs into the data that is copied now. What still waits for a download is kept for
        // when sync is on again.
        await FilesRequestRunner.shared.run(whileSwitching: true, waitingAtMost: 10)
        let previousSelection = await stopActiveSessionsAndWatchers()

        do {
            let report = try await DataAreaQueue.shared.perform {
                try directories.prepare()
                let versions = FDConvDataArea.versionProviderFactory()
                let localArea = LocalDataArea(rootURL: directories.localData, versions: versions)
                _ = DataAreaFormat.prepare(localArea, downloadWait: 0)
                let previouslyRegistered = DataAreaRegistry.area(containing: localArea.rootURL)
                DataAreaRegistry.register(localArea)
                defer {
                    DataAreaRegistry.unregister(localArea)
                    if let previouslyRegistered { DataAreaRegistry.register(previouslyRegistered) }
                }
                // Before anything can be deleted from the copy.
                try SharedSecretRecord.addItems(of: iCloudArea, to: directories.local)
                return try DataAreaMerger.copyICloudToLocal(icloud: iCloudArea, local: localArea)
            }

            DataAreaStorageQuotaTracker.shared.clear(forAreaRoot: iCloudArea.rootURL)

            let next = try await DataAreaQueue.shared.perform {
                try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
            }
            await activateArea(next.area, preferredSelection: previousSelection)
            return .switched(area: next.area, report: report)
        } catch {
            SyncSettings.setSyncEnabled(previousSyncEnabled)
            await activateArea(iCloudArea, preferredSelection: previousSelection)
            throw error
        }
    }

    private func mergeLocalIntoICloudOffMain(
        directories: LocalDirectories,
        environment: DataAreaEnvironment,
    ) async throws -> DataAreaMergeReport {
        let secretStore = ModelManager.shared.secretStore
        return try await DataAreaQueue.shared.perform {
            try directories.prepare()
            let versions = FDConvDataArea.versionProviderFactory()
            let localArea = LocalDataArea(rootURL: directories.localData, versions: versions)
            if FileManager.default.fileExists(atPath: localArea.rootURL.path) {
                _ = DataAreaFormat.prepare(localArea, downloadWait: 0)
            }
            let icloudArea = DataAreaChooser.choose(environment, directories: directories, versions: versions)
            guard icloudArea.kind == .iCloud else {
                return DataAreaMergeReport()
            }
            _ = DataAreaFormat.prepare(icloudArea, downloadWait: 5)

            let prevLocal = DataAreaRegistry.area(containing: localArea.rootURL)
            let prevICloud = DataAreaRegistry.area(containing: icloudArea.rootURL)
            DataAreaRegistry.register(localArea)
            DataAreaRegistry.register(icloudArea)
            defer {
                DataAreaRegistry.unregister(localArea)
                DataAreaRegistry.unregister(icloudArea)
                if let prevLocal { DataAreaRegistry.register(prevLocal) }
                if let prevICloud { DataAreaRegistry.register(prevICloud) }
            }
            let report = try DataAreaMerger.mergeLocalIntoICloud(local: localArea, icloud: icloudArea)
            SharedSecretRecord.deleteSecretsOfDeletedItems(in: icloudArea, localFolder: directories.local, secretStore: secretStore)
            return report
        }
    }

    /// Cancels active streaming replies, clears active chat selection so empty transitions never spuriously auto-create
    /// conversations, closes/invalidates all cached sessions, stops reconciler & small-file watchers, and drains every
    /// data-area queue off-main so no stale presenter or write can race a transition.
    @discardableResult
    func stopActiveSessionsAndWatchers() async -> Conversation.ID? {
        await DataAreaMigrationCoordinator.shared.stopAndWait()
        _ = await ConversationManager.shared.endAllRepliesBeforeErase()
        let previousSelection = await MainActor.run { () -> Conversation.ID? in
            let current = ChatSelection.shared.latestSelection.identifier
            ChatSelection.shared.select(.none)
            ConversationSessionManager.shared.closeAndInvalidateAllSessions()
            return current
        }
        await ConversationManager.shared.files.resetAndStopReconciler(holdingList: true)
        await SmallFilesCoordinator.shared.deactivate()
        await DataAreaQueue.drainAllQueues()
        return previousSelection
    }

    func activateArea(_ area: any DataArea, preferredSelection: Conversation.ID? = nil) async {
        await ConversationManager.switchDataArea(to: area)
        await SmallFilesCoordinator.shared.activate(area: area)
        DataAreaMigrationCoordinator.shared.handleActiveAreaChanged(to: area)
        BackgroundSyncCoordinator.shared.handleSyncStateChanged(
            isEnabled: SyncSettings.isSyncEnabled,
            areaKind: area.kind,
        )
        await MainActor.run {
            ConversationManager.shared.scanAll()
            if let preferredSelection, ConversationManager.shared.conversationExists(preferredSelection) {
                ChatSelection.shared.select(preferredSelection)
            } else if let selected = ChatSelection.shared.latestSelection.identifier,
                      ConversationManager.shared.conversationExists(selected)
            {
                return
            } else if let first = ConversationManager.shared.usableConversations.first?.id {
                ChatSelection.shared.select(first)
            } else {
                ChatSelection.shared.select(.none)
            }
        }
    }
}
