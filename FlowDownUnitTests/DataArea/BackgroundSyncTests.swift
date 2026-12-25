@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

@Suite(.serialized, .globalAppState)
struct BackgroundSyncTests {
    // MARK: - Test Doubles

    private final class MockTaskHandle: BackgroundSyncTaskHandle, @unchecked Sendable {
        let identifier: String
        let kind: BackgroundSyncTaskKind

        private struct State {
            var expirationHandler: (@Sendable () -> Void)?
            var completionResults: [Bool] = []
            var completionWaiters: [CheckedContinuation<Bool, Never>] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        init(identifier: String, kind: BackgroundSyncTaskKind) {
            self.identifier = identifier
            self.kind = kind
        }

        var expirationHandler: (@Sendable () -> Void)? {
            get { state.withLock { $0.expirationHandler } }
            set { state.withLock { $0.expirationHandler = newValue } }
        }

        var completionResults: [Bool] {
            state.withLock { $0.completionResults }
        }

        func setTaskCompleted(success: Bool) {
            let waiters = state.withLock { s -> [CheckedContinuation<Bool, Never>] in
                s.completionResults.append(success)
                let pending = s.completionWaiters
                s.completionWaiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume(returning: success)
            }
        }

        func triggerExpiration() {
            let handler = state.withLock { $0.expirationHandler }
            handler?()
        }

        func waitForCompletion() async -> Bool {
            await withCheckedContinuation { continuation in
                let existing = state.withLock { s -> Bool? in
                    if let first = s.completionResults.first { return first }
                    s.completionWaiters.append(continuation)
                    return nil
                }
                if let existing {
                    continuation.resume(returning: existing)
                }
            }
        }
    }

    private final class MockTaskScheduler: BackgroundSyncTaskScheduling, @unchecked Sendable {
        private struct State {
            var registrations: [(identifier: String, kind: BackgroundSyncTaskKind)] = []
            var handlers: [String: @Sendable (any BackgroundSyncTaskHandle) -> Void] = [:]
            var submitted: [BackgroundSyncScheduleRequest] = []
            var cancelledIdentifiers: [String] = []
            var cancelAllCount = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var registrations: [(identifier: String, kind: BackgroundSyncTaskKind)] {
            state.withLock { $0.registrations }
        }

        var submitted: [BackgroundSyncScheduleRequest] {
            state.withLock { $0.submitted }
        }

        var cancelAllCount: Int {
            state.withLock { $0.cancelAllCount }
        }

        @discardableResult
        func register(
            identifier: String,
            kind: BackgroundSyncTaskKind,
            launchHandler: @escaping @Sendable (any BackgroundSyncTaskHandle) -> Void,
        ) -> Bool {
            state.withLock { s in
                s.registrations.append((identifier, kind))
                s.handlers[identifier] = launchHandler
            }
            return true
        }

        func submit(_ request: BackgroundSyncScheduleRequest) throws {
            state.withLock { $0.submitted.append(request) }
        }

        func cancel(identifier: String) {
            state.withLock { $0.cancelledIdentifiers.append(identifier) }
        }

        func cancelAll() {
            state.withLock { $0.cancelAllCount += 1 }
        }

        func fire(identifier: String, kind: BackgroundSyncTaskKind) -> MockTaskHandle {
            let handle = MockTaskHandle(identifier: identifier, kind: kind)
            let handler = state.withLock { $0.handlers[identifier] }
            handler?(handle)
            return handle
        }

        func clearSubmitted() {
            state.withLock { $0.submitted.removeAll() }
        }
    }

    private final class MockShortBackgroundTaskManager: ShortBackgroundTaskManaging, @unchecked Sendable {
        private struct State {
            var nextRawValue = 1
            var beganNames: [String] = []
            var endedIds: [UIBackgroundTaskIdentifier] = []
            var expirationHandlers: [UIBackgroundTaskIdentifier: @Sendable () -> Void] = [:]
            var endWaiters: [CheckedContinuation<Void, Never>] = []
            var shouldReturnInvalid = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var beganNames: [String] { state.withLock { $0.beganNames } }
        var endedIds: [UIBackgroundTaskIdentifier] { state.withLock { $0.endedIds } }
        var shouldReturnInvalid: Bool {
            get { state.withLock { $0.shouldReturnInvalid } }
            set { state.withLock { $0.shouldReturnInvalid = newValue } }
        }

        func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
            state.withLock { s in
                s.beganNames.append(name)
                guard !s.shouldReturnInvalid else { return .invalid }
                let id = UIBackgroundTaskIdentifier(rawValue: s.nextRawValue)
                s.nextRawValue += 1
                s.expirationHandlers[id] = expirationHandler
                return id
            }
        }

        func endTask(_ identifier: UIBackgroundTaskIdentifier) {
            let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.endedIds.append(identifier)
                let pending = s.endWaiters
                s.endWaiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume()
            }
        }

        func expireLatest() {
            let handler = state.withLock { s -> (@Sendable () -> Void)? in
                let latestKey = s.expirationHandlers.keys.max { $0.rawValue < $1.rawValue }
                return latestKey.flatMap { s.expirationHandlers[$0] }
            }
            handler?()
        }

        func waitForEndCount(_ expected: Int) async {
            while state.withLock({ $0.endedIds.count }) < expected {
                await withCheckedContinuation { continuation in
                    let done = state.withLock { s -> Bool in
                        if s.endedIds.count >= expected { return true }
                        s.endWaiters.append(continuation)
                        return false
                    }
                    if done { continuation.resume() }
                }
            }
        }
    }

    private final class MockSyncPerformer: BackgroundSyncPerforming, @unchecked Sendable {
        private struct State {
            var wrapUpCalls: [BackgroundSyncPendingWork] = []
            var refreshCalls = 0
            var processingCalls = 0
            var refreshResult = BackgroundSyncPassResult()
            var processingResult = BackgroundSyncPassResult()
            var wrapUpHandler: (@Sendable (BackgroundSyncPendingWork, @escaping @Sendable () -> Bool) async -> Void)?
            var refreshHandler: (@Sendable (BackgroundSyncCoordinator.Configuration, @escaping @Sendable () -> Bool) async -> BackgroundSyncPassResult)?
            var processingHandler: (@Sendable (BackgroundSyncCoordinator.Configuration, @escaping @Sendable () -> Bool) async -> BackgroundSyncPassResult)?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var wrapUpCalls: [BackgroundSyncPendingWork] { state.withLock { $0.wrapUpCalls } }
        var refreshCalls: Int { state.withLock { $0.refreshCalls } }
        var processingCalls: Int { state.withLock { $0.processingCalls } }

