#if os(iOS) && !targetEnvironment(macCatalyst)
    import BackgroundTasks
#endif
import Foundation
import os
import Storage
import UIKit

/// Stable identifiers and Info.plist constants for iOS / iPadOS background sync.
enum BackgroundSyncIdentifiers {
    static let appRefresh = "wiki.qaq.flow.sync.refresh"
    static let processing = "wiki.qaq.flow.sync.processing"
    static let wrapUpTaskName = "wiki.qaq.flow.sync.wrapup"
    static let allPermittedIdentifiers = [appRefresh, processing]
    static let requiredBackgroundModes = ["fetch", "processing"]
}

enum BackgroundSyncTaskKind: String, Equatable, Hashable, Sendable {
    case refresh
    case processing

    var identifier: String {
        switch self {
        case .refresh: BackgroundSyncIdentifiers.appRefresh
        case .processing: BackgroundSyncIdentifiers.processing
        }
    }
}

/// Platform-neutral description of a scheduled `BGTaskRequest` so scheduling logic compiles on both iOS and
/// Mac Catalyst and can be asserted deterministically in unit tests.
struct BackgroundSyncScheduleRequest: Equatable, Sendable {
    let kind: BackgroundSyncTaskKind
    let identifier: String
    let earliestBeginDate: Date?
    let requiresNetworkConnectivity: Bool
    let requiresExternalPower: Bool
}

/// Abstracts `BGTask` for deterministic unit testing and strict single-shot completion.
protocol BackgroundSyncTaskHandle: AnyObject, Sendable {
    var identifier: String { get }
    var kind: BackgroundSyncTaskKind { get }
    var expirationHandler: (@Sendable () -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

/// Abstracts `BGTaskScheduler` so registration, submission, and cancellation are testable and Catalyst-safe.
protocol BackgroundSyncTaskScheduling: AnyObject, Sendable {
    @discardableResult
    func register(
        identifier: String,
        kind: BackgroundSyncTaskKind,
        launchHandler: @escaping @Sendable (any BackgroundSyncTaskHandle) -> Void,
    ) -> Bool
    func submit(_ request: BackgroundSyncScheduleRequest) throws
    func cancel(identifier: String)
    func cancelAll()
}

/// Abstracts `UIApplication.beginBackgroundTask` / `endBackgroundTask` for deterministic unit testing.
protocol ShortBackgroundTaskManaging: AnyObject, Sendable {
    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    func endTask(_ identifier: UIBackgroundTaskIdentifier)
}

/// Snapshot of in-flight local/sync work that justifies requesting a short background wrap-up task when entering
/// the background. When all fields are false the app is idle and must not hold a background task.
struct BackgroundSyncPendingWork: Equatable, Sendable {
    var hasPendingLocalWrites = false
    var hasPendingIndexWork = false
    var hasPendingDownloadRequests = false
    var hasActiveAreaTransition = false

    var hasAny: Bool {
        hasPendingLocalWrites || hasPendingIndexWork || hasPendingDownloadRequests || hasActiveAreaTransition
    }

    var summary: String {
        var parts: [String] = []
        if hasPendingLocalWrites { parts.append("local-writes") }
        if hasPendingIndexWork { parts.append("index") }
        if hasPendingDownloadRequests { parts.append("download-requests") }
        if hasActiveAreaTransition { parts.append("area-transition") }
        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }
}

/// Result of one bounded background sync pass (refresh or processing).
struct BackgroundSyncPassResult: Equatable, Sendable {
    var skippedAreaUnavailable = false
    var skippedAreaIsLocal = false
    var skippedNeedsFullRebuild = false
    var cancelled = false
    var parsedCount = 0
    var skippedUnchangedCount = 0
    var downloadRequestsIssued = 0
    var markerDownloadRequestsIssued = 0
    var smallFileDownloadRequestsIssued = 0
    var legacyPullOutcome: BackgroundLegacyPullOutcome = .notNeeded
    var hasMoreWork = false
}

/// Performs the actual wrap-up, refresh, and processing sync passes behind an injectable protocol for unit tests.
protocol BackgroundSyncPerforming: AnyObject, Sendable {
    func performWrapUp(
        pending: BackgroundSyncPendingWork,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async
    func performRefreshPass(
        configuration: BackgroundSyncCoordinator.Configuration,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async -> BackgroundSyncPassResult
    func performProcessingPass(
        configuration: BackgroundSyncCoordinator.Configuration,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async -> BackgroundSyncPassResult
}

// MARK: - Live System Adapters

#if os(iOS) && !targetEnvironment(macCatalyst)
    private final class SystemBGTaskHandle: BackgroundSyncTaskHandle, @unchecked Sendable {
        let identifier: String
        let kind: BackgroundSyncTaskKind
        private let task: BGTask

        init(task: BGTask, kind: BackgroundSyncTaskKind) {
            self.task = task
            identifier = task.identifier
            self.kind = kind
        }

        var expirationHandler: (@Sendable () -> Void)? {
            get { task.expirationHandler }
            set { task.expirationHandler = newValue }
        }

        func setTaskCompleted(success: Bool) {
            task.setTaskCompleted(success: success)
        }
    }

    final class SystemBackgroundTaskScheduler: BackgroundSyncTaskScheduling, @unchecked Sendable {
        private let queue = DispatchQueue(label: "wiki.qaq.flow.sync.bgtask", qos: .utility)

        @discardableResult
        func register(
            identifier: String,
            kind: BackgroundSyncTaskKind,
            launchHandler: @escaping @Sendable (any BackgroundSyncTaskHandle) -> Void,
        ) -> Bool {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: queue) { task in
                launchHandler(SystemBGTaskHandle(task: task, kind: kind))
            }
        }

        func submit(_ request: BackgroundSyncScheduleRequest) throws {
            let bgRequest: BGTaskRequest
            switch request.kind {
            case .refresh:
                let refresh = BGAppRefreshTaskRequest(identifier: request.identifier)
                refresh.earliestBeginDate = request.earliestBeginDate
                bgRequest = refresh
            case .processing:
                let processing = BGProcessingTaskRequest(identifier: request.identifier)
                processing.earliestBeginDate = request.earliestBeginDate
                processing.requiresNetworkConnectivity = request.requiresNetworkConnectivity
                processing.requiresExternalPower = request.requiresExternalPower
                bgRequest = processing
            }
            try BGTaskScheduler.shared.submit(bgRequest)
        }

        func cancel(identifier: String) {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }

        func cancelAll() {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundSyncIdentifiers.appRefresh)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundSyncIdentifiers.processing)
        }
    }
#else
    final class NoopBackgroundTaskScheduler: BackgroundSyncTaskScheduling, @unchecked Sendable {
        @discardableResult
        func register(
            identifier _: String,
            kind _: BackgroundSyncTaskKind,
            launchHandler _: @escaping @Sendable (any BackgroundSyncTaskHandle) -> Void,
        ) -> Bool { false }
        func submit(_: BackgroundSyncScheduleRequest) throws {}
        func cancel(identifier _: String) {}
        func cancelAll() {}
    }
#endif

final class UIApplicationShortBackgroundTaskManager: ShortBackgroundTaskManaging, @unchecked Sendable {
    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
            }
        }
        return DispatchQueue.main.sync {
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
        }
    }

    func endTask(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(identifier)
            }
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(identifier)
            }
        }
    }
}

