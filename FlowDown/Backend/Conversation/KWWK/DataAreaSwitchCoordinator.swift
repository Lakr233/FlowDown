import Foundation
import os
import Storage

/// Outcome of toggling iCloud Sync via `DataAreaSwitchCoordinator.setSyncEnabled(_:)` (step 3, commit 6).
enum DataAreaSwitchOutcome: Sendable {
    case switched(area: any DataArea, report: DataAreaMergeReport)
    case stayedLocal(area: (any DataArea)?, status: DataAreaSyncStatus)
    case alreadyActive(area: (any DataArea)?)

    /// In the log.
    var logText: String {
        switch self {
        case let .switched(area, report):
            "switched area=\(area.kind.rawValue) waiting=\(report.waitingForDownload.count) failed=\(report.failedItems.count)"
        case let .stayedLocal(_, status): "stayedLocal status=\(status.logName)"
        case let .alreadyActive(area): "alreadyActive area=\(area?.kind.rawValue ?? "none")"
        }
    }
}

/// Non-reentrant async FIFO gate serializing data-area switches, live account changes, erase, delete, and reset so
/// two operations can never interleave or race across `await` suspension points.
final class AsyncSerialGate: @unchecked Sendable {
    private struct State {
        var locked = false
        /// The one that holds the gate leaves the data area in use, with its list, as it is.
        var keepsArea = false
        /// Nor does it bring conversations into it.
        var addsNothing = false
        var waiters: [(continuation: CheckedContinuation<Void, Never>, keepsArea: Bool)] = []
        var idleCallbacks: [@Sendable () -> Void] = []
        var areaCallbacks: [@Sendable () -> Void] = []
        var listCallbacks: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isLocked: Bool {
        state.withLock { $0.locked }
    }

    /// Whether somebody waits for the one that holds the gate.
    var hasWaiting: Bool {
        state.withLock { !$0.waiters.isEmpty }
    }

    /// Whether the one that holds the gate may replace the data area in use.
    var isReplacingArea: Bool {
        state.withLock { $0.locked && !$0.keepsArea }
    }

    /// Whether the one that holds the gate, or one that waits for it, may bring conversations into an empty list.
    var mayFillList: Bool {
        state.withLock { $0.locked && !$0.addsNothing }
    }

    func whenListIsFilled(_ callback: @escaping @Sendable () -> Void) {
        let runNow = state.withLock { s -> Bool in
            guard s.locked, !s.addsNothing else { return true }
            s.listCallbacks.append(callback)
            return false
        }
        if runNow {
            callback()
        }
    }

    /// The one that holds the gate is done with the data area, which gets nothing more, and still works in it.
    func leaveArea() {
        let callbacks = state.withLock { s -> [@Sendable () -> Void] in
            guard s.locked else { return [] }
            s.keepsArea = true
            s.addsNothing = true
            defer {
                s.areaCallbacks.removeAll()
                s.listCallbacks.removeAll()
            }
            return s.areaCallbacks + s.listCallbacks
        }
        for callback in callbacks {
            callback()
        }
    }