        var refreshResult: BackgroundSyncPassResult {
            get { state.withLock { $0.refreshResult } }
            set { state.withLock { $0.refreshResult = newValue } }
        }

        var processingResult: BackgroundSyncPassResult {
            get { state.withLock { $0.processingResult } }
            set { state.withLock { $0.processingResult = newValue } }
        }

        var wrapUpHandler: (@Sendable (BackgroundSyncPendingWork, @escaping @Sendable () -> Bool) async -> Void)? {
            get { state.withLock { $0.wrapUpHandler } }
            set { state.withLock { $0.wrapUpHandler = newValue } }
        }

        var refreshHandler: (@Sendable (BackgroundSyncCoordinator.Configuration, @escaping @Sendable () -> Bool) async -> BackgroundSyncPassResult)? {
            get { state.withLock { $0.refreshHandler } }
            set { state.withLock { $0.refreshHandler = newValue } }
        }

        var processingHandler: (@Sendable (BackgroundSyncCoordinator.Configuration, @escaping @Sendable () -> Bool) async -> BackgroundSyncPassResult)? {
            get { state.withLock { $0.processingHandler } }
            set { state.withLock { $0.processingHandler = newValue } }
        }

        func performWrapUp(
            pending: BackgroundSyncPendingWork,
            isCancelled: @escaping @Sendable () -> Bool,
        ) async {
            let handler = state.withLock { s -> (@Sendable (BackgroundSyncPendingWork, @escaping @Sendable () -> Bool) async -> Void)? in
                s.wrapUpCalls.append(pending)
                return s.wrapUpHandler
            }
            if let handler {
                await handler(pending, isCancelled)
            }
        }

        func performRefreshPass(
            configuration: BackgroundSyncCoordinator.Configuration,
            isCancelled: @escaping @Sendable () -> Bool,
        ) async -> BackgroundSyncPassResult {
            let (handler, fallback) = state.withLock { s -> ((@Sendable (BackgroundSyncCoordinator.Configuration, @escaping @Sendable () -> Bool) async -> BackgroundSyncPassResult)?, BackgroundSyncPassResult) in
                s.refreshCalls += 1
                return (s.refreshHandler, s.refreshResult)
            }
            if let handler {
                return await handler(configuration, isCancelled)
            }
            return fallback
        }

        func performProcessingPass(
            configuration: BackgroundSyncCoordinator.Configuration,
            isCancelled: @escaping @Sendable () -> Bool,
        ) async -> BackgroundSyncPassResult {
            let (handler, fallback) = state.withLock { s -> ((@Sendable (BackgroundSyncCoordinator.Configuration, @escaping @Sendable () -> Bool) async -> BackgroundSyncPassResult)?, BackgroundSyncPassResult) in
                s.processingCalls += 1
                return (s.processingHandler, s.processingResult)
            }
            if let handler {
                return await handler(configuration, isCancelled)
            }
            return fallback
        }
    }

    private final class AsyncGate: @unchecked Sendable {
        private struct State {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func wait() async {
            await withCheckedContinuation { continuation in
                let shouldResume = state.withLock { s -> Bool in
                    if s.opened { return true }
                    s.waiters.append(continuation)
                    return false
                }
                if shouldResume { continuation.resume() }
            }
        }

        func open() {
            let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.opened = true
                let pending = s.waiters
                s.waiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    // MARK: - 1. Info.plist Invariants

    @Test
    func `iOS Info.plist declares fetch and processing background modes and exact BGTask identifiers`() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
            let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
            #expect(modes.contains("fetch"))
            #expect(modes.contains("processing"))
            #expect(!modes.contains("remote-notification"), "nothing asks for remote pushes")
            #expect(!modes.contains("audio"))

            let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
            #expect(permitted == BackgroundSyncIdentifiers.allPermittedIdentifiers)
            #expect(permitted.contains("wiki.qaq.flow.sync.refresh"))
            #expect(permitted.contains("wiki.qaq.flow.sync.processing"))
        #endif
    }

    // MARK: - 2. Launch Registration & Scheduling/Cancellation Rules

    @Test
    func `launch registration registers both refresh and processing identifiers once`() {
        let scheduler = MockTaskScheduler()
        let coordinator = BackgroundSyncCoordinator(
            scheduler: scheduler,
            shortTaskManager: MockShortBackgroundTaskManager(),
            performer: MockSyncPerformer(),
            syncEnabledProvider: { true },
            activeAreaKindProvider: { .iCloud },
            pendingWorkProvider: { BackgroundSyncPendingWork() },
            pauseDownloadAutoTick: { _ in },
        )

        coordinator.registerTasksAtLaunch(isRunningTests: false)
        coordinator.registerTasksAtLaunch(isRunningTests: false)

        #expect(scheduler.registrations.count == 2)
        #expect(scheduler.registrations[0].identifier == BackgroundSyncIdentifiers.appRefresh)
        #expect(scheduler.registrations[0].kind == .refresh)
        #expect(scheduler.registrations[1].identifier == BackgroundSyncIdentifiers.processing)
        #expect(scheduler.registrations[1].kind == .processing)
        #expect(scheduler.cancelAllCount == 0)
    }

