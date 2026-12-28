import Combine
import Foundation
import os
import Storage
import UIKit

/// Coordinates FlowDown 6.0 small-file storage (`Models/*.fdmodel`, `MCP/*.fdmcp`, `Templates/*.fdtemplate`,
/// `ManagedModels/*.fdmm`, `Deleted/<id>.<ext>`) and live iCloud Keychain secret refreshes across `ModelManager`,
/// `MCPService`, `ChatTemplateManager`, and `SubscriptionAccountStore` (step 3, commit 5; mapping sections 1, 2.4, 2.6, 2.7,
/// 2.13, 3, 4).
///
/// - Never blocks the main thread: launch opens the data area off-main, loads all small-file folders off-main
///   (immediately requesting background downloads for not-downloaded small files), and watches for foreign changes via
///   `SmallFileScanner` (whose `NSFilePresenter`s register strictly off-main through `DataAreaFilePresenterRegistry`).
/// - On app foreground (`willEnterForegroundNotification` / `didBecomeActiveNotification`), triggers live Keychain
///   re-checks in `ModelManager` and `MCPService` so secrets delivered late by iCloud Keychain clear missing-key
///   notices automatically with zero user action.
final class SmallFilesCoordinator: @unchecked Sendable {
    static let shared = SmallFilesCoordinator()

    private struct State {
        var activeArea: (any DataArea)?
        var scanner: (any SmallFileScanner)?
        var generation = 0
        var isInitialLaunchLoadInFlight = false
        var isActivationInFlight = false
        var foregroundObservers: [NSObjectProtocol] = []
        var lastForegroundRefreshAt: Date?
        var darwinObserver: FileProviderDarwinNotify.Observer?
        var cloudModelsObserver: AnyCancellable?
        var subscriptionModelsObserver: AnyCancellable?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private static let scannerFactoryLock = OSAllocatedUnfairLock<(@Sendable (any DataArea) -> any SmallFileScanner)?>(initialState: nil)

    /// Optional test factory supplying a custom `SmallFileScanner` (mirroring `ConversationManager.makePackageScanner`).
    static var makeScanner: (@Sendable (any DataArea) -> any SmallFileScanner)? {
        get { scannerFactoryLock.withLock { $0 } }
        set { scannerFactoryLock.withLock { $0 = newValue } }
    }

    /// Currently attached data area, if any (and still registered in `DataAreaRegistry`).
    var activeArea: (any DataArea)? {
        let area = state.withLockUnchecked { $0.activeArea }
        guard let area, DataAreaRegistry.area(containing: area.rootURL) === area else { return nil }
        return area
    }

    private init() {}

    /// Starts off-main loading and live watching at app launch (returns immediately).
    func startAtLaunch() {
        installForegroundObserversIfNeeded()
        let token = state.withLockUnchecked { s -> Int in
            s.generation += 1
            s.isInitialLaunchLoadInFlight = true
            return s.generation
        }
        let prepare = ConversationManager.prepareDataAreaAtLaunch
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do { try prepare() } catch {
                Logger.app.errorFile("[SmallFiles] cannot open data area at launch: \(error.logCode)")
            }
            guard let self, isCurrentGeneration(token) else {
                self?.finishInitialLaunchLoad(generation: token)
                return
            }
            guard let root = try? FDConvSession.packageRoot(), let area = DataAreaRegistry.area(containing: root) else {
                finishInitialLaunchLoad(generation: token)
                return
            }
            attachOnBackground(area: area, customScanner: nil, generation: token) { [weak self] in
                self?.finishInitialLaunchLoad(generation: token)
            }
        }
    }

    /// Waits cooperatively until the requested small-file kinds have finished their initial off-main load on cold
    /// launch (for example, background App Intents / Shortcuts), bounded by `timeout`.
    /// Calls `checkReady` on every iteration so callers can abort immediately on first-upgrade confirmation or reset.
    func waitForInitialLoad(
        kinds: Set<SmallFileKind>,
        timeout: Duration = .seconds(10),
        checkReady: (@Sendable () throws -> Void)? = nil,
    ) async throws {
        guard !kinds.isEmpty else { return }
        try Task.checkCancellation()
        try checkReady?()
        if areKindsLoaded(kinds) { return }
        let deadline = ContinuousClock.now + timeout
        while !areKindsLoaded(kinds) {
            try Task.checkCancellation()
            try checkReady?()
            let shouldWait = state.withLockUnchecked { s -> Bool in
                s.isInitialLaunchLoadInFlight
                    || s.isActivationInFlight
                    || FDConvSession.rootState() == .opening
                    || DataAreaMigrationCoordinator.shared.isLaunchPipelineInFlight
            }
            guard shouldWait else { return }
            let now = ContinuousClock.now
            guard now < deadline else { return }
            let remaining = now.duration(to: deadline)
            let step = remaining < .milliseconds(25) ? remaining : .milliseconds(25)
            try await Task.sleep(for: step)
        }
        try Task.checkCancellation()
        try checkReady?()
    }