    func whenNotReplacingArea(_ callback: @escaping @Sendable () -> Void) {
        let runNow = state.withLock { s -> Bool in
            guard s.locked, !s.keepsArea else { return true }
            s.areaCallbacks.append(callback)
            return false
        }
        if runNow {
            callback()
        }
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

    func withLock<T>(keepsArea: Bool = false, _ operation: () async throws -> T) async rethrows -> T {
        await acquire(keepsArea: keepsArea)
        defer { release() }
        return try await operation()
    }

    private func acquire(keepsArea: Bool) async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { s -> Bool in
                if !s.locked {
                    s.locked = true
                    s.keepsArea = keepsArea
                    return true
                }
                s.waiters.append((continuation, keepsArea))
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    private func release() {
        let (next, callbacks) = state.withLock { s -> (CheckedContinuation<Void, Never>?, [@Sendable () -> Void]) in
            var pending: [@Sendable () -> Void] = []
            var next: CheckedContinuation<Void, Never>?
            s.addsNothing = false
            if s.waiters.isEmpty {
                s.locked = false
                pending = s.idleCallbacks + s.listCallbacks
                s.idleCallbacks.removeAll()
                s.listCallbacks.removeAll()
            } else {
                let waiter = s.waiters.removeFirst()
                s.keepsArea = waiter.keepsArea
                next = waiter.continuation
            }
            if !s.locked || s.keepsArea {
                pending += s.areaCallbacks
                s.areaCallbacks.removeAll()
            }
            return (next, pending)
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

    /// What of this device's data waits to go into the open iCloud data area (`ICloudMoveRecord`), kept in memory for the
    /// status, which is asked for on the main thread.
    private struct WaitingMove {
        var areaIdentity: String
        var count: Int
        /// What its iCloud side has to be downloaded for, and what of it was downloaded already when it was tried last.
        var waiting: [String]
        var tried: Set<String> = []
        /// After a move that failed, because `erase.json` cannot be read for example: how long the next one waits, and which it is.
        var pause: TimeInterval = 0
        var nextTry: UUID?
    }

    private let waitingMove = OSAllocatedUnfairLock<WaitingMove?>(initialState: nil)

    /// The first and the longest pause after a move that failed. Shorter in tests.
    nonisolated(unsafe) static var movePauses: ClosedRange<TimeInterval> = 2 ... 60

    /// Conversations opened, made or written to during a switch wait here for the data area that follows.
    private let chatsLock = NSLock()
    private var holdsChats = false
    private var waitingChats: [() -> Void] = []

    private let turnsSyncOff = OSAllocatedUnfairLock(initialState: false)

    private init() {}

    /// What the iCloud Sync switch shows. While sync is turned off, the stored choice stays on until everything is copied.
    var showsSyncOn: Bool { SyncSettings.isSyncEnabled && !turnsSyncOff.withLock { $0 } }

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

    /// The same for the conversation list, which stays in use while what is left on this device is moved into the open iCloud
    /// data area: that changes its files like another device does.
    var isReplacingArea: Bool {
        gate.isReplacingArea
    }

    func whenAreaReplaced(_ work: @escaping @MainActor @Sendable () -> Void) {
        gate.whenNotReplacingArea {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    }

    /// Whether conversations may still come into an empty list. Not while "Erase All Data" goes on in the background.
    var mayFillList: Bool {
        gate.mayFillList
    }

    func whenListIsFilled(_ work: @escaping @MainActor @Sendable () -> Void) {
        gate.whenListIsFilled {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    }

    /// In `runSerializedOperation`: the rest of it goes on while the data area is in use. Nothing else that is serialized
    /// starts before it ends.
    func leaveAreaInUse() {
        gate.leaveArea()
    }

    /// Whether the open conversations are being closed, and their files moved or left: what is written to one now may be lost
    /// (`whenChatsGoOn`). Not at every return to the app, when the account is only looked at.
    var isHoldingChats: Bool { chatsLock.withLock { holdsChats } }

    /// Runs `work` once the data area that follows is in use with its list, in the order asked for; at once when no switch
    /// runs. On the main thread.
    func whenChatsGoOn(_ work: @escaping () -> Void) {
        assert(Thread.isMainThread)
        let waits = chatsLock.withLock { () -> Bool in
            if holdsChats { waitingChats.append(work) }
            return holdsChats
        }
        if !waits { work() }
    }

    @MainActor
    func chatsGoOn() async {
        await withCheckedContinuation { continuation in whenChatsGoOn { continuation.resume() } }
    }

    @MainActor
    private func letChatsGoOn() {
        let waiting = chatsLock.withLock { () -> [() -> Void] in
            holdsChats = false
            defer { waitingChats = [] }
            return waitingChats
        }
        for work in waiting { work() }
    }

    /// Whether a switch, an erase or the like waits for the one that runs.
    var hasWaiting: Bool { gate.hasWaiting }

    /// Runs `operation` mutually exclusively with all sync toggles, live account switches, and maintenance actions.
    /// `keepsArea`: with the data area in use.
    func runSerializedOperation<T: Sendable>(keepsArea: Bool = false, _ operation: @Sendable () async throws -> T) async rethrows -> T {
        try await gate.withLock(keepsArea: keepsArea) {
            try await operation()
        }
    }

    /// Persists the iCloud Sync preference and switches the active 6.0 data area off-main (with two-way merge when
    /// turning ON, or non-destructive iCloud -> Local copy when turning OFF).
    @discardableResult
    func setSyncEnabled(_ enabled: Bool) async throws -> DataAreaSwitchOutcome {
        SyncLog.info("switch requested \(enabled ? "on" : "off")")
        return try await gate.withLock {
            await DataAreaSyncStatusMonitor.shared.setSwitching(true)
            do {
                let outcome: DataAreaSwitchOutcome = if enabled {
                    try await enableSyncLocked()
                } else {
                    try await disableSyncLocked()
                }
                SyncLog.info("switch \(enabled ? "on" : "off"): \(outcome.logText)")
                await MainActor.run {
                    DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
                }
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                continueMoveAfterDownloads()
                return outcome
            } catch {
                SyncLog.error("switch \(enabled ? "on" : "off") failed: \(error.logCode)")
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
            await DataAreaMigrationCoordinator.shared.accountMayHaveChanged()
            let directories: LocalDirectories
            let environment: DataAreaEnvironment
            do {
                (directories, environment) = try await DataAreaQueue.shared.perform {
                    (try FDConvDataArea.directoriesProvider(), FDConvDataArea.currentEnvironment())
                }
            } catch {
                Logger.app.errorFile("[DataAreaSwitch] cannot inspect environment after account change: \(error.logCode)")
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
                        Logger.app.errorFile("[DataAreaSwitch] cannot update refreshed identity token: \(error.logCode)")
                    }
                }
                await continueMoveLocked()
                // An erase stops while the account is away.
                DataEraser.shared.goOnAfterOpening()
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                return
            }

            Logger.app.infoFile("[DataAreaSwitch] live account change detected: \(current.state.identity) -> \(chosen.identity)")
            await DataAreaSyncStatusMonitor.shared.setSwitching(true)

            let previousSelection: Conversation.ID?
            do {
                // The iCloud of an account that is gone cannot stay in use.
                previousSelection = try await stopBeforeSwitch(evenIfNotStored: current.area.kind == .iCloud)
            } catch {
                Logger.app.errorFile("[DataAreaSwitch] cannot store what was said last, staying on this device: \(error.logCode)")
                await goOn(in: current.area)
                await MainActor.run {
                    DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
                }
                _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                return
            }
            if current.area.kind == .iCloud {
                DataAreaStorageQuotaTracker.shared.clear(forAreaRoot: current.area.rootURL)
            }

            // If the user already had sync ON on Local (because they were previously signed out or iCloud Drive was off)
            // and just signed in / turned iCloud Drive ON, merge their local data into iCloud so nothing is stranded.
            if current.area.kind == .local, chosen.kind == .iCloud, environment.syncEnabled {
                do {
                    _ = try await beginMove(environment: environment, directories: directories)
                } catch {
                    // With iCloud open, nothing would say any more that the data on this device still has to go there.
                    Logger.app.errorFile("[DataAreaSwitch] cannot record what has to be moved into iCloud, staying on this device: \(error.logCode)")
                    await activateArea(current.area, preferredSelection: previousSelection)
                    await MainActor.run {
                        DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
                    }
                    _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
                    return
                }
                do {
                    _ = try await mergeLocalIntoICloudOffMain(
                        directories: directories,
                        environment: environment,
                    )
                } catch {
                    Logger.app.errorFile("[DataAreaSwitch] cannot merge local data on iCloud sign-in: \(error.logCode)")
                }
            }

            do {
                let next = try await DataAreaQueue.shared.perform {
                    try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
                }
                await activateArea(next.area, preferredSelection: previousSelection)
                // An account that was in use before, with something still waiting for it.
                await continueMoveLocked(onlyWithDownloads: true)
            } catch {
                Logger.app.errorFile("[DataAreaSwitch] cannot reopen data area after account change: \(error.logCode)")
                // Reactivate the previous area so reconciler and small-file watchers recover instead of staying stopped
                // (Ato 5807 Medium 3).
                await activateArea(current.area, preferredSelection: previousSelection)
            }

            await MainActor.run {
                DataAreaSyncStatusMonitor.shared.setSwitching(false, triggerRefresh: false)
            }
            _ = await DataAreaSyncStatusMonitor.shared.refreshNow()
            continueMoveAfterDownloads()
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
            await continueMoveLocked()
            return .alreadyActive(area: active)
        }

        let previousSelection: Conversation.ID?
        do {
            previousSelection = try await stopBeforeSwitch()
        } catch {
            SyncSettings.setSyncEnabled(previousSyncEnabled)
            await goOn(in: previousArea)
            throw error
        }

        var undoMove: (@Sendable () throws -> Void)?
        do {
            // When the app is closed before this, the next launch opens iCloud and records it (`DataAreaSetup`).
            undoMove = try await beginMove(environment: environment, directories: directories)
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
            // The data on this device is in use again.
            if let undoMove {
                do {
                    try await DataAreaQueue.shared.perform(undoMove)
                } catch {
                    Logger.app.errorFile("[DataAreaSwitch] cannot take back what had to be moved into iCloud: \(error.logCode)")
                }
            }
            if let previousArea {
                await activateArea(previousArea, preferredSelection: previousSelection)
            } else {
                await letChatsGoOn()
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
        turnsSyncOff.withLock { $0 = true }
        defer { turnsSyncOff.withLock { $0 = false } }
        BackgroundSyncCoordinator.shared.handleSyncStateChanged(isEnabled: false, areaKind: .local)

        let currentArea = FDConvDataArea.activeArea ?? SmallFilesCoordinator.shared.activeArea
        guard let iCloudArea = currentArea, iCloudArea.kind == .iCloud else {
            if currentArea != nil {
                // Everything on this device is in use here, whoever's iCloud it was to go into. What an account goes on waiting for
                // would be missing once sync is on with another one.
                try await DataAreaQueue.shared.perform { try ICloudMoveStore.restore(nil, at: ICloudMoveStore.fileURL(in: directories.local)) }
            }
            SyncSettings.setSyncEnabled(false)
            return .alreadyActive(area: currentArea)
        }
        let iCloudToken = FDConvDataArea.activeResult?.state.ubiquityIdentityToken

        // What was changed in Files belongs into the data that is copied now. What still waits for a download is kept for
        // when sync is on again.
        await FilesRequestRunner.shared.run(whileSwitching: true, waitingAtMost: 10)
        let files = ConversationManager.shared.files
        // What was deleted in Files right after the start is only known to be gone once iCloud has listed its packages.
        if let reconciler = files.activeReconciler, !reconciler.hasListed,
           await (try? DataAreaQueue.shared.perform({ DataAreaMigrationCoordinator.shared.mayHaveDeletedSinceMoved(in: iCloudArea) })) == true
        {
            await reconciler.waitForListing(timeout: 10)
        }
        let hasListed = files.activeReconciler?.hasListed == true
        // What that listing changed is on its way to the main thread.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        let notDownloaded = files.shortIdsNotDownloaded, index = files.activeIndex
        // Before iCloud has listed its packages, nothing that is not here counts as deleted.
        let deleted = !hasListed ? [:] : await (try? DataAreaQueue.shared.perform {
            DataAreaMigrationCoordinator.shared.conversationsDeletedSinceMoved(in: iCloudArea, notDownloaded: notDownloaded, index: index)
        }) ?? [:]
        let previousSelection: Conversation.ID?
        do {
            previousSelection = try await stopBeforeSwitch()
        } catch {
            await goOn(in: iCloudArea)
            throw error
        }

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
                // It must not take what is copied now for what it has to erase.
                guard try self.eraseLeftOnQueue(in: localArea, directories: directories).isEmpty else { throw DataMaintenanceError.notErasedYet }
                // Without it, nothing would tell a halfway copy from what was made on this device, and sync stays on.
                try ICloudMoveStore.beginCopy(of: iCloudArea, to: localArea, token: iCloudToken, at: ICloudMoveStore.fileURL(in: directories.local))
                // Before anything can be deleted from the copy.
                try SharedSecretRecord.addItems(of: iCloudArea, to: directories.local)
                return try DataAreaMerger.copyICloudToLocal(icloud: iCloudArea, local: localArea)
            }

            DataAreaStorageQuotaTracker.shared.clear(forAreaRoot: iCloudArea.rootURL)

            // In this order: the app can be closed after each step. Until the choice is stored the next launch opens iCloud, and from
            // then on this device's data, which has to be complete and without what was deleted.
            _ = try? await DataAreaQueue.shared.perform { DataAreaMigrationCoordinator.shared.leaveOut(deleted, whenLeaving: iCloudArea) }
            SyncSettings.setSyncEnabled(false)
            let next = try await DataAreaQueue.shared.perform {
                try FDConvDataArea.reopen(environment: environment, directories: directories, post: true)
            }
            await activateArea(next.area, preferredSelection: previousSelection)
            return .switched(area: next.area, report: report)
        } catch {
            SyncSettings.setSyncEnabled(previousSyncEnabled)
            await activateArea(iCloudArea, preferredSelection: previousSelection)
            // The copy would stay until the next launch, and be shown with what is deleted in iCloud until sync is turned off again.
            if let opened = FDConvDataArea.activeResult {
                _ = try? await DataAreaQueue.shared.perform { self.loadWaitingMove(for: opened, directories: directories) }
                await continueMoveLocked()
            }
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
            // While a reset that was closed waits for an answer, it only waits (`beginMove`), as in `continueMoveLocked`.
            guard icloudArea.kind == .iCloud, !ICloudResetRun.holdsWhatIsHere else {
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
            let token = environment.ubiquityIdentityToken
            return try self.moveOnQueue(from: localArea, to: icloudArea, token: token, directories: directories, secretStore: secretStore) {
                DataAreaAccountIdentity.tokensEqual(token, FDConvDataArea.accountToken)
            }
        }
    }

    // MARK: What Still Has To Go Into iCloud

    /// How many items on this device wait to go into `area`.
    func waitingMoveCount(for area: any DataArea) -> Int {
        waitingMove.withLock { $0?.areaIdentity == area.identity ? $0?.count ?? 0 : 0 }
    }

    /// For the data area just opened, off the main thread.
    func loadWaitingMove(for opened: DataAreaSetup.Result, directories: LocalDirectories) {
        guard opened.area.kind == .iCloud else { return noteWaitingMove(nil, for: opened.area) }
        do {
            let record = try ICloudMoveStore.read(from: ICloudMoveStore.fileURL(in: directories.local))
            let account = record?.account(of: opened.area.identity, token: opened.state.ubiquityIdentityToken)
            // Tried a moment ago by a switch: that knows what is waiting for a download.
            if account != nil, waitingMoveCount(for: opened.area) > 0 { return }
            noteWaitingMove(account, for: opened.area)
        } catch {
            Logger.app.errorFile("[DataAreaSwitch] cannot read what has to be moved into iCloud: \(error.logCode)")
            waitingMove.withLock { $0 = WaitingMove(areaIdentity: opened.area.identity, count: 1, waiting: []) }
            tryAgainLater(in: opened.area)
        }
    }

    /// Goes on with what waits for the open iCloud data area, without holding up the launch.
    func continueMoveAfterLaunch() {
        guard let area = FDConvDataArea.activeArea, waitingMoveCount(for: area) > 0 else { return }
        Task.detached(priority: .utility) { [self] in
            await gate.withLock(keepsArea: true) { await continueMoveLocked() }
        }
    }

    /// The lists changed: a download that something waits for may have arrived. Looks at the files of what is waiting only,
    /// off the main thread, and only while something is.
    func continueMoveAfterDownloads() {
        guard waitingMove.withLock({ $0?.waiting.isEmpty == false }) else { return }
        Task.detached(priority: .utility) { [self] in
            guard hasNewDownloads() else { return }
            await gate.withLock(keepsArea: true) { await continueMoveLocked(onlyWithDownloads: true) }
        }
    }

    /// The app is in front again: a move that failed waits no longer.
    func continueFailedMove() {
        guard waitingMove.withLock({ $0?.nextTry != nil }) else { return }
        Task.detached(priority: .utility) { [self] in
            await gate.withLock(keepsArea: true) { await continueMoveLocked() }
        }
    }

    /// After a move that failed. What is downloaded by now does not start another one before the pause is over.
    private func tryAgainLater(in area: any DataArea) {
        guard let waiting = waitingMove.withLock({ $0?.areaIdentity == area.identity ? $0?.waiting : nil }) else { return }
        let downloaded = ICloudMoveStore.downloaded(waiting, in: area), id = UUID()
        let pause = waitingMove.withLock { move -> TimeInterval in
            let pause = min(max((move?.pause ?? 0) * 2, Self.movePauses.lowerBound), Self.movePauses.upperBound)
            move?.tried = downloaded
            move?.pause = pause
            move?.nextTry = id
            return pause
        }
        Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(for: .seconds(pause))
            // Another one may have been made since.
            guard waitingMove.withLock({ $0?.nextTry == id }) else { return }
            await gate.withLock(keepsArea: true) { await continueMoveLocked() }
        }
    }

    private func hasNewDownloads() -> Bool {
        guard let area = FDConvDataArea.activeArea, let move = waitingMove.withLock({ $0 }), move.areaIdentity == area.identity else { return false }
        return !ICloudMoveStore.downloaded(move.waiting, in: area).subtracting(move.tried).isEmpty
    }

    /// Moves what is left, with the iCloud data area in use: like a change from another device, every file is written in a
    /// coordinated write, and what is there already is merged. Never into another account's iCloud.
    private func continueMoveLocked(onlyWithDownloads: Bool = false) async {
        guard SyncSettings.isSyncEnabled, let opened = FDConvDataArea.activeResult, opened.area.kind == .iCloud,
              !opened.area.access.isReadOnly, waitingMoveCount(for: opened.area) > 0, !ICloudResetRun.holdsWhatIsHere
        else { return }
        let area = opened.area
        let secretStore = ModelManager.shared.secretStore
        do {
            let report = try await DataAreaQueue.shared.perform { () -> DataAreaMergeReport? in
                guard !onlyWithDownloads || self.hasNewDownloads(), FDConvDataArea.isStillCurrent(area) else { return nil }
                let directories = try FDConvDataArea.directoriesProvider()
                return try self.withLocalArea(in: directories) { local in
                    try self.moveOnQueue(
                        from: local, to: area, token: opened.state.ubiquityIdentityToken, directories: directories, secretStore: secretStore,
                    ) {
                        FDConvDataArea.isStillCurrent(area)
                    }
                }
            }
            guard let report else { return }
            Logger.app.infoFile(
                "[DataAreaSwitch] went on moving into iCloud: \(report.waitingForDownload.count) waiting, \(report.failedItems.count) failed",
            )
            if let reconciler = ConversationManager.shared.files.activeReconciler, reconciler.area === area {
                // Not as a listing: iCloud may still have to tell of chats that are not on this device.
                await Task.detached(priority: .utility) { reconciler.reconcileDisk() }.value
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            }
            await SmallFilesCoordinator.shared.reloadNow()
        } catch {
            Logger.app.errorFile("[DataAreaSwitch] cannot go on moving into iCloud: \(error.logCode)")
            tryAgainLater(in: area)
        }
        await MainActor.run { DataAreaSyncStatusMonitor.shared.refreshCountsOnly() }
    }

    /// Returns what puts the record back as it was.
    private func beginMove(environment: DataAreaEnvironment, directories: LocalDirectories) async throws -> @Sendable () throws -> Void {
        let recordURL = ICloudMoveStore.fileURL(in: directories.local)
        let before = try await DataAreaQueue.shared.perform {
            let versions = FDConvDataArea.versionProviderFactory()
            return try ICloudMoveStore.begin(
                from: LocalDataArea(rootURL: directories.localData, versions: versions),
                to: DataAreaChooser.choose(environment, directories: directories, versions: versions).identity,
                token: environment.ubiquityIdentityToken, at: recordURL,
            )
        }
        return { try ICloudMoveStore.restore(before, at: recordURL) }
    }

    /// Both data areas are registered. What waits for another account stays where it is. Of what was being erased on this device
    /// nothing goes into iCloud: that ends first.
    private func moveOnQueue(
        from local: any DataArea, to icloud: any DataArea, token: Data?, directories: LocalDirectories, secretStore: SecretStore,
        isStillCurrent: () -> Bool,
    ) throws -> DataAreaMergeReport {
        let recordURL = ICloudMoveStore.fileURL(in: directories.local)
        let toErase = try eraseLeftOnQueue(in: local, directories: directories)
        let toEraseLater = try eraseWaitingLeftOnQueue(for: icloud, token: token, in: local, directories: directories)
        let record = try ICloudMoveStore.read(from: recordURL)
        let waitingBefore = waitingMove.withLock { $0?.areaIdentity == icloud.identity ? $0?.waiting ?? [] : [] }
        let downloadedBefore = ICloudMoveStore.downloaded(waitingBefore, in: icloud)
        let stillToErase = toErase.union(toEraseLater)
        var report = try DataAreaMerger.mergeLocalIntoICloud(
            local: local, icloud: icloud,
            excluding: stillToErase.union(record?.itemsOfOthers(than: icloud.identity, token: token) ?? []),
            copied: record?.account(of: icloud.identity, token: token)?.copied ?? [],
            mergesMarkers: record?.account(of: icloud.identity, token: token)?.hasMergedMarkers != true,
            isStillCurrent: isStillCurrent,
        )
        report.waitingForOtherAccount.removeAll(where: stillToErase.contains)
        if isStillCurrent() {
            SharedSecretRecord.deleteSecretsOfDeletedItems(in: icloud, localFolder: directories.local, secretStore: secretStore)
        }
        var left = record?.account(of: icloud.identity, token: token)
        do {
            left = try ICloudMoveStore.finish(report, from: local, to: icloud.identity, token: token, at: recordURL)
        } catch {
            // The chats are moved. The record names more than is left, until the next time.
            Logger.app.errorFile("[DataAreaSwitch] cannot record what is left to move into iCloud: \(error.logCode)")
        }
        noteWaitingMove(left, for: icloud, waiting: report.waitingForDownload, downloadedBefore: downloadedBefore)
        return report
    }

    /// A download that arrived during the move, after its item had its turn, is not in `downloadedBefore`: it is tried again.
    private func noteWaitingMove(
        _ account: ICloudMoveRecord.Account?, for area: any DataArea, waiting: [String]? = nil, downloadedBefore: Set<String> = [],
    ) {
        let move: WaitingMove? = account.map { account in
            WaitingMove(
                areaIdentity: area.identity, count: max(account.items.count, 1), waiting: waiting ?? account.items.sorted(),
                tried: waiting.map { ICloudMoveStore.downloaded($0, in: area).intersection(downloadedBefore) } ?? [],
            )
        }
        waitingMove.withLock { $0 = move }
    }

    private func withLocalArea<T>(in directories: LocalDirectories, _ body: (any DataArea) throws -> T) throws -> T {
        let local = LocalDataArea(rootURL: directories.localData, versions: FDConvDataArea.versionProviderFactory())
        if FileManager.default.fileExists(atPath: local.rootURL.path) { _ = DataAreaFormat.prepare(local, downloadWait: 0) }
        DataAreaRegistry.register(local)
        defer { DataAreaRegistry.unregister(local) }
        return try body(local)
    }

    /// With iCloud in use: ends an erase of the data on this device that the app was closed in, also when nothing is to be moved.
    func eraseLeftOnThisDevice() async throws {
        try await DataAreaQueue.shared.perform { [self] in
            try withDataOfThisDevice { _ = try DataEraser.shared.eraseLeftOnQueue(in: $0) }
        }
    }

    /// While iCloud is in use, or about to be opened.
    func withDataOfThisDevice(_ body: (any DataArea) throws -> Void) throws {
        let directories = try FDConvDataArea.directoriesProvider()
        try withLocalArea(in: directories) { local in try withLocalState(of: local, in: directories) { try body(local) } }
    }

    /// Returns what could not be erased yet.
    private func eraseLeftOnQueue(in local: any DataArea, directories: LocalDirectories) throws -> Set<String> {
        try withLocalState(of: local, in: directories) { try DataEraser.shared.eraseLeftOnQueue(in: local) }
    }

    /// The same for an erase of `icloud` that is still to go on: once it is moved there, an old item looks like a new one. What
    /// could not be erased goes on waiting.
    private func eraseWaitingLeftOnQueue(
        for icloud: any DataArea, token: Data?, in local: any DataArea, directories: LocalDirectories,
    ) throws -> Set<String> {
        guard let record = try withLocalState(of: icloud, in: directories, { try EraseRecordStore.record(for: icloud, token: token) }) else { return [] }
        let recordURL = ICloudMoveStore.fileURL(in: directories.local)
        let failed = try withLocalState(of: local, in: directories) {
            try ICloudMoveStore.erase(listedIn: record, of: icloud.identity, token: token, from: local, at: recordURL).failed
        }
        return Set(failed.keys)
    }

    private func withLocalState<T>(of area: any DataArea, in directories: LocalDirectories, _ body: () throws -> T) rethrows -> T {
        let isKnown = DataAreaRegistry.localFolder(for: area) != nil
        if !isKnown { DataAreaRegistry.registerLocalState(directories.local, forConversationsRoot: area.conversationsURL) }
        defer { if !isKnown { DataAreaRegistry.unregisterLocalState(forConversationsRoot: area.conversationsURL) } }
        return try body()
    }

    /// The data on this device is in use again, or iCloud was emptied.
    func forgetMove(to identity: String, token: Data?, directories: LocalDirectories) async {
        waitingMove.withLock { $0 = nil }
        do {
            try await DataAreaQueue.shared.perform {
                try ICloudMoveStore.forget(identity, token: token, at: ICloudMoveStore.fileURL(in: directories.local))
            }
        } catch {
            Logger.app.errorFile("[DataAreaSwitch] cannot remove what had to be moved into iCloud: \(error.logCode)")
        }
    }

    /// What waits on this device to go into the iCloud of `area`. On `DataAreaQueue`.
    func waitingItemsOnQueue(for area: any DataArea) throws -> (conversations: [EraseRecord.Conversation], smallFiles: [String]) {
        guard area.kind == .iCloud else { return ([], []) }
        let directories = try FDConvDataArea.directoriesProvider()
        let token = FDConvDataArea.activeResult?.state.ubiquityIdentityToken
        return try withLocalArea(in: directories) {
            try ICloudMoveStore.waiting(for: area.identity, token: token, in: $0, at: ICloudMoveStore.fileURL(in: directories.local))
        }
    }

    /// For `DataMaintenance.eraseAllData()`, on `DataAreaQueue`: what waits to go into the erased iCloud would come back there.
    /// When the data on this device was erased, what is there by now goes on waiting for its account.
    func eraseWaitingMoveOnQueue(for area: any DataArea, didErase: () -> Void = {}) throws {
        let directories = try FDConvDataArea.directoriesProvider()
        let recordURL = ICloudMoveStore.fileURL(in: directories.local)
        if area.kind == .iCloud {
            let token = FDConvDataArea.activeResult?.state.ubiquityIdentityToken
            try withLocalArea(in: directories) { try ICloudMoveStore.erase(area.identity, token: token, from: $0, at: recordURL, didErase: didErase) }
        } else {
            try ICloudMoveStore.forgetErased(in: area, at: recordURL)
        }
        waitingMove.withLock { $0 = nil }
    }

    /// When the erase of `record` goes on in `area`, on `DataAreaQueue`: of what waits to go into its iCloud, only what is in
    /// `record` and was not written since. Returns which of its models, servers and templates were, as lowercased names.
    func eraseWaitingMoveOnQueue(for area: any DataArea, listedIn record: EraseRecord, didErase: () -> Void) throws -> Set<String> {
        guard area.kind == .iCloud else { return [] }
        let directories = try FDConvDataArea.directoriesProvider()
        let token = FDConvDataArea.activeResult?.state.ubiquityIdentityToken
        let (failed, newer) = try withLocalArea(in: directories) { local in
            try withLocalState(of: local, in: directories) {
                try ICloudMoveStore.erase(
                    listedIn: record, of: area.identity, token: token, from: local, at: ICloudMoveStore.fileURL(in: directories.local),
                    didErase: didErase,
                )
            }
        }
        if let error = failed.values.first { throw error }
        return newer
    }

    /// Cancels active streaming replies, clears active chat selection so empty transitions never spuriously auto-create
    /// conversations, closes/invalidates all cached sessions, stops reconciler & small-file watchers, and drains every
    /// data-area queue off-main so no stale presenter or write can race a transition.
    @discardableResult
    func stopActiveSessionsAndWatchers() async -> Conversation.ID? {
        await DataAreaMigrationCoordinator.shared.stopAndWait()
        _ = await ConversationManager.shared.endAllRepliesBeforeErase()
        return await closeSessionsAndWatchers()
    }

    /// The same before a switch, once everything shown in the open conversations is in their files. Throws when a file does
    /// not take it, with nothing closed (`goOn(in:)`), unless `evenIfNotStored`.
    private func stopBeforeSwitch(evenIfNotStored: Bool = false) async throws -> Conversation.ID? {
        await DataAreaMigrationCoordinator.shared.stopAndWait()
        await holdChatsAndEndReplies()
        do {
            try await storeOpenConversations()
        } catch where evenIfNotStored {
            Logger.app.errorFile("[DataAreaSwitch] cannot store what was said last: \(error.logCode)")
        }
        return await closeSessionsAndWatchers(keepingDrafts: true)
    }

    @MainActor
    private func holdChatsAndEndReplies() async {
        chatsLock.withLock { holdsChats = true }
        ConversationManager.shared.dataAreaSwitchBegins()
        _ = await ConversationManager.shared.endAllRepliesBeforeErase()
    }

    /// Each of them, also after one that failed.
    @MainActor
    private func storeOpenConversations() async throws {
        var failure: Error?
        for session in ConversationSessionManager.shared.cachedSessions {
            do { try await session.engine?.storeBeforeClosing() } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// The switch did not begin: `area` stays in use.
    private func goOn(in area: (any DataArea)?) async {
        if let area { DataAreaMigrationCoordinator.shared.handleActiveAreaChanged(to: area) }
        await letChatsGoOn()
    }

    private func closeSessionsAndWatchers(keepingDrafts: Bool = false) async -> Conversation.ID? {
        let previousSelection = await MainActor.run { () -> Conversation.ID? in
            let current = ChatSelection.shared.latestSelection.identifier
            ChatSelection.shared.select(.none)
            ConversationSessionManager.shared.closeAndInvalidateAllSessions(keepingDrafts: keepingDrafts)
            // From here on the list stays as it is.
            ConversationManager.shared.showWaitingChanges()
            return current
        }
        await ConversationManager.shared.files.resetAndStopReconciler(holdingList: true)
        await SmallFilesCoordinator.shared.deactivate()
        await DataAreaQueue.drainAllQueues()
        return previousSelection
    }

    func activateArea(_ area: any DataArea, preferredSelection: Conversation.ID? = nil) async {
        await MainActor.run {
            // A chat opened while iCloud data is deleted still has its file in the data area that is left: moved away, or
            // written to unseen. During a switch it waits.
            ConversationSessionManager.shared.closeAndInvalidateAllSessions(keepingDrafts: true)
        }
        await ConversationManager.switchDataArea(to: area)
        await SmallFilesCoordinator.shared.activate(area: area)
        DataAreaMigrationCoordinator.shared.handleActiveAreaChanged(to: area)
        BackgroundSyncCoordinator.shared.handleSyncStateChanged(
            isEnabled: SyncSettings.isSyncEnabled,
            areaKind: area.kind,
        )
        await MainActor.run {
            ConversationManager.shared.scanAll()
            letChatsGoOn()
            if let preferredSelection, ConversationManager.shared.conversationExists(preferredSelection) {
                ChatSelection.shared.select(preferredSelection)
            } else if let selected = ChatSelection.shared.latestSelection.identifier,
                      ConversationManager.shared.conversationExists(selected)
            {
                ChatSelection.shared.select(selected)
            } else if let first = ConversationManager.shared.usableConversations.first?.id {
                ChatSelection.shared.select(first)
            } else {
                ChatSelection.shared.select(.none)
            }
        }
    }
}