/// Live FlowDown 6.0 background sync performer:
/// - Wrap-up drains active area transitions, queued local writes (`DataAreaQueue`), pending index updates
///   (`ConversationIndexReconciler`), and newly queued download requests (`ConversationDownloadRequester`).
/// - Refresh runs a short, bounded incremental reconciliation + one-shot download requests for newly discovered
///   undownloaded conversations and small files (never triggering a full index rebuild or polling loop).
/// - Processing runs a slightly larger bounded incremental pass + small-file requests + advances an unfinished
///   read-only legacy 5.x CloudKit catch-up pull if still pending.
final class LiveBackgroundSyncPerformer: BackgroundSyncPerforming, @unchecked Sendable {
    /// Called with the seconds it may take.
    private let carryOutChangesFromFiles: @Sendable (TimeInterval) async -> Void

    init(carryOutChangesFromFiles: @escaping @Sendable (TimeInterval) async -> Void = { await FilesRequestRunner.shared.run(waitingAtMost: $0) }) {
        self.carryOutChangesFromFiles = carryOutChangesFromFiles
    }

    func performWrapUp(
        pending: BackgroundSyncPendingWork,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async {
        if pending.hasActiveAreaTransition, !isCancelled(), !Task.isCancelled {
            let continuationLock = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            let completed = OSAllocatedUnfairLock<Bool>(initialState: false)
            let resumeOnce: @Sendable () -> Void = {
                let cont = completed.withLock { done -> CheckedContinuation<Void, Never>? in
                    guard !done else { return nil }
                    done = true
                    return continuationLock.withLock { c in
                        defer { c = nil }
                        return c
                    }
                }
                cont?.resume()
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let alreadyDone = completed.withLock { done -> Bool in
                        if done { return true }
                        continuationLock.withLock { $0 = continuation }
                        return false
                    }
                    if alreadyDone {
                        continuation.resume()
                        return
                    }
                    DataAreaSwitchCoordinator.shared.whenTransitionFinished {
                        resumeOnce()
                    }
                }
            } onCancel: {
                resumeOnce()
            }
        }
        guard !isCancelled(), !Task.isCancelled else { return }

        await DataAreaQueue.drainAllQueues()
        guard !isCancelled(), !Task.isCancelled else { return }

        if let reconciler = ConversationManager.shared.files.activeReconciler {
            await reconciler.drain()
        }
        guard !isCancelled(), !Task.isCancelled else { return }

        if let area = FDConvDataArea.activeArea ?? SmallFilesCoordinator.shared.activeArea,
           let requester = ConversationDownloadRequester.existing(for: area)
        {
            await requester.waitUntilIdleAsync()
        }
    }