    private func areKindsLoaded(_ kinds: Set<SmallFileKind>) -> Bool {
        for kind in kinds {
            switch kind {
            case .model:
                if !ModelManager.shared.cloudDataArea.hasCompletedInitialLoad { return false }
            case .managedModel:
                if !SubscriptionAccountStore.shared.hasLoaded { return false }
            case .template:
                if !ChatTemplateManager.shared.templateDataArea.hasCompletedInitialLoad { return false }
            case .mcp:
                break
            }
        }
        return true
    }

    private func finishInitialLaunchLoad(generation token: Int) {
        state.withLockUnchecked { s in
            if s.generation == token {
                s.isInitialLaunchLoadInFlight = false
            }
        }
    }

    /// Activates small-file storage against `area` (for tests and future commit-6 root switching), awaiting the
    /// initial off-main load and main-thread adoption across all managers.
    func activate(
        area: any DataArea,
        secretStore: SecretStore? = nil,
        scanner customScanner: (any SmallFileScanner)? = nil,
    ) async {
        installForegroundObserversIfNeeded()
        let previousScanner = state.withLockUnchecked { s -> (any SmallFileScanner)? in
            s.generation += 1
            s.isInitialLaunchLoadInFlight = false
            s.isActivationInFlight = true
            let old = s.scanner
            s.scanner = nil
            s.activeArea = nil
            return old
        }
        await previousScanner?.stopAndWaitAsync()

        if let secretStore {
            ModelManager.shared.secretStore = secretStore
            MCPService.shared.secretStore = secretStore
        }

        let token = state.withLockUnchecked { s -> Int in
            s.generation += 1
            s.isActivationInFlight = true
            return s.generation
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                attachOnBackground(area: area, customScanner: customScanner, generation: token) { [weak self] in
                    self?.state.withLockUnchecked { s in
                        if s.generation == token { s.isActivationInFlight = false }
                    }
                    continuation.resume()
                }
            }
        }
    }

    /// Stops watching, drains all pending off-main small-file writes, and clears the managers' data-area caches.
    func deactivate() async {
        let previousScanner = state.withLockUnchecked { s -> (any SmallFileScanner)? in
            s.generation += 1
            s.isInitialLaunchLoadInFlight = false
            s.isActivationInFlight = false
            let old = s.scanner
            s.scanner = nil
            s.activeArea = nil
            return old
        }
        await previousScanner?.stopAndWaitAsync()
        await waitForPendingWrites()
        await MainActor.run {
            ModelManager.shared.resetDataAreaState()
            MCPService.shared.resetDataAreaState()
            ChatTemplateManager.shared.resetDataAreaState()
            SubscriptionAccountStore.shared.resetDataAreaState()
        }
    }

    /// Awaits every enqueued small-file read/write/delete across all kinds without blocking the caller's thread.
    func waitForPendingWrites() async {
        for kind in SmallFileKind.allCases {
            _ = try? await DataAreaQueue.smallFiles(kind).perform {}
        }
    }

    /// Forces an off-main reload of `kinds` from the active data area and awaits main-thread adoption.
    func reloadNow(kinds: Set<SmallFileKind> = Set(SmallFileKind.allCases)) async {
        guard !kinds.isEmpty, let area = activeArea else { return }
        let token = state.withLockUnchecked { $0.generation }
        await withCheckedContinuation { continuation in
            reload(kinds: kinds, in: area, generation: token) {
                continuation.resume()
            }
        }
    }

    /// Checks whether any previously tracked undownloaded small files have finished downloading and reloads only
    /// those affected kinds so background wakes avoid unnecessary reloads.
    @discardableResult
    func reloadNewlyDownloadedKinds(in area: any DataArea) async -> Set<SmallFileKind> {
        let trackedByKind: [SmallFileKind: [String]] = await MainActor.run {
            [
                .model: ModelManager.shared.cloudDataArea.downloadingFiles,
                .mcp: MCPService.shared.mcpDataArea.downloadingFiles,
                .template: ChatTemplateManager.shared.templateDataArea.downloadingFiles,
                .managedModel: SubscriptionAccountStore.shared.downloadingFiles,
            ]
        }
        var arrivedKinds: Set<SmallFileKind> = []
        DataAreaItems.withoutMaterializing {
            for (kind, fileNames) in trackedByKind where !fileNames.isEmpty {
                let folder = kind.folderURL(in: area)
                for fileName in fileNames {
                    let url = folder.appendingPathComponent(fileName, isDirectory: false)
                    if area.status(of: url) == .downloaded {
                        arrivedKinds.insert(kind)
                        break
                    }
                }
            }
        }
        if !arrivedKinds.isEmpty {
            await reloadNow(kinds: arrivedKinds)
        }
        return arrivedKinds
    }

    /// Triggers live Keychain checks and background rescan when returning to the foreground (Ato question 1 item 1).
    /// OS notification observers pass `coalesce: true` so back-to-back `willEnterForeground` + `didBecomeActive`
    /// notifications never trigger duplicate full small-file + Keychain reloads.
    func handleForeground(coalesce: Bool = false) {
        FilesRequestRunner.shared.wake()
        let shouldRun = state.withLockUnchecked { s -> Bool in
            let now = Date()
            if coalesce, let last = s.lastForegroundRefreshAt, now.timeIntervalSince(last) < 1.0 {
                return false
            }
            s.lastForegroundRefreshAt = now
            return true
        }
        guard shouldRun else { return }
        let (area, token) = state.withLockUnchecked { ($0.activeArea, $0.generation) }
        guard let area else {
            DispatchQueue.main.async {
                ModelManager.shared.refreshSecretsOnForeground()
                MCPService.shared.refreshSecretsOnForeground()
            }
            return
        }
        reload(kinds: Set(SmallFileKind.allCases), in: area, generation: token, onlyIfChanged: true, completion: {})
    }

    /// Triggered when `FlowDownFileProvider` notifies the app of an external change in Files: wakes pending iCloud
    /// requests and reloads cloud and subscription models incrementally without touching MCP servers or templates.
    func handleFileProviderExternalChange() {
        FilesRequestRunner.shared.wake()
        let scanner = state.withLockUnchecked { $0.scanner }
        guard let scanner else { return }
        Logger.app.infoFile("[SmallFiles] external File Provider change detected; reloading cloud and subscription models")
        scanner.triggerScan(kinds: [.model, .managedModel])
    }

    /// Replaces the active Darwin notification observer (tests).
    func reinstallFileProviderDarwinObserverForTesting(name: String) {
        let old = state.withLockUnchecked { s -> FileProviderDarwinNotify.Observer? in
            let previous = s.darwinObserver
            s.darwinObserver = FileProviderDarwinNotify.Observer(name: name) { [weak self] in
                self?.handleFileProviderExternalChange()
            }
            return previous
        }
        old?.invalidate()
    }

    // MARK: Internal

    private func isCurrentGeneration(_ token: Int) -> Bool {
        state.withLockUnchecked { $0.generation == token }
    }

    private func installForegroundObserversIfNeeded() {
        state.withLockUnchecked { s in
            if s.foregroundObservers.isEmpty {
                let center = NotificationCenter.default
                let names: [Notification.Name] = [
                    UIApplication.willEnterForegroundNotification,
                    UIApplication.didBecomeActiveNotification,
                ]
                s.foregroundObservers = names.map { name in
                    center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                        self?.handleForeground(coalesce: true)
                    }
                }
            }
            if s.darwinObserver == nil {
                s.darwinObserver = FileProviderDarwinNotify.Observer { [weak self] in
                    self?.handleFileProviderExternalChange()
                }
            }
            #if !targetEnvironment(macCatalyst)
                if s.cloudModelsObserver == nil {
                    s.cloudModelsObserver = ModelManager.shared.cloudModels
                        .dropFirst()
                        .debounce(for: .milliseconds(150), scheduler: DispatchQueue.global(qos: .utility))
                        .sink { _ in
                            FilesCopyKeeper.shared.changed(models: true)
                            FilesRequestRunner.shared.wake()
                            DataAreaQueue.smallFiles(.model).enqueue {
                                SharedFilesDomain.signalCloudModelChanges()
                            }
                        }
                }
                if s.subscriptionModelsObserver == nil {
                    s.subscriptionModelsObserver = SubscriptionAccountStore.shared.accounts
                        .dropFirst()
                        .map { _ in () }
                        .merge(with: SubscriptionAccountStore.shared.removals.map { _ in () })
                        .debounce(for: .milliseconds(150), scheduler: DispatchQueue.global(qos: .utility))
                        .sink { _ in
                            FilesRequestRunner.shared.wake()
                            DataAreaQueue.smallFiles(.managedModel).enqueue {
                                FilesCopyKeeper.shared.changed(subscriptionModels: true)
                                SharedFilesDomain.signalSubscriptionModelChanges()
                            }
                        }
                }
            #endif
        }
    }

    private func attachOnBackground(
        area: any DataArea,
        customScanner: (any SmallFileScanner)?,
        generation token: Int,
        completion: @escaping @Sendable () -> Void,
    ) {
        guard isCurrentGeneration(token) else {
            completion()
            return
        }
        let scanner = customScanner ?? Self.makeScanner?(area) ?? SmallFileScanners.make(for: area)
        let previousScanner = state.withLockUnchecked { s -> (any SmallFileScanner)? in
            guard s.generation == token else { return nil }
            let old = s.scanner
            s.activeArea = area
            s.scanner = scanner
            return old
        }
        previousScanner?.stop()

        reload(kinds: Set(SmallFileKind.allCases), in: area, generation: token) { [weak self] in
            if let self, isCurrentGeneration(token) {
                scanner.start { [weak self] changedKinds in
                    guard let self, isCurrentGeneration(token) else { return }
                    reload(kinds: changedKinds, in: area, generation: token, completion: {})
                }
            }
            completion()
        }
    }

    private func reload(
        kinds: Set<SmallFileKind>,
        in area: any DataArea,
        generation token: Int,
        onlyIfChanged: Bool = false,
        completion: @escaping @Sendable () -> Void,
    ) {
        let group = DispatchGroup()

        if kinds.contains(.model) {
            group.enter()
            DataAreaQueue.smallFiles(.model).enqueue { [weak self] in
                guard let self, isCurrentGeneration(token), DataAreaRegistry.area(containing: area.rootURL) === area else {
                    group.leave()
                    return
                }
                let result = SmallFileStore.loadAll(CloudModelFile.self, in: area)
                if onlyIfChanged, ModelManager.shared.shows(result, for: area) { return group.leave() }
                DispatchQueue.main.async {
                    if self.isCurrentGeneration(token) {
                        ModelManager.shared.adoptDataAreaLoad(result, for: area)
                    }
                    group.leave()
                }
            }
        }

        if kinds.contains(.mcp) {
            group.enter()
            DataAreaQueue.smallFiles(.mcp).enqueue { [weak self] in
                guard let self, isCurrentGeneration(token), DataAreaRegistry.area(containing: area.rootURL) === area else {
                    group.leave()
                    return
                }
                let result = SmallFileStore.loadAll(MCPServerFile.self, in: area)
                if onlyIfChanged, MCPService.shared.shows(result, for: area) { return group.leave() }
                DispatchQueue.main.async {
                    if self.isCurrentGeneration(token) {
                        MCPService.shared.adoptDataAreaLoad(result, for: area)
                    }
                    group.leave()
                }
            }
        }

        if kinds.contains(.template) {
            group.enter()
            DataAreaQueue.smallFiles(.template).enqueue { [weak self] in
                guard let self, isCurrentGeneration(token), DataAreaRegistry.area(containing: area.rootURL) === area else {
                    group.leave()
                    return
                }
                let result = SmallFileStore.loadAll(ChatTemplateFile.self, in: area)
                DispatchQueue.main.async {
                    if self.isCurrentGeneration(token) {
                        ChatTemplateManager.shared.adoptDataAreaLoad(result, for: area)
                    }
                    group.leave()
                }
            }
        }

        if kinds.contains(.managedModel) {
            group.enter()
            DataAreaQueue.smallFiles(.managedModel).enqueue { [weak self] in
                guard let self, isCurrentGeneration(token), DataAreaRegistry.area(containing: area.rootURL) === area else {
                    group.leave()
                    return
                }
                let result = SmallFileStore.loadAll(ManagedModelFile.self, in: area)
                DispatchQueue.main.async {
                    if self.isCurrentGeneration(token) {
                        SubscriptionAccountStore.shared.adoptDataAreaLoad(result, for: area)
                    }
                    group.leave()
                }
            }
        }

        group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
            completion()
        }
    }
}