    @Test
    func `iCloud sync ON schedules refresh and processing on background while sync OFF cancels and does not schedule`() {
        let scheduler = MockTaskScheduler()
        let syncEnabled = OSAllocatedUnfairLock(initialState: true)
        let areaKind = OSAllocatedUnfairLock<DataAreaKind?>(initialState: .iCloud)
        let fixedNow = Date(timeIntervalSince1970: 1_766_000_000)

        var config = BackgroundSyncCoordinator.Configuration()
        config.refreshInterval = 900
        config.processingInterval = 1800

        let coordinator = BackgroundSyncCoordinator(
            scheduler: scheduler,
            shortTaskManager: MockShortBackgroundTaskManager(),
            performer: MockSyncPerformer(),
            configuration: config,
            syncEnabledProvider: { syncEnabled.withLock { $0 } },
            activeAreaKindProvider: { areaKind.withLock { $0 } },
            pendingWorkProvider: { BackgroundSyncPendingWork() },
            thermalStateProvider: { .nominal },
            lowPowerModeProvider: { false },
            nowProvider: { fixedNow },
            pauseDownloadAutoTick: { _ in },
        )

        // Sync ON + iCloud area -> schedules both refresh and processing.
        coordinator.handleDidEnterBackground()
        #expect(scheduler.submitted.count == 2)
        #expect(scheduler.submitted[0].kind == .refresh)
        #expect(scheduler.submitted[0].identifier == BackgroundSyncIdentifiers.appRefresh)
        #expect(scheduler.submitted[0].earliestBeginDate == fixedNow.addingTimeInterval(900))
        #expect(scheduler.submitted[1].kind == .processing)
        #expect(scheduler.submitted[1].identifier == BackgroundSyncIdentifiers.processing)
        #expect(scheduler.submitted[1].requiresNetworkConnectivity == true)
        #expect(scheduler.submitted[1].requiresExternalPower == false)
        #expect(scheduler.submitted[1].earliestBeginDate == fixedNow.addingTimeInterval(1800))

        // Turning sync OFF immediately cancels pending tasks.
        scheduler.clearSubmitted()
        syncEnabled.withLock { $0 = false }
        coordinator.handleSyncStateChanged(isEnabled: false, areaKind: .local)
        #expect(scheduler.cancelAllCount == 1)

        // Entering background with sync OFF cancels and schedules nothing.
        coordinator.handleDidEnterBackground()
        #expect(scheduler.submitted.isEmpty)
        #expect(scheduler.cancelAllCount == 2)

        // Sync ON but data area switched to local -> cancels and schedules nothing.
        syncEnabled.withLock { $0 = true }
        areaKind.withLock { $0 = .local }
        coordinator.handleSyncStateChanged(isEnabled: true, areaKind: .local)
        #expect(scheduler.cancelAllCount == 3)
        coordinator.handleDidEnterBackground()
        #expect(scheduler.submitted.isEmpty)
        #expect(scheduler.cancelAllCount == 4)
    }

    // MARK: - 3. Short Background Wrap-Up (`didEnterBackground`)

    @Test
    func `didEnterBackground skips beginBackgroundTask when idle and ends exactly once when work is pending`() async {
        let shortManager = MockShortBackgroundTaskManager()
        let performer = MockSyncPerformer()
        let pendingLock = OSAllocatedUnfairLock(initialState: BackgroundSyncPendingWork())
        let pausedHistory = OSAllocatedUnfairLock<[Bool]>(initialState: [])

        let coordinator = BackgroundSyncCoordinator(
            scheduler: MockTaskScheduler(),
            shortTaskManager: shortManager,
            performer: performer,
            syncEnabledProvider: { false },
            activeAreaKindProvider: { .local },
            pendingWorkProvider: { pendingLock.withLock { $0 } },
            pauseDownloadAutoTick: { paused in pausedHistory.withLock { $0.append(paused) } },
        )

        // Idle: no pending writes, index work, or downloads -> must NOT request a background task.
        coordinator.handleDidEnterBackground()
        #expect(shortManager.beganNames.isEmpty)
        #expect(shortManager.endedIds.isEmpty)
        #expect(performer.wrapUpCalls.isEmpty)
        #expect(pausedHistory.withLock { $0.last } == true)

        // Pending work present -> acquires once, runs wrap-up, and ends exactly once.
        let pending = BackgroundSyncPendingWork(hasPendingLocalWrites: true, hasPendingIndexWork: true)
        pendingLock.withLock { $0 = pending }
        coordinator.handleDidEnterBackground()
        await shortManager.waitForEndCount(1)
        await coordinator.waitForActiveWrapUpForTesting()

        #expect(shortManager.beganNames == [BackgroundSyncIdentifiers.wrapUpTaskName])
        #expect(shortManager.endedIds.count == 1)
        #expect(performer.wrapUpCalls == [pending])

        // Returning to foreground resumes foreground download polling.
        coordinator.handleWillEnterForeground()
        #expect(pausedHistory.withLock { $0.last } == false)
    }

    @Test
    func `didEnterBackground wrap-up expiration cancels remaining work and calls endBackgroundTask exactly once`() async {
        let shortManager = MockShortBackgroundTaskManager()
        let performer = MockSyncPerformer()
        let startedGate = AsyncGate()
        let releaseWorkGate = AsyncGate()
        let finishedGate = AsyncGate()
        let observedCancelled = OSAllocatedUnfairLock(initialState: false)

        performer.wrapUpHandler = { _, isCancelled in
            startedGate.open()
            await releaseWorkGate.wait()
            if isCancelled() {
                observedCancelled.withLock { $0 = true }
            }
            finishedGate.open()
        }

        let coordinator = BackgroundSyncCoordinator(
            scheduler: MockTaskScheduler(),
            shortTaskManager: shortManager,
            performer: performer,
            syncEnabledProvider: { true },
            activeAreaKindProvider: { .iCloud },
            pendingWorkProvider: { BackgroundSyncPendingWork(hasPendingLocalWrites: true) },
            pauseDownloadAutoTick: { _ in },
        )

        coordinator.handleDidEnterBackground()
        await startedGate.wait()

        // OS expires the short background task while wrap-up is still blocked.
        shortManager.expireLatest()
        #expect(shortManager.endedIds.count == 1)

        // Allow the blocked wrap-up closure to unwind and confirm endTask is NOT called a second time.
        releaseWorkGate.open()
        await finishedGate.wait()
        await coordinator.waitForActiveWrapUpForTesting()

        #expect(observedCancelled.withLock { $0 } == true)
        #expect(shortManager.endedIds.count == 1)
    }