    func performRefreshPass(
        configuration: BackgroundSyncCoordinator.Configuration,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async -> BackgroundSyncPassResult {
        await runIncrementalPass(
            maxPackagesToParse: configuration.refreshMaxPackagesToParse,
            maxDownloadRequests: configuration.refreshMaxDownloadRequests,
            maxMarkerDownloadRequests: configuration.refreshMaxMarkerDownloadRequests,
            maxSmallFileDownloadRequests: configuration.refreshMaxSmallFileDownloadRequests,
            advanceLegacyPullTimeout: nil,
            timeLimit: configuration.refreshTimeout,
            isCancelled: isCancelled,
        )
    }

    func performProcessingPass(
        configuration: BackgroundSyncCoordinator.Configuration,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async -> BackgroundSyncPassResult {
        await runIncrementalPass(
            maxPackagesToParse: configuration.processingMaxPackagesToParse,
            maxDownloadRequests: configuration.processingMaxDownloadRequests,
            maxMarkerDownloadRequests: configuration.processingMaxMarkerDownloadRequests,
            maxSmallFileDownloadRequests: configuration.processingMaxSmallFileDownloadRequests,
            advanceLegacyPullTimeout: configuration.processingLegacyPullTimeout,
            timeLimit: configuration.processingTimeout,
            isCancelled: isCancelled,
        )
    }

    private func runIncrementalPass(
        maxPackagesToParse: Int,
        maxDownloadRequests: Int,
        maxMarkerDownloadRequests: Int,
        maxSmallFileDownloadRequests: Int,
        advanceLegacyPullTimeout: TimeInterval?,
        timeLimit: TimeInterval,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async -> BackgroundSyncPassResult {
        guard !isCancelled(), !Task.isCancelled else {
            return BackgroundSyncPassResult(cancelled: true, hasMoreWork: true)
        }
        let started = ContinuousClock.now

        let resolvedArea: (any DataArea)? = await resolveActiveArea(isCancelled: isCancelled)
        guard !isCancelled(), !Task.isCancelled else {
            return BackgroundSyncPassResult(cancelled: true, hasMoreWork: true)
        }
        guard let area = resolvedArea else {
            return BackgroundSyncPassResult(skippedAreaUnavailable: true)
        }
        guard area.kind == .iCloud else {
            return BackgroundSyncPassResult(skippedAreaIsLocal: true)
        }

        var output = BackgroundSyncPassResult()

        // 1. Bounded incremental conversation index update + one-shot download requests (never a full rebuild).
        let indexOutcome = await runBoundedIndexPass(
            for: area,
            maxPackagesToParse: maxPackagesToParse,
            maxDownloadRequests: maxDownloadRequests,
            maxMarkerDownloadRequests: maxMarkerDownloadRequests,
            isCancelled: isCancelled,
        )
        output.skippedNeedsFullRebuild = indexOutcome.skippedNeedsFullRebuild
        output.parsedCount = indexOutcome.parsedCount
        output.skippedUnchangedCount = indexOutcome.skippedUnchangedCount
        output.downloadRequestsIssued = indexOutcome.downloadRequestsIssued
        output.markerDownloadRequestsIssued = indexOutcome.markerDownloadRequestsIssued
        if indexOutcome.cancelled || isCancelled() || Task.isCancelled {
            output.cancelled = true
            output.hasMoreWork = true
            return output
        }

        // 2. Bounded one-shot small-file download requests + reload only kinds whose tracked files finished arriving.
        let smallFileOutcome = await Task.detached(priority: .utility) {
            SmallFileStore.requestBoundedDownloads(
                in: area,
                limit: maxSmallFileDownloadRequests,
                shouldCancel: isCancelled,
            )
        }.value
        output.smallFileDownloadRequestsIssued = smallFileOutcome.downloadRequestsIssued
        if smallFileOutcome.cancelled || isCancelled() || Task.isCancelled {
            output.cancelled = true
            output.hasMoreWork = true
            return output
        }
        if SmallFilesCoordinator.shared.activeArea === area {
            _ = await SmallFilesCoordinator.shared.reloadNewlyDownloadedKinds(in: area)
        }

        // 3. Processing task only: advance unfinished read-only legacy 5.x CloudKit catch-up pull if still pending.
        var legacyHasMoreWork = false
        if let legacyTimeout = advanceLegacyPullTimeout,
           !isCancelled(),
           !Task.isCancelled,
           !area.access.isReadOnly,
           !DataAreaStorageQuotaTracker.shared.isStorageFull(for: area)
        {
            let legacyOutcome = await DataAreaMigrationCoordinator.shared.advanceLegacyHistoryPullInBackground(
                for: area,
                timeout: legacyTimeout,
            )
            output.legacyPullOutcome = legacyOutcome
            switch legacyOutcome {
            case .deferred, .stoppedEarly, .skippedBusy:
                legacyHasMoreWork = true
            case .notNeeded, .completed:
                legacyHasMoreWork = false
            }
        }

        // 4. Changes made in Files while the app was not running, in the time sync left. Without any they wait for the next pass.
        let left = min(5, timeLimit - 1 - (ContinuousClock.now - started) / .seconds(1))
        if left >= 1, !isCancelled(), !Task.isCancelled { await carryOutChangesFromFiles(left) }

        if isCancelled() || Task.isCancelled {
            output.cancelled = true
            output.hasMoreWork = true
        } else {
            output.hasMoreWork = indexOutcome.hasMoreWork || smallFileOutcome.hasMoreUndownloaded || legacyHasMoreWork
        }
        return output
    }

    private func resolveActiveArea(isCancelled: @escaping @Sendable () -> Bool) async -> (any DataArea)? {
        if let active = SmallFilesCoordinator.shared.activeArea ?? FDConvDataArea.activeArea {
            return active
        }
        guard !isCancelled(), !Task.isCancelled else { return nil }
        return try? await DataAreaQueue.shared.perform {
            try FDConvDataArea.prepare().area
        }
    }

    private func runBoundedIndexPass(
        for area: any DataArea,
        maxPackagesToParse: Int,
        maxDownloadRequests: Int,
        maxMarkerDownloadRequests: Int,
        isCancelled: @escaping @Sendable () -> Bool,
    ) async -> ConversationIndexReconciler.IncrementalBackgroundResult {
        if let reconciler = ConversationManager.shared.files.activeReconciler, reconciler.area === area {
            return await reconciler.reconcileIncrementalBounded(
                maxPackagesToParse: maxPackagesToParse,
                maxDownloadRequests: maxDownloadRequests,
                maxMarkerDownloadRequests: maxMarkerDownloadRequests,
                shouldCancel: isCancelled,
            )
        }

        // Cold background launch before `ConversationManager` attached a reconciler: reuse an existing warm index
        // without creating or rebuilding from scratch.
        let indexURL = ConversationIndex.defaultFileURL(for: area)
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return ConversationIndexReconciler.IncrementalBackgroundResult(skippedNeedsFullRebuild: true)
        }
        guard let tempIndex = try? ConversationIndex(fileURL: indexURL, rootIdentity: area.identity) else {
            return ConversationIndexReconciler.IncrementalBackgroundResult(skippedNeedsFullRebuild: true)
        }
        defer { tempIndex.close() }
        guard !tempIndex.needsFullRebuild else {
            return ConversationIndexReconciler.IncrementalBackgroundResult(skippedNeedsFullRebuild: true)
        }
        let tempReconciler = ConversationIndexReconciler(
            area: area,
            index: tempIndex,
            scanner: LocalDirectoryPackageScanner(area: area),
        )
        return await tempReconciler.reconcileIncrementalBounded(
            maxPackagesToParse: maxPackagesToParse,
            maxDownloadRequests: maxDownloadRequests,
            maxMarkerDownloadRequests: maxMarkerDownloadRequests,
            shouldCancel: isCancelled,
        )
    }
}

// MARK: - Coordinator

/// Coordinates iOS / iPadOS background sync for FlowDown 6.0 without introducing any separate settings toggle:
/// follows `SyncSettings.isSyncEnabled` directly.
///
/// Responsibilities:
/// 1. Registers `BGAppRefreshTask` (`wiki.qaq.flow.sync.refresh`) and `BGProcessingTask`
///    (`wiki.qaq.flow.sync.processing`) with `BGTaskScheduler.shared` during launch (iOS / iPadOS only).
/// 2. On entering background:
///    - Schedules refresh & processing tasks when iCloud sync is enabled (cancels all pending tasks when disabled
///      or when the active area is local).
///    - Requests a short `UIApplication.beginBackgroundTask` wrap-up ONLY when pending writes, index updates,
///      area transitions, or newly queued download requests exist; strictly ends the task exactly once on
///      completion, timeout, or OS expiration.
///    - Pauses foreground `ConversationDownloadRequester` periodic auto-tick while in background so background wakes
///      never spin a 2 s polling loop.
/// 3. On system background wakes (`BGAppRefreshTask` / `BGProcessingTask`):
///    - Enforces sync-enabled check, thermal state gating (`.serious` / `.critical`), Low Power Mode gating for
///      processing, bounded batch sizes, hard wall-clock timeouts, no full index rebuilds, and strict cancellation
///      + single-shot `setTaskCompleted(success:)` on expiration.
final class BackgroundSyncCoordinator: @unchecked Sendable {
    struct Configuration: Equatable, Sendable {
        var refreshInterval: TimeInterval = 15 * 60
        var processingInterval: TimeInterval = 30 * 60
        var thermalBackoffRefreshInterval: TimeInterval = 45 * 60
        var thermalBackoffProcessingInterval: TimeInterval = 90 * 60
        var wrapUpTimeout: TimeInterval = 20
        var refreshTimeout: TimeInterval = 18
        var processingTimeout: TimeInterval = 45
        var refreshMaxPackagesToParse = 12
        var refreshMaxDownloadRequests = 8
        var refreshMaxMarkerDownloadRequests = 16
        var refreshMaxSmallFileDownloadRequests = 12
        var processingMaxPackagesToParse = 40
        var processingMaxDownloadRequests = 24
        var processingMaxMarkerDownloadRequests = 48
        var processingMaxSmallFileDownloadRequests = 32
        var processingLegacyPullTimeout: TimeInterval = 20
        var processingRequiresExternalPower = false

        init() {}
    }

    static let shared = BackgroundSyncCoordinator()

    private let scheduler: any BackgroundSyncTaskScheduling
    private let shortTaskManager: any ShortBackgroundTaskManaging
    private let performer: any BackgroundSyncPerforming
    private let syncEnabledProvider: @Sendable () -> Bool
    private let activeAreaKindProvider: @Sendable () -> DataAreaKind?
    private let pendingWorkProvider: @Sendable () -> BackgroundSyncPendingWork
    private let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState
    private let lowPowerModeProvider: @Sendable () -> Bool
    private let nowProvider: @Sendable () -> Date
    private let pauseDownloadAutoTick: @Sendable (Bool) -> Void
    private let isUsingLiveSystemScheduler: Bool
    private let supportsBackgroundTaskScheduler: Bool

    let configuration: Configuration

    private struct State {
        var hasRegisteredTasks = false
        var activeWrapUp: ShortWrapUpLease?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        scheduler: (any BackgroundSyncTaskScheduling)? = nil,
        shortTaskManager: any ShortBackgroundTaskManaging = UIApplicationShortBackgroundTaskManager(),
        performer: any BackgroundSyncPerforming = LiveBackgroundSyncPerformer(),
        configuration: Configuration = Configuration(),
        syncEnabledProvider: @escaping @Sendable () -> Bool = { SyncSettings.isSyncEnabled },
        activeAreaKindProvider: @escaping @Sendable () -> DataAreaKind? = {
            (SmallFilesCoordinator.shared.activeArea ?? FDConvDataArea.activeArea)?.kind
        },
        pendingWorkProvider: @escaping @Sendable () -> BackgroundSyncPendingWork = {
            BackgroundSyncCoordinator.livePendingWork()
        },
        thermalStateProvider: @escaping @Sendable () -> ProcessInfo.ThermalState = {
            ProcessInfo.processInfo.thermalState
        },
        lowPowerModeProvider: @escaping @Sendable () -> Bool = {
            ProcessInfo.processInfo.isLowPowerModeEnabled
        },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        pauseDownloadAutoTick: @escaping @Sendable (Bool) -> Void = { paused in
            ConversationDownloadRequester.setAllBackgroundAutoTickPaused(paused)
        },
        supportsBackgroundTaskScheduler: Bool? = nil,
    ) {
        if let scheduler {
            self.scheduler = scheduler
            isUsingLiveSystemScheduler = false
            self.supportsBackgroundTaskScheduler = supportsBackgroundTaskScheduler ?? true
        } else {
            #if os(iOS) && !targetEnvironment(macCatalyst)
                self.scheduler = SystemBackgroundTaskScheduler()
                isUsingLiveSystemScheduler = true
                self.supportsBackgroundTaskScheduler = supportsBackgroundTaskScheduler ?? true
            #else
                self.scheduler = NoopBackgroundTaskScheduler()
                isUsingLiveSystemScheduler = false
                self.supportsBackgroundTaskScheduler = supportsBackgroundTaskScheduler ?? false
            #endif
        }
        self.shortTaskManager = shortTaskManager
        self.performer = performer
        self.configuration = configuration
        self.syncEnabledProvider = syncEnabledProvider
        self.activeAreaKindProvider = activeAreaKindProvider
        self.pendingWorkProvider = pendingWorkProvider
        self.thermalStateProvider = thermalStateProvider
        self.lowPowerModeProvider = lowPowerModeProvider
        self.nowProvider = nowProvider
        self.pauseDownloadAutoTick = pauseDownloadAutoTick
    }

    static func livePendingWork() -> BackgroundSyncPendingWork {
        let hasPendingLocalWrites = DataAreaQueue.hasPendingWork || ConversationManager.shared.files.hasPendingLocalInfoWrites
        let hasPendingIndexWork = ConversationManager.shared.files.activeReconciler?.hasPendingWork == true
        let hasPendingDownloadRequests: Bool = {
            guard SyncSettings.isSyncEnabled,
                  let area = FDConvDataArea.activeArea ?? SmallFilesCoordinator.shared.activeArea,
                  area.kind == .iCloud,
                  let requester = ConversationDownloadRequester.existing(for: area)
            else { return false }
            return requester.hasQueuedWork
        }()
        let hasActiveAreaTransition = DataAreaSwitchCoordinator.shared.isTransitioning
        return BackgroundSyncPendingWork(
            hasPendingLocalWrites: hasPendingLocalWrites,
            hasPendingIndexWork: hasPendingIndexWork,
            hasPendingDownloadRequests: hasPendingDownloadRequests,
            hasActiveAreaTransition: hasActiveAreaTransition,
        )
    }

    // MARK: Launch Registration

    /// Registers both background task identifiers with `BGTaskScheduler.shared` BEFORE
    /// `application(_:didFinishLaunchingWithOptions:)` returns `true`. Idempotent and safe under unit tests
    /// and Mac Catalyst.
    func registerTasksAtLaunch(isRunningTests: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil) {
        guard supportsBackgroundTaskScheduler else {
            Logger.app.infoFile("[BackgroundSync] background task scheduler unavailable on Mac Catalyst")
            return
        }
        if isRunningTests, isUsingLiveSystemScheduler {
            Logger.app.infoFile("[BackgroundSync] skipping live BGTaskScheduler registration in test host")
            return
        }
        let shouldRegister = state.withLock { s -> Bool in
            guard !s.hasRegisteredTasks else { return false }
            s.hasRegisteredTasks = true
            return true
        }
        guard shouldRegister else { return }

        let refreshOK = scheduler.register(
            identifier: BackgroundSyncIdentifiers.appRefresh,
            kind: .refresh,
        ) { [weak self] task in
            self?.handleRefreshTask(task)
        }
        let processingOK = scheduler.register(
            identifier: BackgroundSyncIdentifiers.processing,
            kind: .processing,
        ) { [weak self] task in
            self?.handleProcessingTask(task)
        }
        Logger.app.infoFile(
            "[BackgroundSync] registered background tasks (refresh=\(BackgroundSyncIdentifiers.appRefresh), registered=\(refreshOK); processing=\(BackgroundSyncIdentifiers.processing), registered=\(processingOK))",
        )
        if !syncEnabledProvider() {
            cancelAllPendingTasks(reason: "sync disabled at launch")
        }
    }

    // MARK: App Lifecycle

    /// Called when the scene enters the background: schedules or cancels system background tasks according to the
    /// iCloud sync setting and runs a short bounded `beginBackgroundTask` wrap-up ONLY if work is pending.
    func handleDidEnterBackground() {
        scheduleBackgroundTasksOnBackground()
        startShortWrapUpIfPending()
    }

    /// Called when the scene returns to the foreground: resumes foreground download polling and releases any active
    /// short background wrap-up assertion.
    func handleWillEnterForeground() {
        pauseDownloadAutoTick(false)
        let activeWrapUp = state.withLock { s -> ShortWrapUpLease? in
            let current = s.activeWrapUp
            s.activeWrapUp = nil
            return current
        }
        if let activeWrapUp {
            Logger.app.infoFile("[BackgroundSync] returning to foreground: ending active short background wrap-up")
            activeWrapUp.endWithoutCancellingWork()
        }
    }

    /// Called whenever iCloud sync is toggled or the active data area changes. Immediately cancels pending
    /// background tasks when iCloud sync is off or the active area switches to local.
    func handleSyncStateChanged(isEnabled: Bool, areaKind: DataAreaKind?) {
        if !isEnabled {
            cancelAllPendingTasks(reason: "iCloud sync turned off")
        } else if areaKind == .local {
            cancelAllPendingTasks(reason: "data area switched to local")
        }
    }

    /// Immediately cancels all pending FlowDown background sync task requests.
    func cancelAllPendingTasks(reason: String) {
        guard supportsBackgroundTaskScheduler else { return }
        scheduler.cancelAll()
        Logger.app.infoFile("[BackgroundSync] cancelled pending background tasks (reason=\(reason))")
    }

    // MARK: Scheduling

    private func scheduleBackgroundTasksOnBackground() {
        guard supportsBackgroundTaskScheduler else { return }
        guard syncEnabledProvider() else {
            Logger.app.infoFile("[BackgroundSync] skipping scheduling: iCloud sync is disabled")
            cancelAllPendingTasks(reason: "iCloud sync is disabled")
            return
        }
        if activeAreaKindProvider() == .local {
            Logger.app.infoFile("[BackgroundSync] skipping scheduling: active data area is local")
            cancelAllPendingTasks(reason: "active data area is local")
            return
        }

        let thermal = thermalStateProvider()
        if Self.isThermalThrottled(thermal) {
            Logger.app.infoFile(
                "[BackgroundSync] scheduling deferred due to thermal state (\(Self.thermalStateLabel(thermal))): refresh in \(Int(configuration.thermalBackoffRefreshInterval))s, processing in \(Int(configuration.thermalBackoffProcessingInterval))s",
            )
        }
        scheduleRefreshTask(thermalState: thermal)
        scheduleProcessingTask(thermalState: thermal)
    }

    @discardableResult
    func scheduleRefreshTask(thermalState: ProcessInfo.ThermalState? = nil) -> Bool {
        guard supportsBackgroundTaskScheduler, syncEnabledProvider(), activeAreaKindProvider() != .local else {
            return false
        }
        let thermal = thermalState ?? thermalStateProvider()
        let delay = Self.isThermalThrottled(thermal)
            ? configuration.thermalBackoffRefreshInterval
            : configuration.refreshInterval
        let request = BackgroundSyncScheduleRequest(
            kind: .refresh,
            identifier: BackgroundSyncIdentifiers.appRefresh,
            earliestBeginDate: nowProvider().addingTimeInterval(delay),
            requiresNetworkConnectivity: false,
            requiresExternalPower: false,
        )
        return submitRequest(request, delay: delay)
    }

    @discardableResult
    func scheduleProcessingTask(
        thermalState: ProcessInfo.ThermalState? = nil,
        forceExternalPower: Bool = false,
    ) -> Bool {
        guard supportsBackgroundTaskScheduler, syncEnabledProvider(), activeAreaKindProvider() != .local else {
            return false
        }
        let thermal = thermalState ?? thermalStateProvider()
        let throttled = Self.isThermalThrottled(thermal)
        let delay = throttled
            ? configuration.thermalBackoffProcessingInterval
            : configuration.processingInterval
        let requiresExternalPower = forceExternalPower || throttled || configuration.processingRequiresExternalPower
        let request = BackgroundSyncScheduleRequest(
            kind: .processing,
            identifier: BackgroundSyncIdentifiers.processing,
            earliestBeginDate: nowProvider().addingTimeInterval(delay),
            requiresNetworkConnectivity: true,
            requiresExternalPower: requiresExternalPower,
        )
        return submitRequest(request, delay: delay)
    }

    private func submitRequest(_ request: BackgroundSyncScheduleRequest, delay: TimeInterval) -> Bool {
        do {
            try scheduler.submit(request)
            Logger.app.infoFile(
                "[BackgroundSync] scheduled \(request.kind.rawValue) task (\(request.identifier), earliestBeginIn=\(Int(delay))s, requiresNetwork=\(request.requiresNetworkConnectivity), requiresExternalPower=\(request.requiresExternalPower))",
            )
            return true
        } catch {
            Logger.app.infoFile(
                "[BackgroundSync] failed to schedule \(request.kind.rawValue) task (\(request.identifier)): \(error.localizedDescription)",
            )
            return false
        }
    }

    // MARK: Short Background Wrap-Up (`didEnterBackground`)

    private func startShortWrapUpIfPending() {
        let pending = pendingWorkProvider()
        guard pending.hasAny else {
            pauseDownloadAutoTick(true)
            Logger.app.infoFile("[BackgroundSync] enter background: nothing pending, skipping short wrap-up")
            return
        }

        let previous = state.withLock { s -> ShortWrapUpLease? in
            let old = s.activeWrapUp
            s.activeWrapUp = nil
            return old
        }
        previous?.cancelAndEnd()

        let lease = ShortWrapUpLease(manager: shortTaskManager)
        let id = shortTaskManager.beginTask(name: BackgroundSyncIdentifiers.wrapUpTaskName) { [weak self, lease] in
            if lease.expireAndCancel() {
                self?.clearActiveWrapUp(ifMatching: lease)
                self?.pauseDownloadAutoTick(true)
                Logger.app.infoFile("[BackgroundSync] short background wrap-up expired by system; cancelling remaining work")
            }
        }
        guard id != .invalid else {
            pauseDownloadAutoTick(true)
            Logger.app.infoFile("[BackgroundSync] enter background: system declined short wrap-up task")
            return
        }
        guard lease.attachIdentifier(id) else {
            shortTaskManager.endTask(id)
            pauseDownloadAutoTick(true)
            return
        }

        state.withLock { $0.activeWrapUp = lease }
        Logger.app.infoFile("[BackgroundSync] starting short background wrap-up (\(pending.summary))")

        let timeoutSeconds = max(0.05, configuration.wrapUpTimeout)
        let workTask = Task.detached(priority: .utility) { [weak self, lease] in
            guard let self else {
                lease.endOnce()
                return
            }
            await performer.performWrapUp(pending: pending) {
                lease.isCancelled || Task.isCancelled
            }
            pauseDownloadAutoTick(true)
            clearActiveWrapUp(ifMatching: lease)
            if lease.finishNormally() {
                Logger.app.infoFile("[BackgroundSync] finished short background wrap-up")
            }
        }

        let watchdogTask = Task.detached(priority: .utility) { [weak self, lease] in
            let nanos = UInt64((timeoutSeconds * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            if lease.timeoutAndCancel() {
                self?.clearActiveWrapUp(ifMatching: lease)
                self?.pauseDownloadAutoTick(true)
                Logger.app.infoFile("[BackgroundSync] short background wrap-up reached timeout (\(Int(timeoutSeconds.rounded()))s); stopping")
            }
        }
        lease.attachTasks(work: workTask, watchdog: watchdogTask)
    }

    private func clearActiveWrapUp(ifMatching lease: ShortWrapUpLease) {
        state.withLock { s in
            if s.activeWrapUp === lease {
                s.activeWrapUp = nil
            }
        }
    }

    /// Awaits any currently active short wrap-up task (tests).
    func waitForActiveWrapUpForTesting() async {
        let lease = state.withLock { $0.activeWrapUp }
        await lease?.waitForWork()
    }

    // MARK: BGAppRefreshTask & BGProcessingTask Execution

    func handleRefreshTask(_ task: any BackgroundSyncTaskHandle) {
        Logger.app.infoFile("[BackgroundSync] refresh task started (\(task.identifier))")
        let execution = SystemTaskExecutionGuard(handle: task)
        task.expirationHandler = { [weak self, execution] in
            guard execution.expireAndCancel() else { return }
            Logger.app.infoFile("[BackgroundSync] refresh task expired by system; cancelling in-flight work")
            if let self, syncEnabledProvider(), activeAreaKindProvider() != .local {
                _ = scheduleRefreshTask()
            }
        }

        guard syncEnabledProvider() else {
            Logger.app.infoFile("[BackgroundSync] refresh task skipped: iCloud sync is disabled")
            cancelAllPendingTasks(reason: "iCloud sync disabled during refresh")
            execution.completeOnce(success: true)
            return
        }

        let thermal = thermalStateProvider()
        if Self.isThermalThrottled(thermal) {
            Logger.app.infoFile("[BackgroundSync] refresh task deferred: thermal state is \(Self.thermalStateLabel(thermal))")
            _ = scheduleRefreshTask(thermalState: thermal)
            execution.completeOnce(success: false)
            return
        }

        if activeAreaKindProvider() == .local {
            Logger.app.infoFile("[BackgroundSync] refresh task skipped: active data area is not iCloud")
            cancelAllPendingTasks(reason: "active data area is local during refresh")
            execution.completeOnce(success: true)
            return
        }

        let timeoutSeconds = max(0.05, configuration.refreshTimeout)
        let workTask = Task.detached(priority: .utility) { [weak self, execution] in
            guard let self else {
                execution.completeOnce(success: false)
                return
            }
            let result = await performer.performRefreshPass(configuration: configuration) {
                execution.isCancelled || Task.isCancelled
            }
            guard !execution.isCancelled else { return }
            if result.skippedAreaIsLocal {
                Logger.app.infoFile("[BackgroundSync] refresh task skipped: active data area is not iCloud")
                cancelAllPendingTasks(reason: "active data area is local during refresh")
                execution.completeOnce(success: true)
                return
            }
            if result.skippedAreaUnavailable {
                Logger.app.infoFile("[BackgroundSync] refresh task skipped: active data area is not iCloud")
                execution.completeOnce(success: false)
                return
            }

            if syncEnabledProvider(), activeAreaKindProvider() != .local {
                let currentThermal = thermalStateProvider()
                _ = scheduleRefreshTask(thermalState: currentThermal)
                if result.hasMoreWork {
                    _ = scheduleProcessingTask(thermalState: currentThermal)
                }
            }

            Logger.app.infoFile(
                "[BackgroundSync] refresh task completed (parsed=\(result.parsedCount), skipped=\(result.skippedUnchangedCount), downloadRequests=\(result.downloadRequestsIssued), markerRequests=\(result.markerDownloadRequestsIssued), smallFileRequests=\(result.smallFileDownloadRequestsIssued), skippedFullRebuild=\(result.skippedNeedsFullRebuild), hasMoreWork=\(result.hasMoreWork))",
            )
            execution.completeOnce(success: !result.cancelled && !execution.isCancelled)
        }

        let watchdogTask = Task.detached(priority: .utility) { [weak self, execution] in
            let nanos = UInt64((timeoutSeconds * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            if execution.timeoutAndCancel() {
                Logger.app.infoFile("[BackgroundSync] refresh task reached timeout (\(Int(timeoutSeconds.rounded()))s); cancelling in-flight work")
                if let self, syncEnabledProvider(), activeAreaKindProvider() != .local {
                    _ = scheduleRefreshTask()
                }
            }
        }
        execution.attachTasks(work: workTask, watchdog: watchdogTask)
    }

    func handleProcessingTask(_ task: any BackgroundSyncTaskHandle) {
        Logger.app.infoFile("[BackgroundSync] processing task started (\(task.identifier))")
        let execution = SystemTaskExecutionGuard(handle: task)
        task.expirationHandler = { [weak self, execution] in
            guard execution.expireAndCancel() else { return }
            Logger.app.infoFile("[BackgroundSync] processing task expired by system; cancelling in-flight work")
            if let self, syncEnabledProvider(), activeAreaKindProvider() != .local {
                _ = scheduleProcessingTask()
            }
        }

        guard syncEnabledProvider() else {
            Logger.app.infoFile("[BackgroundSync] processing task skipped: iCloud sync is disabled")
            cancelAllPendingTasks(reason: "iCloud sync disabled during processing")
            execution.completeOnce(success: true)
            return
        }

        let thermal = thermalStateProvider()
        if Self.isThermalThrottled(thermal) {
            Logger.app.infoFile("[BackgroundSync] processing task deferred: thermal state is \(Self.thermalStateLabel(thermal))")
            _ = scheduleProcessingTask(thermalState: thermal, forceExternalPower: true)
            execution.completeOnce(success: false)
            return
        }

        if lowPowerModeProvider() {
            Logger.app.infoFile("[BackgroundSync] processing task deferred: Low Power Mode is enabled")
            _ = scheduleProcessingTask(thermalState: .serious, forceExternalPower: true)
            execution.completeOnce(success: false)
            return
        }

        if activeAreaKindProvider() == .local {
            Logger.app.infoFile("[BackgroundSync] processing task skipped: active data area is not iCloud")
            cancelAllPendingTasks(reason: "active data area is local during processing")
            execution.completeOnce(success: true)
            return
        }

        let timeoutSeconds = max(0.05, configuration.processingTimeout)
        let workTask = Task.detached(priority: .utility) { [weak self, execution] in
            guard let self else {
                execution.completeOnce(success: false)
                return
            }
            let result = await performer.performProcessingPass(configuration: configuration) {
                execution.isCancelled || Task.isCancelled
            }
            guard !execution.isCancelled else { return }
            if result.skippedAreaIsLocal {
                Logger.app.infoFile("[BackgroundSync] processing task skipped: active data area is not iCloud")
                cancelAllPendingTasks(reason: "active data area is local during processing")
                execution.completeOnce(success: true)
                return
            }
            if result.skippedAreaUnavailable {
                Logger.app.infoFile("[BackgroundSync] processing task skipped: active data area is not iCloud")
                execution.completeOnce(success: false)
                return
            }

            let hasMoreWork = result.hasMoreWork || result.cancelled || execution.isCancelled
            if syncEnabledProvider(), activeAreaKindProvider() != .local {
                if hasMoreWork {
                    _ = scheduleProcessingTask(thermalState: thermalStateProvider())
                } else {
                    Logger.app.infoFile("[BackgroundSync] processing task caught up; no further processing scheduled")
                }
            }

            Logger.app.infoFile(
                "[BackgroundSync] processing task completed (parsed=\(result.parsedCount), skipped=\(result.skippedUnchangedCount), downloadRequests=\(result.downloadRequestsIssued), markerRequests=\(result.markerDownloadRequestsIssued), smallFileRequests=\(result.smallFileDownloadRequestsIssued), legacyPull=\(result.legacyPullOutcome.rawValue), skippedFullRebuild=\(result.skippedNeedsFullRebuild), hasMoreWork=\(hasMoreWork))",
            )
            execution.completeOnce(success: !result.cancelled && !execution.isCancelled)
        }

        let watchdogTask = Task.detached(priority: .utility) { [weak self, execution] in
            let nanos = UInt64((timeoutSeconds * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            if execution.timeoutAndCancel() {
                Logger.app.infoFile("[BackgroundSync] processing task reached timeout (\(Int(timeoutSeconds.rounded()))s); cancelling in-flight work")
                if let self, syncEnabledProvider(), activeAreaKindProvider() != .local {
                    _ = scheduleProcessingTask()
                }
            }
        }
        execution.attachTasks(work: workTask, watchdog: watchdogTask)
    }

    // MARK: Thermal Helpers

    static func isThermalThrottled(_ thermalState: ProcessInfo.ThermalState) -> Bool {
        thermalState == .serious || thermalState == .critical
    }

    static func thermalStateLabel(_ thermalState: ProcessInfo.ThermalState) -> String {
        switch thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}

// MARK: - Single-Shot Execution Guards

/// Guarantees `endTask` is invoked at most once and cancels remaining wrap-up work immediately on expiration/timeout.
private final class ShortWrapUpLease: @unchecked Sendable {
    private struct State {
        var identifier: UIBackgroundTaskIdentifier = .invalid
        var cancelled = false
        var ended = false
        var workTask: Task<Void, Never>?
        var watchdogTask: Task<Void, Never>?
    }

    private let manager: any ShortBackgroundTaskManaging
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(manager: any ShortBackgroundTaskManaging) {
        self.manager = manager
    }

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    /// Attaches the acquired task identifier; returns `false` if expiration already fired before attach ran.
    func attachIdentifier(_ id: UIBackgroundTaskIdentifier) -> Bool {
        state.withLock { s in
            if s.ended || s.cancelled {
                return false
            }
            s.identifier = id
            return true
        }
    }

    func attachTasks(work: Task<Void, Never>, watchdog: Task<Void, Never>) {
        let shouldCancelImmediately = state.withLock { s -> Bool in
            if s.cancelled || s.ended {
                return true
            }
            s.workTask = work
            s.watchdogTask = watchdog
            return false
        }
        if shouldCancelImmediately {
            work.cancel()
            watchdog.cancel()
        }
    }

    func waitForWork() async {
        let task = state.withLock { $0.workTask }
        await task?.value
    }

    @discardableResult
    func finishNormally() -> Bool {
        let (didEnd, id, watchdog) = state.withLock { s -> (Bool, UIBackgroundTaskIdentifier, Task<Void, Never>?) in
            guard !s.ended else { return (false, .invalid, nil) }
            s.ended = true
            let id = s.identifier
            s.identifier = .invalid
            let wd = s.watchdogTask
            s.watchdogTask = nil
            s.workTask = nil
            return (true, id, wd)
        }
        watchdog?.cancel()
        if didEnd, id != .invalid {
            manager.endTask(id)
        }
        return didEnd
    }

    func endWithoutCancellingWork() {
        let (id, watchdog) = state.withLock { s -> (UIBackgroundTaskIdentifier, Task<Void, Never>?) in
            guard !s.ended else { return (.invalid, nil) }
            s.ended = true
            let id = s.identifier
            s.identifier = .invalid
            let wd = s.watchdogTask
            s.watchdogTask = nil
            s.workTask = nil
            return (id, wd)
        }
        watchdog?.cancel()
        if id != .invalid {
            manager.endTask(id)
        }
    }

    @discardableResult
    func expireAndCancel() -> Bool {
        cancelAndEndInternal()
    }

    func cancelAndEnd() {
        _ = cancelAndEndInternal()
    }

    @discardableResult
    func timeoutAndCancel() -> Bool {
        cancelAndEndInternal()
    }

    func endOnce() {
        _ = finishNormally()
    }

    private func cancelAndEndInternal() -> Bool {
        let (didEnd, id, work, watchdog) = state.withLock {
            s -> (Bool, UIBackgroundTaskIdentifier, Task<Void, Never>?, Task<Void, Never>?) in
            s.cancelled = true
            let work = s.workTask
            let wd = s.watchdogTask
            s.workTask = nil
            s.watchdogTask = nil
            guard !s.ended else { return (false, .invalid, work, wd) }
            s.ended = true
            let id = s.identifier
            s.identifier = .invalid
            return (true, id, work, wd)
        }
        work?.cancel()
        watchdog?.cancel()
        if didEnd, id != .invalid {
            manager.endTask(id)
        }
        return didEnd
    }
}

/// Guarantees `BGTask.setTaskCompleted(success:)` is invoked exactly once across normal completion, timeout, and
/// OS expiration, immediately cancelling in-flight work on expiration or timeout.
private final class SystemTaskExecutionGuard: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var completed = false
        var workTask: Task<Void, Never>?
        var watchdogTask: Task<Void, Never>?
    }

    private let handle: any BackgroundSyncTaskHandle
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(handle: any BackgroundSyncTaskHandle) {
        self.handle = handle
    }

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    func attachTasks(work: Task<Void, Never>, watchdog: Task<Void, Never>) {
        let shouldCancelImmediately = state.withLock { s -> Bool in
            if s.cancelled || s.completed {
                return true
            }
            s.workTask = work
            s.watchdogTask = watchdog
            return false
        }
        if shouldCancelImmediately {
            work.cancel()
            watchdog.cancel()
        }
    }

    func completeOnce(success: Bool) {
        let (shouldComplete, watchdog) = state.withLock { s -> (Bool, Task<Void, Never>?) in
            guard !s.completed else { return (false, nil) }
            s.completed = true
            let wd = s.watchdogTask
            s.watchdogTask = nil
            s.workTask = nil
            return (true, wd)
        }
        watchdog?.cancel()
        if shouldComplete {
            handle.setTaskCompleted(success: success)
        }
    }

    @discardableResult
    func expireAndCancel() -> Bool {
        cancelAndCompleteFalse()
    }

    @discardableResult
    func timeoutAndCancel() -> Bool {
        cancelAndCompleteFalse()
    }

    private func cancelAndCompleteFalse() -> Bool {
        let (shouldComplete, work, watchdog) = state.withLock {
            s -> (Bool, Task<Void, Never>?, Task<Void, Never>?) in
            s.cancelled = true
            let work = s.workTask
            let wd = s.watchdogTask
            s.workTask = nil
            s.watchdogTask = nil
            guard !s.completed else { return (false, work, wd) }
            s.completed = true
            return (true, work, wd)
        }
        work?.cancel()
        watchdog?.cancel()
        if shouldComplete {
            handle.setTaskCompleted(success: false)
        }
        return shouldComplete
    }
}
