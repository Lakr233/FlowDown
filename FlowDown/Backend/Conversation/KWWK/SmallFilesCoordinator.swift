import Foundation
import os
import Storage
import UIKit

/// Coordinates FlowDown 6.0 small-file storage (`Models/*.fdmodel`, `MCP/*.fdmcp`, `Templates/*.fdtemplate`,
/// `Deleted/<id>.<ext>`) and live iCloud Keychain secret refreshes across `ModelManager`, `MCPService`, and
/// `ChatTemplateManager` (step 3, commit 5; mapping sections 1, 2.4, 2.6, 2.7, 2.13, 3, 4).
///
/// - Never blocks the main thread: launch opens the data area off-main, loads all three small-file folders off-main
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
        var foregroundObservers: [NSObjectProtocol] = []
        var lastForegroundRefreshAt: Date?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let scannerFactoryLock = OSAllocatedUnfairLock<(@Sendable (any DataArea) -> any SmallFileScanner)?>(initialState: nil)

    /// Optional test factory supplying a custom `SmallFileScanner` (mirroring `ConversationManager.makePackageScanner`).
    static var makeScanner: (@Sendable (any DataArea) -> any SmallFileScanner)? {
        get { scannerFactoryLock.withLock { $0 } }
        set { scannerFactoryLock.withLock { $0 = newValue } }
    }

    /// Currently attached data area, if any (and still registered in `DataAreaRegistry`).
    var activeArea: (any DataArea)? {
        let area = state.withLock { $0.activeArea }
        guard let area, DataAreaRegistry.area(containing: area.rootURL) === area else { return nil }
        return area
    }

    private init() {}

    /// Starts off-main loading and live watching at app launch (returns immediately).
    func startAtLaunch() {
        installForegroundObserversIfNeeded()
        let token = state.withLock { s -> Int in
            s.generation += 1
            return s.generation
        }
        let prepare = ConversationManager.prepareDataAreaAtLaunch
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do { try prepare() } catch {
                Logger.app.errorFile("[SmallFiles] cannot open data area at launch: \(error)")
            }
            guard let self, isCurrentGeneration(token) else { return }
            guard let root = try? FDConvSession.packageRoot(), let area = DataAreaRegistry.area(containing: root) else {
                return
            }
            attachOnBackground(area: area, customScanner: nil, generation: token) {}
        }
    }

    /// Activates small-file storage against `area` (for tests and future commit-6 root switching), awaiting the
    /// initial off-main load and main-thread adoption across all three managers.
    func activate(
        area: any DataArea,
        secretStore: SecretStore? = nil,
        scanner customScanner: (any SmallFileScanner)? = nil,
    ) async {
        installForegroundObserversIfNeeded()
        let previousScanner = state.withLock { s -> (any SmallFileScanner)? in
            s.generation += 1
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

        let token = state.withLock { s -> Int in
            s.generation += 1
            return s.generation
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                attachOnBackground(area: area, customScanner: customScanner, generation: token) {
                    continuation.resume()
                }
            }
        }
    }

    /// Stops watching, drains all pending off-main small-file writes, and clears the managers' data-area caches.
    func deactivate() async {
        let previousScanner = state.withLock { s -> (any SmallFileScanner)? in
            s.generation += 1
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
        }
    }

    /// Awaits every enqueued small-file read/write/delete across all three kinds without blocking the caller's thread.
    func waitForPendingWrites() async {
        for kind in SmallFileKind.allCases {
            _ = try? await DataAreaQueue.smallFiles(kind).perform {}
        }
    }

    /// Forces an off-main reload of `kinds` from the active data area and awaits main-thread adoption.
    func reloadNow(kinds: Set<SmallFileKind> = Set(SmallFileKind.allCases)) async {
        guard !kinds.isEmpty, let area = activeArea else { return }
        let token = state.withLock { $0.generation }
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
        let shouldRun = state.withLock { s -> Bool in
            let now = Date()
            if coalesce, let last = s.lastForegroundRefreshAt, now.timeIntervalSince(last) < 1.0 {
                return false
            }
            s.lastForegroundRefreshAt = now
            return true
        }
        guard shouldRun else { return }
        DispatchQueue.main.async {
            ModelManager.shared.refreshSecretsOnForeground()
            MCPService.shared.refreshSecretsOnForeground()
        }
        let scanner = state.withLock { $0.scanner }
        scanner?.triggerScan(kinds: Set(SmallFileKind.allCases))
    }

    // MARK: Internal

    private func isCurrentGeneration(_ token: Int) -> Bool {
        state.withLock { $0.generation == token }
    }

    private func installForegroundObserversIfNeeded() {
        state.withLock { s in
            guard s.foregroundObservers.isEmpty else { return }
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
        let previousScanner = state.withLock { s -> (any SmallFileScanner)? in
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

        group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
            completion()
        }
    }
}