    @Test
    func `didEnterBackground wrap-up respects hard timeout and ends background task once`() async {
        let shortManager = MockShortBackgroundTaskManager()
        let performer = MockSyncPerformer()
        let releaseGate = AsyncGate()
        let finishedGate = AsyncGate()
        let observedCancelled = OSAllocatedUnfairLock(initialState: false)

        performer.wrapUpHandler = { _, isCancelled in
            await releaseGate.wait()
            if isCancelled() {
                observedCancelled.withLock { $0 = true }
            }
            finishedGate.open()
        }

        var config = BackgroundSyncCoordinator.Configuration()
        config.wrapUpTimeout = 0.08

        let coordinator = BackgroundSyncCoordinator(
            scheduler: MockTaskScheduler(),
            shortTaskManager: shortManager,
            performer: performer,
            configuration: config,
            syncEnabledProvider: { true },
            activeAreaKindProvider: { .iCloud },
            pendingWorkProvider: { BackgroundSyncPendingWork(hasPendingDownloadRequests: true) },
            pauseDownloadAutoTick: { _ in },
        )

        coordinator.handleDidEnterBackground()
        await shortManager.waitForEndCount(1)
        releaseGate.open()
        await finishedGate.wait()

        #expect(observedCancelled.withLock { $0 } == true)
        #expect(shortManager.endedIds.count == 1)
    }

    @Test
    func `willEnterForeground ends an active short wrap-up background task exactly once`() async {
        let shortManager = MockShortBackgroundTaskManager()
        let performer = MockSyncPerformer()
        let startedGate = AsyncGate()
        let releaseGate = AsyncGate()
        let finishedGate = AsyncGate()

        performer.wrapUpHandler = { _, _ in
            startedGate.open()
            await releaseGate.wait()
            finishedGate.open()
        }

        let coordinator = BackgroundSyncCoordinator(
            scheduler: MockTaskScheduler(),
            shortTaskManager: shortManager,
            performer: performer,
            syncEnabledProvider: { true },
            activeAreaKindProvider: { .iCloud },
            pendingWorkProvider: { BackgroundSyncPendingWork(hasPendingLocalWrites: true) },
            pauseDownloadAutoTick: { _ in },
        )

        coordinator.handleDidEnterBackground()
        await startedGate.wait()
        #expect(shortManager.beganNames.count == 1)
        #expect(shortManager.endedIds.isEmpty)

        coordinator.handleWillEnterForeground()
        #expect(shortManager.endedIds.count == 1)

        releaseGate.open()
        await finishedGate.wait()
        #expect(shortManager.endedIds.count == 1)
    }

    // MARK: - 4. BGAppRefreshTask & BGProcessingTask Handling

    @Test
    func `BGAppRefreshTask runs bounded pass, reschedules, and cancels cleanly on expiration`() async {
        let scheduler = MockTaskScheduler()
        let performer = MockSyncPerformer()
        performer.refreshResult = BackgroundSyncPassResult(
            parsedCount: 2,
            skippedUnchangedCount: 10,
            downloadRequestsIssued: 4,
            hasMoreWork: true,
        )

        let coordinator = BackgroundSyncCoordinator(
            scheduler: scheduler,
            shortTaskManager: MockShortBackgroundTaskManager(),
            performer: performer,
            syncEnabledProvider: { true },
            activeAreaKindProvider: { .iCloud },
            pendingWorkProvider: { BackgroundSyncPendingWork() },
            thermalStateProvider: { .nominal },
            pauseDownloadAutoTick: { _ in },
        )
        coordinator.registerTasksAtLaunch(isRunningTests: false)

        // 1. Normal run reschedules refresh + processing (since hasMoreWork == true) and completes once.
        let handle = scheduler.fire(identifier: BackgroundSyncIdentifiers.appRefresh, kind: .refresh)
        let success = await handle.waitForCompletion()
        #expect(success == true)
        #expect(handle.completionResults == [true])
        #expect(performer.refreshCalls == 1)
        #expect(scheduler.submitted.map(\.kind) == [.refresh, .processing])

        // 2. Expiration cancels in-flight refresh work immediately and completes with false exactly once.
        scheduler.clearSubmitted()
        let startedGate = AsyncGate()
        let releaseGate = AsyncGate()
        let finishedGate = AsyncGate()
        let observedCancelled = OSAllocatedUnfairLock(initialState: false)
        performer.refreshHandler = { _, isCancelled in
            startedGate.open()
            await releaseGate.wait()
            defer { finishedGate.open() }
            if isCancelled() {
                observedCancelled.withLock { $0 = true }
                return BackgroundSyncPassResult(cancelled: true, hasMoreWork: true)
            }
            return BackgroundSyncPassResult()
        }

        let expiringHandle = scheduler.fire(identifier: BackgroundSyncIdentifiers.appRefresh, kind: .refresh)
        await startedGate.wait()
        expiringHandle.triggerExpiration()
        let expiredSuccess = await expiringHandle.waitForCompletion()
        releaseGate.open()
        await finishedGate.wait()

        #expect(expiredSuccess == false)
        #expect(observedCancelled.withLock { $0 } == true)
        #expect(expiringHandle.completionResults == [false])
        #expect(scheduler.submitted.map(\.kind) == [.refresh])
    }

    @Test
    func `BGAppRefreshTask and BGProcessingTask respect thermal state, Low Power Mode, and sync-off guard`() async {
        let scheduler = MockTaskScheduler()
        let performer = MockSyncPerformer()
        let syncEnabled = OSAllocatedUnfairLock(initialState: true)
        let thermalState = OSAllocatedUnfairLock<ProcessInfo.ThermalState>(initialState: .serious)
        let lowPowerMode = OSAllocatedUnfairLock(initialState: false)
        let fixedNow = Date(timeIntervalSince1970: 1_766_100_000)

        var config = BackgroundSyncCoordinator.Configuration()
        config.thermalBackoffRefreshInterval = 2700
        config.thermalBackoffProcessingInterval = 5400

        let coordinator = BackgroundSyncCoordinator(
            scheduler: scheduler,
            shortTaskManager: MockShortBackgroundTaskManager(),
            performer: performer,
            configuration: config,
            syncEnabledProvider: { syncEnabled.withLock { $0 } },
            activeAreaKindProvider: { .iCloud },
            pendingWorkProvider: { BackgroundSyncPendingWork() },
            thermalStateProvider: { thermalState.withLock { $0 } },
            lowPowerModeProvider: { lowPowerMode.withLock { $0 } },
            nowProvider: { fixedNow },
            pauseDownloadAutoTick: { _ in },
        )
        coordinator.registerTasksAtLaunch(isRunningTests: false)

        // Thermal state .serious -> refresh skips work and reschedules with backoff.
        let thermalRefresh = scheduler.fire(identifier: BackgroundSyncIdentifiers.appRefresh, kind: .refresh)
        #expect(await thermalRefresh.waitForCompletion() == false)
        #expect(performer.refreshCalls == 0)
        #expect(scheduler.submitted.last?.earliestBeginDate == fixedNow.addingTimeInterval(2700))

        // Thermal state .critical -> processing skips work and reschedules with backoff + external power.
        scheduler.clearSubmitted()
        thermalState.withLock { $0 = .critical }
        let thermalProcessing = scheduler.fire(identifier: BackgroundSyncIdentifiers.processing, kind: .processing)
        #expect(await thermalProcessing.waitForCompletion() == false)
        #expect(performer.processingCalls == 0)
        #expect(scheduler.submitted.last?.earliestBeginDate == fixedNow.addingTimeInterval(5400))
        #expect(scheduler.submitted.last?.requiresExternalPower == true)

        // Low Power Mode enabled -> processing defers without running work.
        scheduler.clearSubmitted()
        thermalState.withLock { $0 = .nominal }
        lowPowerMode.withLock { $0 = true }
        let lowPowerProcessing = scheduler.fire(identifier: BackgroundSyncIdentifiers.processing, kind: .processing)
        #expect(await lowPowerProcessing.waitForCompletion() == false)
        #expect(performer.processingCalls == 0)
        #expect(scheduler.submitted.last?.requiresExternalPower == true)

        // Sync OFF -> skips work, cancels all pending tasks, does not reschedule.
        scheduler.clearSubmitted()
        lowPowerMode.withLock { $0 = false }
        syncEnabled.withLock { $0 = false }
        let disabledRefresh = scheduler.fire(identifier: BackgroundSyncIdentifiers.appRefresh, kind: .refresh)
        #expect(await disabledRefresh.waitForCompletion() == true)
        #expect(performer.refreshCalls == 0)
        #expect(scheduler.submitted.isEmpty)
        #expect(scheduler.cancelAllCount == 1)
    }

    @Test
    func `BGProcessingTask reschedules only when work remains and cancels cleanly on expiration`() async {
        let scheduler = MockTaskScheduler()
        let performer = MockSyncPerformer()

        let coordinator = BackgroundSyncCoordinator(
            scheduler: scheduler,
            shortTaskManager: MockShortBackgroundTaskManager(),
            performer: performer,
            syncEnabledProvider: { true },
            activeAreaKindProvider: { .iCloud },
            pendingWorkProvider: { BackgroundSyncPendingWork() },
            thermalStateProvider: { .fair },
            lowPowerModeProvider: { false },
            pauseDownloadAutoTick: { _ in },
        )
        coordinator.registerTasksAtLaunch(isRunningTests: false)

        // 1. Backlog remains -> reschedules processing.
        performer.processingResult = BackgroundSyncPassResult(
            parsedCount: 5,
            downloadRequestsIssued: 24,
            legacyPullOutcome: .deferred,
            hasMoreWork: true,
        )
        let firstHandle = scheduler.fire(identifier: BackgroundSyncIdentifiers.processing, kind: .processing)
        #expect(await firstHandle.waitForCompletion() == true)
        #expect(scheduler.submitted.map(\.kind) == [.processing])
        #expect(scheduler.submitted.first?.requiresNetworkConnectivity == true)

        // 2. Caught up -> does NOT reschedule processing.
        scheduler.clearSubmitted()
        performer.processingResult = BackgroundSyncPassResult(
            parsedCount: 1,
            downloadRequestsIssued: 0,
            legacyPullOutcome: .completed,
            hasMoreWork: false,
        )
        let caughtUpHandle = scheduler.fire(identifier: BackgroundSyncIdentifiers.processing, kind: .processing)
        #expect(await caughtUpHandle.waitForCompletion() == true)
        #expect(scheduler.submitted.isEmpty)

        // 3. Expiration cancels in-flight processing immediately and completes with false once.
        let startedGate = AsyncGate()
        let releaseGate = AsyncGate()
        let finishedGate = AsyncGate()
        let observedCancelled = OSAllocatedUnfairLock(initialState: false)
        performer.processingHandler = { _, isCancelled in
            startedGate.open()
            await releaseGate.wait()
            defer { finishedGate.open() }
            if isCancelled() {
                observedCancelled.withLock { $0 = true }
                return BackgroundSyncPassResult(cancelled: true, hasMoreWork: true)
            }
            return BackgroundSyncPassResult()
        }

        let expiringHandle = scheduler.fire(identifier: BackgroundSyncIdentifiers.processing, kind: .processing)
        await startedGate.wait()
        expiringHandle.triggerExpiration()
        #expect(await expiringHandle.waitForCompletion() == false)
        releaseGate.open()
        await finishedGate.wait()

        #expect(observedCancelled.withLock { $0 } == true)
        #expect(expiringHandle.completionResults == [false])
        #expect(scheduler.submitted.map(\.kind) == [.processing])
    }

    // MARK: - 5. Storage-Level Anti-Rebuild, Bounded Batching, and Pending Work Detection

    @Test
    func `background incremental reconcile never triggers a full index rebuild`() async throws {
        try await DataAreaSandbox.withAsync("bg-no-full-rebuild") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
            let area = setup.area
            let baseMs: Int64 = 1_766_000_000_000

            _ = try ConversationIndexTests.writeConversation(
                id: "conv-bg-1",
                title: "Existing Chat",
                messages: [("m1", "user", "Hello")],
                creationMs: baseMs,
                root: area.conversationsURL,
            )

            // Fresh index has `needsFullRebuild == true`.
            let index = try ConversationIndex(
                fileURL: ConversationIndex.defaultFileURL(for: area),
                rootIdentity: area.identity,
            )
            defer { index.close() }
            #expect(index.needsFullRebuild == true)
            let initialRebuildCount = index.rebuildCount

            let requestedDownloads = OSAllocatedUnfairLock<[URL]>(initialState: [])
            let reconciler = ConversationIndexReconciler(
                area: area,
                index: index,
                scanner: LocalDirectoryPackageScanner(area: area),
            )
            let result = await reconciler.reconcileIncrementalBounded(
                maxPackagesToParse: 10,
                maxDownloadRequests: 10,
                requestDownload: { url in requestedDownloads.withLock { $0.append(url) } },
            )

            #expect(result.skippedNeedsFullRebuild == true)
            #expect(result.parsedCount == 0)
            #expect(result.downloadRequestsIssued == 0)
            #expect(index.needsFullRebuild == true)
            #expect(index.rebuildCount == initialRebuildCount)
            #expect(try index.allEntries().isEmpty)
            #expect(requestedDownloads.withLock { $0.isEmpty })
        }
    }

    @Test
    func `background incremental reconcile skips unchanged packages, enforces batch bounds, and obeys cancellation`() async throws {
        try await DataAreaSandbox.withAsync("bg-incremental-bounded") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
            let area = setup.area
            let baseMs: Int64 = 1_766_000_000_000

            // Seed 2 initial conversations and warm the index.
            for idx in 0 ..< 2 {
                _ = try ConversationIndexTests.writeConversation(
                    id: "warm-\(idx)",
                    title: "Warm \(idx)",
                    messages: [("m-\(idx)", "user", "Warm text \(idx)")],
                    creationMs: baseMs + Int64(idx * 10_000),
                    root: area.conversationsURL,
                )
            }

            let index = try ConversationIndex(
                fileURL: ConversationIndex.defaultFileURL(for: area),
                rootIdentity: area.identity,
            )
            defer { index.close() }

            let reconciler = ConversationIndexReconciler(
                area: area,
                index: index,
                scanner: LocalDirectoryPackageScanner(area: area),
            )
            let warmStats = reconciler.reconcileNow(progressive: false)
            #expect(warmStats.parsedCount == 2)
            #expect(index.needsFullRebuild == false)
            let warmRebuildCount = index.rebuildCount

            // Add 3 new downloaded conversations and 5 undownloaded `.icloud` placeholders.
            for idx in 0 ..< 3 {
                _ = try ConversationIndexTests.writeConversation(
                    id: "new-\(idx)",
                    title: "New \(idx)",
                    messages: [("nm-\(idx)", "user", "New text \(idx)")],
                    creationMs: baseMs + Int64((10 + idx) * 10_000),
                    root: area.conversationsURL,
                )
            }
            var placeholderPaths: [String] = []
            for idx in 0 ..< 5 {
                let ts = baseMs + Int64((20 + idx) * 10_000)
                let relPath = ConversationPackage.relativePath(conversationId: "undl-\(idx)", creationMilliseconds: ts)
                placeholderPaths.append(relPath)
                let pkgURL = area.conversationsURL.appendingPathComponent(relPath, isDirectory: true)
                try FileManager.default.createDirectory(at: pkgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let placeholder = pkgURL.deletingLastPathComponent()
                    .appendingPathComponent(DataAreaItems.placeholderName(for: pkgURL.lastPathComponent), isDirectory: false)
                try Data().write(to: placeholder)
            }

            let requestedDownloads = OSAllocatedUnfairLock<[URL]>(initialState: [])
            let result = await reconciler.reconcileIncrementalBounded(
                maxPackagesToParse: 2,
                maxDownloadRequests: 3,
                requestDownload: { url in requestedDownloads.withLock { $0.append(url) } },
            )

            #expect(result.skippedNeedsFullRebuild == false)
            #expect(result.cancelled == false)
            #expect(result.skippedUnchangedCount == 2)
            #expect(result.parsedCount == 2)
            #expect(result.hasMorePackagesToParse == true)
            #expect(result.newlyDiscoveredUndownloadedCount == 5)
            #expect(result.totalUndownloadedCount == 5)
            #expect(result.downloadRequestsIssued == 3)
            #expect(result.hasMoreUndownloaded == true)
            #expect(result.hasMoreWork == true)
            #expect(index.rebuildCount == warmRebuildCount)

            // Verify newest-first ordering of bounded download requests.
            let requestedNames = requestedDownloads.withLock { $0.map(\.lastPathComponent) }
            #expect(requestedNames.count == 3)
            let expectedNewestThree = placeholderPaths.reversed().prefix(3).map { URL(fileURLWithPath: $0).lastPathComponent }
            #expect(requestedNames == expectedNewestThree)

            // Verify no polling requester was started in the background.
            #expect(ConversationDownloadRequester.existing(for: area) == nil)

            // Verify cooperative cancellation halts mid-download batch.
            let cancelledDownloads = OSAllocatedUnfairLock<[URL]>(initialState: [])
            let cancelFlag = OSAllocatedUnfairLock(initialState: false)
            let cancelledResult = await reconciler.reconcileIncrementalBounded(
                maxPackagesToParse: 10,
                maxDownloadRequests: 5,
                shouldCancel: { cancelFlag.withLock { $0 } },
                requestDownload: { url in
                    cancelledDownloads.withLock { $0.append(url) }
                    cancelFlag.withLock { $0 = true }
                },
            )
            #expect(cancelledResult.cancelled == true)
            #expect(cancelledDownloads.withLock { $0.count } == 1)
        }
    }

    @Test
    func `small file background download helper enforces bounded batch limit and cancellation`() throws {
        try DataAreaSandbox.with("bg-small-files-bounded") { sandbox in
            let requested = OSAllocatedUnfairLock<[URL]>(initialState: [])
            let root = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
            let area = ICloudDataArea(
                rootURL: root,
                identity: DataAreaChooser.identity(token: DataAreaSandbox.tokenA),
                versions: FakeVersionProvider(),
                download: { url in requested.withLock { $0.append(url) } },
            )
            sandbox.register(area)
            try FileManager.default.createDirectory(at: area.modelsURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: area.deletedURL, withIntermediateDirectories: true)

            for idx in 0 ..< 4 {
                let placeholder = area.modelsURL.appendingPathComponent(
                    DataAreaItems.placeholderName(for: "model-\(idx).fdmodel"),
                    isDirectory: false,
                )
                try Data().write(to: placeholder)
            }
            let markerPlaceholder = area.deletedURL.appendingPathComponent(
                DataAreaItems.placeholderName(for: "gone-1.fdmodel"),
                isDirectory: false,
            )
            try Data().write(to: markerPlaceholder)

            let bounded = SmallFileStore.requestBoundedDownloads(in: area, limit: 2)
            #expect(bounded.totalUndownloadedCount == 5)
            #expect(bounded.downloadRequestsIssued == 2)
            #expect(bounded.hasMoreUndownloaded == true)
            #expect(bounded.cancelled == false)
            #expect(requested.withLock { $0.count } == 2)

            let cancelled = SmallFileStore.requestBoundedDownloads(in: area, limit: 5, shouldCancel: { true })
            #expect(cancelled.cancelled == true)
            #expect(cancelled.downloadRequestsIssued == 0)
            #expect(requested.withLock { $0.count } == 2)
        }
    }

    @Test
    func `DataAreaQueue tracks pending work accurately while busy vs idle`() async {
        let queue = DataAreaQueue(label: "wiki.qaq.flowdown.tests.bg-pending")
        #expect(queue.hasPendingWork == false)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        queue.enqueue {
            entered.signal()
            release.wait()
        }
        entered.wait()
        #expect(queue.hasPendingWork == true)

        release.signal()
        // A counter lowered only after the caller wakes is stale for an instant, so one round rarely sees it.
        var staleAfterPerform = 0
        var staleAfterRun = 0
        for _ in 0 ..< 20000 {
            _ = try? await queue.perform {}
            if queue.hasPendingWork { staleAfterPerform += 1 }
            try? queue.run {}
            if queue.hasPendingWork { staleAfterRun += 1 }
        }
        #expect(staleAfterPerform == 0)
        #expect(staleAfterRun == 0)
    }

    @Test
    func `ConversationDownloadRequester pauses auto-tick when backgrounded and reports queued work`() async {
        final class SlowDownloads: UbiquitousDownloading, @unchecked Sendable {
            let started = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let requests = OSAllocatedUnfairLock<Int>(initialState: 0)

            func downloadStatus(of _: URL) -> UbiquitousDownloadStatus {
                UbiquitousDownloadStatus(item: .notDownloaded)
            }

            func startDownloading(_: URL) throws {
                let count = requests.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    started.signal()
                    release.wait()
                }
            }
        }

        let downloads = SlowDownloads()
        var config = ConversationDownloadRequester.Configuration()
        config.tickInterval = 0.05
        config.rerequestInterval = 0.05
        let requester = ConversationDownloadRequester(
            downloads: downloads,
            configuration: config,
            autoTick: true,
            label: "wiki.qaq.flowdown.tests.bg-downloads",
        )
        defer { requester.cancelBackground() }

        let packageURL = URL(fileURLWithPath: "/tmp/2026-12/2026-12-22/10-00-00-abcd1234.fdconv")
        #expect(requester.hasQueuedWork == false)

        requester.setBackgroundAutoTickPaused(true)
        requester.enqueueBackground([packageURL])
        downloads.started.wait()
        #expect(requester.hasQueuedWork == true)

        downloads.release.signal()
        await requester.waitUntilIdleAsync()
        #expect(requester.hasQueuedWork == false)

        // While auto-tick is paused, no additional periodic retries fire automatically and nextWakeupDate is nil.
        #expect(requester.nextWakeupDate() == nil)
        let countAfterInitial = downloads.requests.withLock { $0 }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(downloads.requests.withLock { $0 } == countAfterInitial)

        // Resuming on foreground reschedules due retries cleanly.
        requester.setBackgroundAutoTickPaused(false)
        #expect(requester.nextWakeupDate() != nil)
        for _ in 0 ..< 40 where downloads.requests.withLock({ $0 }) <= countAfterInitial {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let countAfterResume = downloads.requests.withLock { $0 }
        #expect(countAfterResume > countAfterInitial)

        // Pausing again cancels the already-scheduled deadline timer (zero background wakeups).
        requester.setBackgroundAutoTickPaused(true)
        await requester.waitUntilIdleAsync()
        #expect(requester.nextWakeupDate() == nil)
        let countAfterSecondPause = downloads.requests.withLock { $0 }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(downloads.requests.withLock { $0 } == countAfterSecondPause)
    }

    @Test
    func `background incremental reconcile never triggers downloads for broken or duplicate packageProblem rows`() async throws {
        try await DataAreaSandbox.withAsync("bg-no-problem-downloads") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
            let area = setup.area
            let baseMs: Int64 = 1_766_000_000_000

            // 1. Healthy conversation + a duplicate package copy of the same conversation.
            let original = try ConversationIndexTests.writeConversation(
                id: "conv-dup-1",
                title: "Original",
                messages: [("m1", "user", "Hello"), ("m2", "assistant", "Hi")],
                creationMs: baseMs,
                root: area.conversationsURL,
            )
            let dupCopy = original.deletingLastPathComponent().appendingPathComponent("Copy.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: original, to: dupCopy)

            // 2. Broken / unreadable package (corrupt jsonl).
            let broken = try ConversationIndexTests.writeConversation(
                id: "conv-broken-1",
                title: "Broken",
                messages: [("m1", "user", "Hi")],
                creationMs: baseMs + 10_000,
                root: area.conversationsURL,
            )
            try Data("not valid jsonl\n".utf8).write(to: ConversationPackage.jsonlURL(package: broken), options: .atomic)

            let index = try ConversationIndex(
                fileURL: ConversationIndex.defaultFileURL(for: area),
                rootIdentity: area.identity,
            )
            defer { index.close() }

            let reconciler = ConversationIndexReconciler(
                area: area,
                index: index,
                scanner: LocalDirectoryPackageScanner(area: area),
            )
            _ = reconciler.reconcileNow(progressive: false)
            let entries = try index.allEntries()
            #expect(entries.contains { $0.problem == .unreadable })
            #expect(entries.contains { $0.problem == .duplicate })

            // Bounded incremental background pass must skip unchanged broken & duplicate rows without requesting downloads.
            let requestedDownloads = OSAllocatedUnfairLock<[URL]>(initialState: [])
            let result = await reconciler.reconcileIncrementalBounded(
                maxPackagesToParse: 5,
                maxDownloadRequests: 10,
                requestDownload: { url in requestedDownloads.withLock { $0.append(url) } },
            )
            #expect(result.skippedNeedsFullRebuild == false)
            #expect(result.parsedCount == 0)
            #expect(result.skippedUnchangedCount == 3)
            #expect(result.totalUndownloadedCount == 0)
            #expect(result.downloadRequestsIssued == 0)
            #expect(result.hasMoreWork == false)
            #expect(requestedDownloads.withLock { $0.isEmpty })
        }
    }

    @Test
    func `background processing skips legacy history pull while waiting for person on exhausted blocked items`() async throws {
        final class FakeLegacyPuller: LegacyCloudKitPulling, @unchecked Sendable {
            let calls = OSAllocatedUnfairLock<Int>(initialState: 0)
            func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
                calls.withLock { $0 += 1 }
                return .completed(LegacyPullDelta())
            }
        }

        let origSync = SyncSettings.isSyncEnabled
        let origPullerFactory = DataAreaMigrationCoordinator.shared.cloudPullerFactory
        await DataAreaMigrationCoordinator.shared.resetForTesting()
        await ConversationManager.shared.files.resetAndStopReconciler()
        await SmallFilesCoordinator.shared.deactivate()
        FDConvDataArea.resetForTesting()

        do {
            try await DataAreaSandbox.withAsync("bg-legacy-waiting-person") { sandbox in
                let setup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
                let area = setup.area
                SyncSettings.setSyncEnabled(true)

                let stateURL = MigrationStateStore.fileURL(for: area)
                let blockedKey = MigrationState.failureKey(kind: .conversation, id: "blocked-conv-1")
                var migrationState = MigrationState()
                migrationState.targetAreaIdentity = area.identity
                migrationState.smallFilesCompleted = true
                migrationState.conversationsCompleted = true
                migrationState.pendingLegacyCloudPull = true
                migrationState.legacyPullCompletedOnce = false
                migrationState.legacyPullBlockedItems = [blockedKey]
                migrationState.failedItems[blockedKey] = MigrationFailureRecord(
                    kind: .conversation,
                    id: "blocked-conv-1",
                    title: "Blocked",
                    attempts: DataAreaMigrationOrchestrator.defaultMaxAutoRetryAttempts,
                    lastError: "disk full",
                    lastAttemptMs: 1_766_000_000_000,
                )
                try MigrationStateStore.write(migrationState, to: stateURL)

                let puller = FakeLegacyPuller()
                DataAreaMigrationCoordinator.shared.cloudPullerFactory = { puller }

                let outcome = await DataAreaMigrationCoordinator.shared.advanceLegacyHistoryPullInBackground(
                    for: area,
                    timeout: 10,
                )
                #expect(outcome == .notNeeded)
                #expect(puller.calls.withLock { $0 } == 0)
            }
        } catch {
            await DataAreaMigrationCoordinator.shared.resetForTesting()
            SyncSettings.setSyncEnabled(origSync)
            DataAreaMigrationCoordinator.shared.cloudPullerFactory = origPullerFactory
            FDConvDataArea.resetForTesting()
            throw error
        }

        await DataAreaMigrationCoordinator.shared.resetForTesting()
        SyncSettings.setSyncEnabled(origSync)
        DataAreaMigrationCoordinator.shared.cloudPullerFactory = origPullerFactory
        FDConvDataArea.resetForTesting()
    }

    @Test
    func `background processing advances pending legacy history pull and stops once completed`() async throws {
        final class FakeLegacyPuller: LegacyCloudKitPulling, @unchecked Sendable {
            let calls = OSAllocatedUnfairLock<Int>(initialState: 0)
            func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
                calls.withLock { $0 += 1 }
                return .completed(LegacyPullDelta())
            }
        }

        let origSync = SyncSettings.isSyncEnabled
        let origPullerFactory = DataAreaMigrationCoordinator.shared.cloudPullerFactory
        await DataAreaMigrationCoordinator.shared.resetForTesting()
        await ConversationManager.shared.files.resetAndStopReconciler()
        await SmallFilesCoordinator.shared.deactivate()
        FDConvDataArea.resetForTesting()

        do {
            try await DataAreaSandbox.withAsync("bg-legacy-pull") { sandbox in
                let setup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
                let area = setup.area
                SyncSettings.setSyncEnabled(true)

                let stateURL = MigrationStateStore.fileURL(for: area)
                var migrationState = MigrationState()
                migrationState.targetAreaIdentity = area.identity
                migrationState.smallFilesCompleted = true
                migrationState.conversationsCompleted = true
                migrationState.pendingLegacyCloudPull = true
                migrationState.legacyPullCompletedOnce = false
                try MigrationStateStore.write(migrationState, to: stateURL)

                let puller = FakeLegacyPuller()
                DataAreaMigrationCoordinator.shared.cloudPullerFactory = { puller }

                let first = await DataAreaMigrationCoordinator.shared.advanceLegacyHistoryPullInBackground(
                    for: area,
                    timeout: 10,
                )
                #expect(first == .completed)
                #expect(puller.calls.withLock { $0 } == 1)

                let updated = MigrationStateStore.read(from: stateURL)
                #expect(updated.pendingLegacyCloudPull == false)
                #expect(updated.legacyPullCompletedOnce == true)

                let second = await DataAreaMigrationCoordinator.shared.advanceLegacyHistoryPullInBackground(
                    for: area,
                    timeout: 10,
                )
                #expect(second == .notNeeded)
                #expect(puller.calls.withLock { $0 } == 1)
            }
        } catch {
            await DataAreaMigrationCoordinator.shared.resetForTesting()
            SyncSettings.setSyncEnabled(origSync)
            DataAreaMigrationCoordinator.shared.cloudPullerFactory = origPullerFactory
            FDConvDataArea.resetForTesting()
            throw error
        }

        await DataAreaMigrationCoordinator.shared.resetForTesting()
        SyncSettings.setSyncEnabled(origSync)
        DataAreaMigrationCoordinator.shared.cloudPullerFactory = origPullerFactory
        FDConvDataArea.resetForTesting()
    }
}
