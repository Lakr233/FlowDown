import Foundation
import os

/// Reconciles a data area's `.fdconv` packages and `Deleted/` markers into `ConversationIndex` on a background queue
/// (step 3, commit 4; mapping sections 二.10, 二.13, 四).
///
/// - First build processes months newest-first (`yyyy-MM` descending), publishing the newest month first so recent
///   conversations appear immediately while older months finish in the background.
/// - Afterwards only what changed is looked at (`DataAreaDelta`) and published (`ConversationIndexChangeSet`).
/// - A full pass compares `jsonlSize` + `jsonlMtimeMs` + downloaded status and reparses only changed packages.
/// - Packages gone from the disk or with a deletion marker are dropped; marked packages are never indexed. A package only
///   missing from a listing keeps its row (`ConversationListingCheck`): iCloud's listing lags the disk by seconds.
/// - Not-downloaded packages appear with their creation date (parsed from the package path) or preserved metadata if
///   previously indexed and evicted; once downloaded, any pending local edits in `Local/pending-info-edits.json` are
///   flushed into the file (and removed locally only after write succeeds), and the index row updates with the title.
/// - Requests downloads of all not-downloaded packages newest-to-oldest in the background (table 四), on a warm launch
///   first those the index already lists, before any scan; never force-keeps or deletes any package.
public final class ConversationIndexReconciler: @unchecked Sendable {
    public struct ReconcileStats: Equatable, Sendable {
        public var parsedCount = 0
        public var skippedUnchangedCount = 0
        public var skippedMarkedCount = 0
        public var placeholderCount = 0
        public var removedCount = 0
        public var flushedPendingEditsCount = 0
        /// Distinct `yyyy-MM` month keys processed in order (newest first).
        public var monthOrder: [String] = []
        public var replacedPlaceholders: [String: String] = [:]
        public var changed = false
    }

    /// Outcome of a bounded incremental background pass (`reconcileIncrementalBounded`).
    public struct IncrementalBackgroundResult: Equatable, Sendable {
        public var skippedNeedsFullRebuild = false
        public var cancelled = false
        public var parsedCount = 0
        public var skippedUnchangedCount = 0
        public var removedCount = 0
        public var newlyDiscoveredUndownloadedCount = 0
        public var totalUndownloadedCount = 0
        public var downloadRequestsIssued = 0
        public var markerDownloadRequestsIssued = 0
        public var hasMorePackagesToParse = false
        public var hasMoreUndownloaded = false
        public var changed = false

        public var hasMoreWork: Bool {
            hasMorePackagesToParse || hasMoreUndownloaded || cancelled
        }

        public init(
            skippedNeedsFullRebuild: Bool = false,
            cancelled: Bool = false,
            parsedCount: Int = 0,
            skippedUnchangedCount: Int = 0,
            removedCount: Int = 0,
            newlyDiscoveredUndownloadedCount: Int = 0,
            totalUndownloadedCount: Int = 0,
            downloadRequestsIssued: Int = 0,
            markerDownloadRequestsIssued: Int = 0,
            hasMorePackagesToParse: Bool = false,
            hasMoreUndownloaded: Bool = false,
            changed: Bool = false,
        ) {
            self.skippedNeedsFullRebuild = skippedNeedsFullRebuild
            self.cancelled = cancelled
            self.parsedCount = parsedCount
            self.skippedUnchangedCount = skippedUnchangedCount
            self.removedCount = removedCount
            self.newlyDiscoveredUndownloadedCount = newlyDiscoveredUndownloadedCount
            self.totalUndownloadedCount = totalUndownloadedCount
            self.downloadRequestsIssued = downloadRequestsIssued
            self.markerDownloadRequestsIssued = markerDownloadRequestsIssued
            self.hasMorePackagesToParse = hasMorePackagesToParse
            self.hasMoreUndownloaded = hasMoreUndownloaded
            self.changed = changed
        }
    }

    public let area: any DataArea
    public let index: ConversationIndex
    public let scanner: any DataAreaPackageScanner

    private let queue: DispatchQueue
    private let downloadQueue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var started = false
        var stopped = false
        var initialDelivered = false
        var isFullBuildPending = false
        var downloadRequester: ConversationDownloadRequester?
        var requestedMarkerDownloads: Set<String> = []
        var unreadablePackages: Set<String> = []
        /// Conversations made on this device which no listing has had yet: package path -> conversation id.
        var createdHere: [String: String] = [:]
        /// Whether a listing was already completed with what is on disk (the first one after the start is).
        var didListDisk = false
        var hasListed = false
        var waitingForListing: [UUID: CheckedContinuation<Void, Never>] = [:]
        var onInitialBatch: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)?
        var onChange: (@Sendable (ConversationIndexChangeSet) -> Void)?
        var onReload: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)?
        /// The index is being made again: its rows are published whole once it is.
        var isReloading = false
        /// How often a package a listing no longer has was looked for on the disk, and the looks to come.
        var rechecks: [String: Int] = [:]
        var scheduledRechecks: Set<String> = []
        var pendingQueueOperations = 0
        var onStoppedBeforeInitialBatch: (@Sendable () -> Void)?
        /// Packages this app wrote less than `ownWriteInterval` ago, and what came since.
        var ownWrites: [String: OwnWrites] = [:]
        /// The listing the index was last wholly brought in line with; nil once anything was looked at or changed since.
        var settledListing: DataAreaDiscovery?
        var fullPasses = 0
    }

    /// What waits for the next joined refresh of a package.
    private struct OwnWrites {
        var isWritten = false
        /// A listing names it too: another device may have written.
        var isListed = false
        var completions: [@Sendable () -> Void] = []
        var isWaiting: Bool { isWritten || isListed }
    }

    /// How long the writes of one conversation are taken together after the first: each refresh reads the whole file.
    static let ownWriteInterval: TimeInterval = 2

    /// Whether explicit reconciliation, index update, or marker-download work is currently queued or executing
    /// (excludes delayed future unlisted-check timers).
    public var hasPendingWork: Bool {
        state.withLock { $0.pendingQueueOperations > 0 || $0.ownWrites.contains { $0.value.isWaiting } }
    }

    /// How many times every row was compared with the disk (tests).
    var fullPassCount: Int { state.withLock { $0.fullPasses } }

    private func enqueueOnQueue(_ work: @escaping @Sendable () -> Void) {
        state.withLock { $0.pendingQueueOperations += 1 }
        queue.async { [weak self] in
            defer { self?.state.withLock { $0.pendingQueueOperations = max(0, $0.pendingQueueOperations - 1) } }
            work()
        }
    }

    private func enqueueOnDownloadQueue(_ work: @escaping @Sendable () -> Void) {
        state.withLock { $0.pendingQueueOperations += 1 }
        downloadQueue.async { [weak self] in
            defer { self?.state.withLock { $0.pendingQueueOperations = max(0, $0.pendingQueueOperations - 1) } }
            work()
        }
    }

    /// The deletion markers the list was told about (reconciler queue only). Not what the index has: a delete here is
    /// recorded there before its marker is written.
    private nonisolated(unsafe) var publishedDeletedIds: Set<String> = []

    /// Whether a whole listing of the scanner's is in the index, and what it changed was given to `onChange`. Until then a
    /// package that is not on the disk may be one iCloud has not told of yet.
    public var hasListed: Bool { state.withLock { $0.hasListed } }

    /// Waits until `hasListed`, at most `timeout` seconds, and not once this was stopped or the task was cancelled.
    public func waitForListing(timeout: TimeInterval) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let waits = state.withLock { s -> Bool in
                    guard !s.hasListed, !s.stopped, !Task.isCancelled else { return false }
                    s.waitingForListing[id] = continuation
                    return true
                }
                guard waits else { return continuation.resume() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in self?.endWaitingForListing(id) }
            }
        } onCancel: {
            endWaitingForListing(id)
        }
    }

    private func endWaitingForListing(_ id: UUID? = nil) {
        let waiting = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            if let id { return s.waitingForListing.removeValue(forKey: id).map { [$0] } ?? [] }
            defer { s.waitingForListing = [:] }
            return Array(s.waitingForListing.values)
        }
        waiting.forEach { $0.resume() }
    }

    /// Relative package paths under `Conversations/` whose `conversation.jsonl` could not be parsed.
    public var unreadablePackagePaths: [String] {
        state.withLock { $0.unreadablePackages.sorted() }
    }

    public init(
        area: any DataArea, index: ConversationIndex, scanner: (any DataAreaPackageScanner)? = nil,
        downloadRequester: ConversationDownloadRequester? = nil,
    ) {
        self.area = area
        state.withLock { $0.downloadRequester = downloadRequester }
        self.index = index
        self.scanner = scanner ?? DataAreaPackageScanners.make(for: area)
        queue = DispatchQueue(label: "wiki.qaq.flowdown.index.\(area.identity)", qos: .userInitiated)
        downloadQueue = DispatchQueue(label: "wiki.qaq.flowdown.index-downloads.\(area.identity)", qos: .default)
    }

    deinit {
        stop()
    }

    /// Starts live reconciliation off the main thread.
    /// - Parameters:
    ///   - initialFullBuild: true when the index was created fresh or rebuilt and should emit newest-month-first
    ///     progressively; false when the first screen was already served from an existing `index.sqlite`.
    ///   - beforeFirstScan: optional background work to run on the reconciler queue before the scanner starts (for
    ///     example `FDConvSession.removeDeletedPackages()`).
    ///   - onInitialBatch: called once on the reconciler queue when the first batch (newest month, or empty) is ready.
    ///   - onChange: called on the reconciler queue with the rows that changed, after `onInitialBatch`.
    ///   - onReload: called on the reconciler queue with every row when a damaged index was made again.
    ///   - onStoppedBeforeInitialBatch: called at most once if `stop()` runs before `onInitialBatch` is delivered (or
    ///     if `start()` returns early because the reconciler was already stopped), so awaiting callers never deadlock.
    public func start(
        initialFullBuild: Bool,
        beforeFirstScan: (@Sendable () -> Void)? = nil,
        onInitialBatch: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)? = nil,
        onChange: (@Sendable (ConversationIndexChangeSet) -> Void)? = nil,
        onReload: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)? = nil,
        onStoppedBeforeInitialBatch: (@Sendable () -> Void)? = nil,
    ) {
        let (shouldStart, stoppedFallback) = state.withLock { s -> (Bool, (@Sendable () -> Void)?) in
            guard !s.started, !s.stopped else {
                let fallback = (initialFullBuild && !s.initialDelivered) ? onStoppedBeforeInitialBatch : nil
                return (false, fallback)
            }
            s.started = true
            s.isFullBuildPending = initialFullBuild
            s.initialDelivered = !initialFullBuild
            s.onInitialBatch = onInitialBatch
            s.onChange = onChange
            s.onReload = onReload
            s.onStoppedBeforeInitialBatch = initialFullBuild ? onStoppedBeforeInitialBatch : nil
            return (true, nil)
        }
        guard shouldStart else {
            stoppedFallback?()
            return
        }
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            // The first pass may be minutes away (the clean-up, iCloud's listing): the packages the index already knows
            // are not here are asked for now.
            if !initialFullBuild {
                publishedDeletedIds = (try? index.allDeletedIds()) ?? []
                requestDownloadsFromIndex()
            }
            beforeFirstScan?()
            guard !isStopped else { return }
            scanner.start(
                onUpdate: { [weak self] discovery in self?.enqueueDiscovery(discovery) },
                onDelta: { [weak self] delta in self?.enqueueDelta(delta) },
            )
        }
    }

    /// Stops live watching and drops callbacks so no further work touches the index or UI.
    /// If an initial cold-rebuild batch was never delivered, invokes `onStoppedBeforeInitialBatch` once outside the lock.
    public func stop() {
        let (stoppedBeforeInitial, wasRunning, unfinished) = state.withLock { s -> ((@Sendable () -> Void)?, Bool, [@Sendable () -> Void]) in
            let wasRunning = s.started && !s.stopped
            s.stopped = true
            s.onInitialBatch = nil
            s.onChange = nil
            s.onReload = nil
            let fallback = s.initialDelivered ? nil : s.onStoppedBeforeInitialBatch
            s.onStoppedBeforeInitialBatch = nil
            let unfinished = s.ownWrites.values.flatMap(\.completions)
            s.ownWrites.removeAll()
            return (fallback, wasRunning, unfinished)
        }
        endWaitingForListing()
        if !unfinished.isEmpty { queue.async { for completion in unfinished { completion() } } }
        scanner.stop()
        // Only the stop of a running index: a later `deinit` of a stopped one must not stop the next one's downloads.
        if wasRunning { downloadRequester.cancelBackground() }
        stoppedBeforeInitial?()
    }

    /// Stops live watching and waits for in-flight reconciler work to finish (off main thread / tests).
    public func stopAndWait() {
        stop()
        queue.sync {}
        downloadQueue.sync {}
        DataAreaFilePresenterRegistry.waitForPendingOperations()
    }

    /// Async version of `stopAndWait()` for `@MainActor` tests so teardown never blocks the main thread.
    public func stopAndWaitAsync() async {
        stop()
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
        await withCheckedContinuation { continuation in
            downloadQueue.async { continuation.resume() }
        }
        await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()
    }

    /// Waits for all work already queued on the reconciler queue (such as `reconcilePackage` calls) to complete.
    public func drain() async {
        refreshWaitingOwnWrites()
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// Performs an on-demand scan and reconciliation on the reconciler queue (off main thread).
    @discardableResult
    public func reconcileNow(progressive: Bool? = nil) -> ReconcileStats {
        let discovery = scanner.scan()
        return reconcile(discovery: discovery, progressive: progressive ?? index.needsFullRebuild)
    }

    /// Reconciles `discovery` into `index` on the reconciler queue (off main thread).
    @discardableResult
    public func reconcile(discovery: DataAreaDiscovery, progressive: Bool = false) -> ReconcileStats {
        queue.sync {
            performReconcile(discovery: discovery, progressive: progressive, allowCorruptionRetry: true)
        }
    }

    /// Brings the index up to what is on disk now, without waiting for the scanner's first listing (a switch of data areas,
    /// off the main thread). In iCloud a row whose package is not on disk stays: the first listing decides.
    public func reconcileDisk() {
        queue.sync {
            let disk = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
            _ = performReconcile(
                discovery: disk, progressive: index.needsFullRebuild, allowCorruptionRetry: true, isScannerListing: false,
                dropsAbsent: area.kind == .local,
            )
        }
    }

    /// The rows of the index for the list of a launch, without those whose package was deleted while the app was closed: they
    /// leave the index, and get no deletion marker. Off the main thread, one look per row; nothing is read while every
    /// package is there. A row that is not downloaded stays: only iCloud may have its package.
    public func entriesWithPackage() -> [ConversationIndexEntry] {
        queue.sync {
            let erased = ConversationsBeingErased.packages(root: area.conversationsURL)
            let rows = ((try? index.allEntries()) ?? []).filter { !erased.contains($0.packagePath) }
            let gone = DataAreaItems.withoutMaterializing {
                rows.filter { row in
                    guard row.isDownloaded else { return false }
                    let package = area.conversationsURL.appendingPathComponent(row.packagePath, isDirectory: true)
                    return (try? ConversationListingCheck.isPresent(package)) == false && presence(of: row.packagePath) == .absent
                }
            }
            guard !gone.isEmpty else { return rows }
            Logger.database.infoFile("[Index] \(gone.count) of \(rows.count) conversations have no package any more")
            _ = performDelta(DataAreaDelta(packages: movedPackages(of: gone, known: rows), removedPaths: Set(gone.map(\.packagePath))))
            return ((try? index.allEntries()) ?? []).filter { !erased.contains($0.packagePath) }
        }
    }

    /// Where the packages of `gone` are now when they were only moved or renamed.
    private func movedPackages(of gone: [ConversationIndexEntry], known rows: [ConversationIndexEntry]) -> [DataAreaPackageSnapshot] {
        let paths = Set(rows.map(\.packagePath))
        let ids = Set(gone.map(\.id))
        let shortIds = Set(ids.map(ConversationPackage.shortId))
        let disk = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
        return disk.packages.filter { package in
            guard package.isDownloaded, !paths.contains(package.relativePath) else { return false }
            let name = package.packageURL.deletingPathExtension().lastPathComponent
            guard !ConversationPackage.isAppGivenName(name) || shortIds.contains(String(name.suffix(8))) else { return false }
            return FDConvStore.conversationId(ofPackage: package.packageURL).map(ids.contains) ?? false
        }
    }

    // MARK: Conversations Made Here

    /// A conversation made on this device: its row stays until a listing has had its package (or it is deleted), even
    /// while the package is not written yet. Callable from any thread; takes effect at once.
    public func noteCreatedHere(id: String, packagePath: String) {
        state.withLock { $0.createdHere[packagePath] = id.lowercased() }
    }

    /// The conversation was deleted, or could not be made: nothing keeps its row any more.
    public func forgetCreatedHere(id: String) {
        let id = id.lowercased()
        state.withLock { s in s.createdHere = s.createdHere.filter { $0.value != id } }
    }

    /// Whether the package belongs to a conversation made here which no listing has had yet.
    public func isAwaitingListing(packagePath: String) -> Bool {
        state.withLock { $0.createdHere[packagePath] != nil }
    }

    /// A listing had these packages: from now on the disk decides about them like about any other.
    private func noteListed(_ packages: [DataAreaPackageSnapshot]) {
        state.withLock { s in
            guard !s.createdHere.isEmpty else { return }
            for package in packages { s.createdHere[package.relativePath] = nil }
        }
    }

    /// Outcome of a single-package reconciliation (`reconcilePackage(at:replacingPlaceholderId:onResult:)`).
    public enum PackageReconcileResult: Equatable, Sendable {
        case indexed(id: String, replacedPlaceholder: Bool)
        case deleted(id: String?)
        case missing
        case notDownloaded
        case unreadable
    }

    /// Refreshes a single package row in `index.sqlite` after a local write or placeholder download arrival, off the
    /// main thread. Flushes any pending offline edits on the real conversation queue, enforces pending placeholder
    /// deletions and post-delete reply resurrection, and replaces any placeholder row with the real conversation id.
    public func reconcilePackage(
        at packageURL: URL,
        replacingPlaceholderId: String? = nil,
        completion: (@Sendable () -> Void)? = nil,
    ) {
        reconcilePackage(at: packageURL, replacingPlaceholderId: replacingPlaceholderId) { _ in
            completion?()
        }
    }

    /// Single-package reconciliation reporting the exact `PackageReconcileResult` (Ato 5778 edge case 2).
    public func reconcilePackage(
        at packageURL: URL,
        replacingPlaceholderId: String? = nil,
        onResult: @escaping @Sendable (PackageReconcileResult) -> Void,
    ) {
        let times = MigrationTimes.current
        enqueueOnQueue { [weak self] in
            var result = PackageReconcileResult.unreadable
            defer { onResult(result) }
            guard let self, !isStopped else { return }
            guard let relPath = FDConvStore.relativePath(ofPackage: packageURL, root: area.conversationsURL) else {
                result = .missing
                return
            }
            do {
                result = try MigrationTimes.time(.index, in: times) {
                    try self.reconcileSinglePackage(path: relPath, replacing: replacingPlaceholderId?.lowercased())
                }
            } catch {
                Logger.database.errorFile("[Index] cannot refresh single package \(SyncLog.package(relPath)): \(error.logCode)")
            }
        }
    }

    /// `reconcilePackage` after this app wrote the package: the first write is taken at once, those that follow within
    /// `ownWriteInterval` together. `completion` runs once the write is in the index.
    public func refreshAfterOwnWrite(at packageURL: URL, completion: @escaping @Sendable () -> Void) {
        guard let path = FDConvStore.relativePath(ofPackage: packageURL, root: area.conversationsURL) else {
            return reconcilePackage(at: packageURL, completion: completion)
        }
        let waits = state.withLock { s -> Bool in
            guard !s.stopped, s.ownWrites[path] != nil else {
                if !s.stopped { s.ownWrites[path] = OwnWrites() }
                return false
            }
            s.ownWrites[path]?.isWritten = true
            s.ownWrites[path]?.completions.append(completion)
            return true
        }
        if !waits { refresh(path, after: OwnWrites(isWritten: true, completions: [completion])) }
    }

    /// Takes what waits for a joined refresh now.
    public func refreshWaitingOwnWrites() {
        let waiting = state.withLock { s -> [String: OwnWrites] in
            let waiting = s.ownWrites.filter(\.value.isWaiting)
            for path in waiting.keys { s.ownWrites[path] = OwnWrites() }
            return waiting
        }
        for (path, writes) in waiting { refresh(path, after: writes) }
    }

    private func refresh(_ path: String, after writes: OwnWrites) {
        enqueueOnQueue { [weak self] in
            defer { for completion in writes.completions { completion() } }
            guard let self, !isStopped else { return }
            do { _ = try reconcileSinglePackage(path: path, replacing: nil, isWritten: writes.isWritten, isOwnWrite: !writes.isListed) } catch {
                Logger.database.errorFile("[Index] cannot refresh single package \(SyncLog.package(path)): \(error.logCode)")
            }
            queue.asyncAfter(deadline: .now() + Self.ownWriteInterval) { [weak self] in self?.ownWriteIntervalEnded(path) }
        }
    }

    private func ownWriteIntervalEnded(_ path: String) {
        let waiting = state.withLock { s -> OwnWrites? in
            guard let writes = s.ownWrites[path], writes.isWaiting else {
                s.ownWrites[path] = nil
                return nil
            }
            s.ownWrites[path] = OwnWrites()
            return writes
        }
        if let waiting { refresh(path, after: waiting) }
    }

    /// Whether a package iCloud listed waits for the joined refresh after this app's own writes: what it lists is mostly them.
    private func joinsOwnWrites(_ listed: DataAreaPackageSnapshot) -> Bool {
        guard listed.isDownloaded, !listed.hasUnresolvedConflicts else { return false }
        return state.withLock { s in
            guard s.ownWrites[listed.relativePath] != nil else { return false }
            s.ownWrites[listed.relativePath]?.isListed = true
            return true
        }
    }

    private func reconcileSinglePackage(path: String, replacing: String?, isWritten: Bool = true, isOwnWrite: Bool = false) throws -> PackageReconcileResult {
        let pass = try makePass()
        pass.isOwnWrite = isOwnWrite
        let outcome: PackageOutcome
        let diskPresence = presence(of: path)
        switch diskPresence {
        case let .present(package):
            guard package.isDownloaded else { return .notDownloaded }
            if isWritten { pass.forced.insert(path) }
            outcome = try process(package, in: pass)
        case .incomplete, .absent:
            // Made here and not written yet: the row stays, and the write reports the package again.
            if isAwaitingListing(packagePath: path) { return .notDownloaded }
            guard diskPresence == .incomplete else {
                try removePackageRow(at: path, in: pass)
                outcome = .missing
                break
            }
            outcome = try keepIncompletePackage(at: path, in: pass) ? .unreadable : .missing
        case .unknown:
            return .unreadable
        }
        let result: PackageReconcileResult
        switch outcome {
        case let .indexed(id), let .unchanged(id):
            if let replacing, replacing != id {
                try pass.editor.remove(id: replacing)
                pass.replaced[replacing] = id
            }
            result = .indexed(id: id, replacedPlaceholder: !pass.replaced.isEmpty)
        case let .deleted(id):
            if let replacing { try pass.editor.remove(id: replacing) }
            result = .deleted(id: id)
        case .missing:
            if let replacing { try pass.editor.remove(id: replacing) }
            result = .missing
        case .waiting:
            if let replacing { try pass.editor.remove(id: replacing) }
            result = .notDownloaded
        case .placeholder:
            result = .notDownloaded
        case .unreadable, .deferred:
            result = .unreadable
        }
        try commit(pass, isLast: true)
        return result
    }

    /// Writes an optimistic metadata row into `index.sqlite` on the reconciler queue (after local create/edit).
    public func upsertOptimistic(_ entry: ConversationIndexEntry) {
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            state.withLock { $0.settledListing = nil }
            do {
                try index.upsert(entry, messages: nil, replaceFTS: false)
            } catch {
                Logger.database.errorFile("[Index] cannot upsert optimistic entry \(SyncLog.id(entry.id)): \(error.logCode)")
            }
        }
    }

    /// Deletes a conversation row (and its FTS rows) from `index.sqlite` and optionally records its deletion marker
    /// id on the reconciler queue (after local delete, or without a marker when rolling back a failed duplicate).
    public func removeOptimistic(id: String, recordDeletedMarker: Bool = true) {
        forgetCreatedHere(id: id)
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            state.withLock { $0.settledListing = nil }
            do {
                try index.delete(ids: [id.lowercased()])
                if recordDeletedMarker {
                    try index.recordDeletedId(id)
                }
            } catch {
                Logger.database.errorFile("[Index] cannot remove optimistic entry \(SyncLog.id(id)): \(error.logCode)")
            }
        }
    }

    /// Performs a strictly bounded incremental background reconciliation and one-shot download-request pass.
    ///
    /// Anti-heat / anti-battery guarantees:
    /// - Never runs a full index rebuild (`skippedNeedsFullRebuild = true` if `index.needsFullRebuild` or corrupt).
    /// - Never calls `index.wipeAndRecreate()`, never schedules delayed recheck timers, and never instantiates
    ///   `ConversationDownloadRequester` background polling loops.
    /// - Never triggers download requests for broken (`.unreadable`) or duplicate (`.duplicate`) package problem rows.
    /// - Caps package parsing (`maxPackagesToParse`), deletion-marker download requests (`maxMarkerDownloadRequests`),
    ///   and one-shot package download requests (`maxDownloadRequests`), checking `shouldCancel()` before each item.
    public func reconcileIncrementalBounded(
        discovery providedDiscovery: DataAreaDiscovery? = nil,
        maxPackagesToParse: Int,
        maxDownloadRequests: Int,
        maxMarkerDownloadRequests: Int = 16,
        shouldCancel: @escaping @Sendable () -> Bool = { false },
        requestDownload: (@Sendable (URL) throws -> Void)? = nil,
    ) async -> IncrementalBackgroundResult {
        await withCheckedContinuation { continuation in
            enqueueOnQueue { [weak self] in
                guard let self else {
                    continuation.resume(returning: IncrementalBackgroundResult(cancelled: true))
                    return
                }
                let result = performIncrementalBounded(
                    providedDiscovery: providedDiscovery,
                    maxPackagesToParse: max(0, maxPackagesToParse),
                    maxDownloadRequests: max(0, maxDownloadRequests),
                    maxMarkerDownloadRequests: max(0, maxMarkerDownloadRequests),
                    shouldCancel: shouldCancel,
                    requestDownload: requestDownload,
                )
                continuation.resume(returning: result)
            }
        }
    }

    /// Waits for all work currently enqueued on the reconciler queue to finish (tests / async callers).
    public func waitUntilIdle() async {
        refreshWaitingOwnWrites()
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// Requests downloads of all not-downloaded packages newest-to-oldest in the background (mapping section 四), through
    /// the data area's `ConversationDownloadRequester`: a few at a time, asked for again while they stay away, and asked
    /// for again on a later pass when they are evicted again (Ato 6193; this used to ask once per launch, all at once).
    /// Never force-keeps or deletes any package.
    public func requestDownloadsNewestFirst(from packages: [DataAreaPackageSnapshot]) {
        let sorted = packages.filter { !$0.isDownloaded }.sorted(by: LocalDirectoryPackageScanner.isNewerPackage)
        guard !sorted.isEmpty, !isStopped else { return }
        downloadRequester.enqueueBackground(sorted.map(\.packageURL))
    }

    /// Requests the packages the index of an earlier launch lists as not downloaded, before any scan.
    private func requestDownloadsFromIndex() {
        do {
            let packages = try index.allEntries().filter { !$0.isDownloaded && $0.problem == nil && !$0.packagePath.isEmpty }.map {
                DataAreaPackageSnapshot(
                    relativePath: $0.packagePath,
                    packageURL: area.conversationsURL.appendingPathComponent($0.packagePath, isDirectory: true),
                    isDownloaded: false,
                    jsonlSize: -1,
                    jsonlMtimeMs: -1,
                )
            }
            guard !packages.isEmpty else { return }
            Logger.database.infoFile("[Index] requesting \(packages.count) not downloaded packages from the cached index")
            requestDownloadsNewestFirst(from: packages)
        } catch {
            Logger.database.errorFile("[Index] cannot read the cached index for downloads: \(error.logCode)")
        }
    }

    /// The data area's download requester (`ConversationDownloadRequester.forArea`), or the one a test gave.
    private var downloadRequester: ConversationDownloadRequester {
        state.withLock { $0.downloadRequester } ?? ConversationDownloadRequester.forArea(area)
    }

    /// Requests downloads of undownloaded deletion markers in `Deleted/` without prematurely hiding conversations.
    private func requestMarkerDownloads(for markerIds: Set<String>) {
        guard !markerIds.isEmpty else { return }
        let toRequest: [String] = state.withLock { s in
            guard !s.stopped else { return [] }
            var fresh: [String] = []
            for id in markerIds.sorted() where s.requestedMarkerDownloads.insert(id).inserted {
                fresh.append(id)
            }
            return fresh
        }
        guard !toRequest.isEmpty else { return }
        enqueueOnDownloadQueue { [weak self] in
            guard let self else { return }
            for id in toRequest {
                guard !isStopped else { return }
                let markerURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
                do {
                    try area.startDownloading(markerURL)
                } catch {
                    Logger.database.errorFile("[Index] cannot request download for deletion marker \(id): \(error.logCode)")
                }
            }
        }
    }

    // MARK: Internals

    private var isStopped: Bool { state.withLock { $0.stopped } }

    /// Evaluates a downloaded deletion marker against a downloaded package's contents: if newer non-erased records
    /// exist after `deletedAt`, removes the deletion marker so the conversation resurrects and returns `false`; if the
    /// marker is missing or not downloaded yet, returns `false`; otherwise returns `true` (keep hidden/deleted).
    private func resolveDeletionMarker(
        id: String,
        contents: ConversationFileContents,
        effectiveDeletedIds: inout Set<String>,
        resurrectedIds: inout Set<String>,
        markerTimes: inout [String: Int64],
    ) -> Bool {
        guard effectiveDeletedIds.contains(id) else { return false }
        let markerURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
        switch ConversationDeletion.marker(at: markerURL) {
        case nil:
            effectiveDeletedIds.remove(id)
            resurrectedIds.insert(id)
            return false
        case .notDownloaded:
            effectiveDeletedIds.remove(id)
            return false
        case let .deletedAt(deletedAt):
            if ConversationDeletion.hasRecords(after: deletedAt, in: contents) {
                do {
                    let pendingDeletions = FDConvStore.pendingDeletionsURL(root: area.conversationsURL)
                    try DataAreaQueue.conversation(id).run("remove resurrected deletion marker for \(id)") {
                        // Before the marker: the next launch writes it again for a delete still on the list (`cleanUp`).
                        try FDConvStore.removePendingDeletion(conversationId: id, notAfter: deletedAt, in: pendingDeletions)
                        try DataAreaFiles.remove(markerURL)
                    }
                    Logger.database.infoFile("[Index] conversation \(id) has records written after its delete: removed marker and keeping conversation")
                } catch {
                    Logger.database.errorFile("[Index] cannot remove deletion marker of resurrected conversation \(id): \(error.logCode)")
                }
                effectiveDeletedIds.remove(id)
                resurrectedIds.insert(id)
                return false
            }
            markerTimes[id] = deletedAt
            return true
        }
    }

    // MARK: One Pass

    /// What a pass works with: the rows it reads and changes, the deletion markers it knows, and what it found.
    private final class Pass {
        let editor: ConversationIndexEditor
        /// The packages of a full pass (those not in it are gone); nil when only some packages are looked at.
        let discoveredPaths: Set<String>?
        /// Lowercased ids whose marker is downloaded and applies.
        var deletedIds: Set<String>
        /// Markers a partial pass met, and those it found gone.
        var markersFound: Set<String> = []
        var markersGone: Set<String> = []
        var resurrectedIds: Set<String> = []
        /// What the markers met say, and the rows that went and why, for the log.
        var markerTimes: [String: Int64] = [:]
        var removals: [String] = []
        let pendingFile: URL
        let pendingEdits: [PendingConversationEdit]
        let pendingPlaceholders: [String: FDConvStore.PendingDeletion]
        /// Conversations this device is deleting, and their packages: marked, the files not removed yet.
        let deletingIds: Set<String>
        let deletingPaths: Set<String>
        /// Packages "Erase All Data" is still to remove (`ConversationsBeingErased`).
        let erasedPaths: Set<String>
        /// False when a package missing from the disk may still be known to iCloud only (`reconcileDisk`).
        var dropsAbsent = true
        /// False during bounded background passes so no delayed `scheduleRecheck` timers outlive the pass.
        var schedulesRechecks = true
        /// A look at one package because this app wrote it (`refreshAfterOwnWrite`).
        var isOwnWrite = false
        /// Upper bound on package parses in a bounded background pass (`nil` = unbounded foreground pass).
        var maxPackagesToParse: Int?
        var parseAttempts = 0
        var hitParseLimit = false
        /// Rows kept although the listing lacks them: on the disk, made here, or not checkable now.
        var keptOnDisk = 0
        var keptMadeHere = 0
        var keptUnchecked = 0
        /// Packages read again even when their size and date did not change.
        var forced: Set<String> = []
        var stats = ReconcileStats()
        var replaced: [String: String] = [:]
        var unreadable: Set<String> = []
        var readable: Set<String> = []
        /// What changed about unreadable packages and is not published yet.
        var unreadableAdded: Set<String> = []
        var unreadableCleared: Set<String> = []

        init(
            editor: ConversationIndexEditor, discoveredPaths: Set<String>?, deletedIds: Set<String>, pendingFile: URL,
            pendingDeletions: [FDConvStore.PendingDeletion], erasedPaths: Set<String>,
        ) {
            self.editor = editor
            self.discoveredPaths = discoveredPaths
            self.deletedIds = deletedIds
            self.pendingFile = pendingFile
            self.erasedPaths = erasedPaths
            pendingEdits = PendingConversationEdits.all(in: pendingFile)
            pendingPlaceholders = Dictionary(
                pendingDeletions.filter { $0.isPlaceholder && !$0.package.isEmpty }.map { ($0.package, $0) }, uniquingKeysWith: { _, new in new },
            )
            let deleting = pendingDeletions.filter { $0.marked && !$0.isPlaceholder }
            deletingIds = Set(deleting.map { $0.conversationId.lowercased() })
            deletingPaths = Set(deleting.map(\.package).filter { !$0.isEmpty })
        }

        func noteUnreadable(_ path: String) {
            unreadable.insert(path)
            readable.remove(path)
        }

        func noteReadable(_ path: String) {
            readable.insert(path)
            unreadable.remove(path)
        }
    }

    private enum PackageOutcome {
        case unchanged(String)
        case indexed(String)
        case deleted(String)
        case placeholder
        /// Deleted here before it was downloaded: hidden until it arrives.
        case waiting
        case missing
        case unreadable
        /// Skipped because a bounded background pass reached `maxPackagesToParse`.
        case deferred
    }

    private func makePass(discovery: DataAreaDiscovery? = nil) throws -> Pass {
        state.withLock { $0.settledListing = nil }
        let pendingDeletions = FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: area.conversationsURL))
        var deletedIds = try index.allDeletedIds()
        if let discovery {
            // A marker written here is not in iCloud's listing yet, and still applies.
            let check = ConversationListingCheck(area: area)
            let deleting = Set(pendingDeletions.filter { $0.marked && !$0.isPlaceholder }.map { $0.conversationId.lowercased() })
            let unlisted = deletedIds.subtracting(discovery.deletedIds).filter { deleting.contains($0) || check.hasMarker($0) }
            deletedIds = discovery.deletedIds.union(unlisted)
        }
        return try Pass(
            editor: ConversationIndexEditor(index: index, preload: discovery != nil),
            discoveredPaths: discovery.map { Set($0.packages.map(\.relativePath)) },
            deletedIds: deletedIds,
            pendingFile: PendingConversationEdits.fileURL(root: area.conversationsURL),
            pendingDeletions: pendingDeletions,
            erasedPaths: ConversationsBeingErased.packages(root: area.conversationsURL),
        )
    }

    private func presence(of path: String) -> ConversationListingCheck.Presence {
        ConversationListingCheck(area: area).presence(of: path)
    }

    private func snapshot(at path: String) -> DataAreaPackageSnapshot? {
        if case let .present(package) = presence(of: path) { package } else { nil }
    }

    /// Whether a package still stands for its row: on the disk, or not known to be gone.
    private func isPresent(_ path: String) -> Bool { presence(of: path) != .absent && !ConversationListingCheck(area: area).isRenamed(path) }

    /// The package's folder is here without its jsonl: a row it has stays, with a red dot. False when it has none.
    private func keepIncompletePackage(at path: String, in pass: Pass) throws -> Bool {
        guard try pass.editor.entry(path: path) != nil else { return false }
        pass.noteUnreadable(path)
        return true
    }

    /// A package no listing has (any more): only the disk (`ConversationListingCheck`) or a deletion takes its row.
    private func processUnlisted(_ path: String, in pass: Pass) throws {
        let row = try pass.editor.entry(path: path)
        let conversationId = row.flatMap { $0.problem == nil && !$0.isPlaceholderId ? $0.id : nil }
        // A marker the listing does not have yet is still a marker.
        var isMarked = false
        if let conversationId, ConversationListingCheck(area: area).hasMarker(conversationId) {
            isMarked = true
            pass.deletedIds.insert(conversationId)
        }
        if pass.deletingPaths.contains(path) || conversationId.map(pass.deletingIds.contains) == true {
            try removePackageRow(at: path, in: pass)
            return
        }
        let isAwaited = !isMarked && isAwaitingListing(packagePath: path)
        switch ConversationListingCheck(area: area).isRenamed(path) ? .absent : presence(of: path) {
        case let .present(package):
            pass.keptOnDisk += 1
            _ = try process(package, in: pass)
            if pass.schedulesRechecks { scheduleRecheck(of: path) }
        case .absent where isAwaited || (!pass.dropsAbsent && !isMarked), .incomplete where isAwaited:
            pass.keptMadeHere += 1
        case .incomplete:
            if try keepIncompletePackage(at: path, in: pass), pass.schedulesRechecks { scheduleRecheck(of: path) }
        case let .unknown(reason):
            if pass.keptUnchecked == 0 { Logger.database.errorFile("[Index] cannot check \(SyncLog.package(path)), keeping its row: \(reason)") }
            pass.keptUnchecked += 1
            if isUnreadable(path, in: pass) { pass.noteUnreadable(path) }
            if pass.schedulesRechecks { scheduleRecheck(of: path) }
        case .absent:
            state.withLock { _ = $0.rechecks.removeValue(forKey: path) }
            try removePackageRow(at: path, in: pass)
        }
    }

    /// The delays between looks at a package the listing lacks.
    private static let recheckDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30, 60]

    /// iCloud's listing can say a package is gone before the disk does: the disk is looked at again, less and less often,
    /// so a conversation deleted on another device still leaves the list without waiting for the next full pass.
    private func scheduleRecheck(of path: String) {
        guard area.kind == .iCloud else { return }
        let delay: TimeInterval? = state.withLock { s in
            guard !s.stopped, !s.scheduledRechecks.contains(path) else { return nil }
            let attempt = s.rechecks[path, default: 0]
            guard attempt < Self.recheckDelays.count else { return nil }
            s.rechecks[path] = attempt + 1
            s.scheduledRechecks.insert(path)
            return Self.recheckDelays[attempt]
        }
        guard let delay else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !isStopped else { return }
            state.withLock { _ = $0.scheduledRechecks.remove(path) }
            guard let row = try? index.entry(packagePath: path), !row.packagePath.isEmpty else { return }
            _ = performDelta(DataAreaDelta(removedPaths: [path]))
        }
    }

    /// What another device wrote may be only in a conflict version, and a conversation that is not open has nobody else to
    /// merge it: before its file is read.
    private func mergeConflictVersions(of listed: DataAreaPackageSnapshot, in pass: Pass) {
        guard listed.hasUnresolvedConflicts, !area.access.isReadOnly, FDConvStore.packageStatus(of: listed.packageURL) == .downloaded,
              let id = FDConvStore.conversationId(ofPackage: listed.packageURL)
        else { return }
        do {
            let merged = try DataAreaQueue.conversation(id).run("merge conflict versions of \(id)") {
                try ConversationConflicts.resolve(package: listed.packageURL, versions: area.versions)
            }
            if merged { pass.forced.insert(listed.relativePath) }
        } catch {
            Logger.database.errorFile("[Index] cannot merge the conflict versions of \(SyncLog.package(listed.relativePath)), they stay: \(error.logCode)")
        }
    }

    /// What a listing says of a package, corrected by the disk: a listing behind the disk must not turn a package that
    /// is here into one that is not, or bring back an older size and date. Nil when the row is to stay as it is.
    private func current(_ listed: DataAreaPackageSnapshot, in pass: Pass) throws -> DataAreaPackageSnapshot? {
        if area.kind == .local {
            // A scan of the disk, a moment old by now.
            guard let row = try pass.editor.entry(path: listed.relativePath), row.isDownloaded,
                  row.jsonlSize != listed.jsonlSize || row.jsonlMtimeMs != listed.jsonlMtimeMs else { return listed }
        }
        // Listed again: when it leaves the listing later, it is looked for anew.
        state.withLock { _ = $0.rechecks.removeValue(forKey: listed.relativePath) }
        switch presence(of: listed.relativePath) {
        case let .present(package): return package
        case .incomplete where isAwaitingListing(packagePath: listed.relativePath), .absent where isAwaitingListing(packagePath: listed.relativePath): return nil
        case .incomplete: return try keepIncompletePackage(at: listed.relativePath, in: pass) ? nil : listed
        case .unknown:
            if isUnreadable(listed.relativePath, in: pass) { pass.noteUnreadable(listed.relativePath) }
            return try pass.editor.entry(path: listed.relativePath) == nil ? listed : nil
        case .absent:
            // Listed and not downloaded: the listing is ahead of the disk. Listed as here and gone: it is behind.
            if !listed.isDownloaded, !wasDeletedHere(listed.relativePath, in: pass) { return listed }
            try removePackageRow(at: listed.relativePath, in: pass)
            return nil
        }
    }

    /// Whether a package that cannot be read is one with a deletion marker (a listing or a placeholder outlives the delete). Its
    /// name ends with the first eight characters of its conversation's id.
    private func wasDeletedHere(_ path: String, in pass: Pass) -> Bool {
        guard let short = path.dropLast(ConversationFileFormat.packageExtension.count + 1).split(separator: "-").last?.lowercased(), short.count == 8 else { return false }
        return pass.deletedIds.contains { $0.hasPrefix(short) }
    }

    private func isUnreadable(_ path: String, in pass: Pass) -> Bool {
        if pass.unreadable.contains(path) { return true }
        if pass.readable.contains(path) { return false }
        return state.withLock { $0.unreadablePackages.contains(path) }
    }

    private func parse(_ pkg: DataAreaPackageSnapshot, in pass: Pass) -> ConversationPackageIndexer.ParseOutcome {
        ConversationPackageIndexer.parse(
            packageURL: pkg.packageURL,
            relativePath: pkg.relativePath,
            jsonlSize: pkg.jsonlSize,
            jsonlMtimeMs: pkg.jsonlMtimeMs,
            isDeleted: { id, contents in
                let isDeleted = self.isDeleted(id, contents: contents, in: pass)
                if !isDeleted { AttachmentCleanup.note(contents, of: pkg, in: self.area) }
                return isDeleted
            },
        )
    }

    private func isDeleted(_ id: String, contents: ConversationFileContents, in pass: Pass) -> Bool {
        if pass.discoveredPaths == nil, !pass.deletedIds.contains(id) {
            // A partial pass did not list `Deleted/`: this conversation's marker is looked at by itself.
            switch DataAreaItems.status(of: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)) {
            case .downloaded: pass.deletedIds.insert(id)
            case .notDownloaded: requestMarkerDownloads(for: [id])
            case .missing: break
            }
        }
        var deleted = false
        if pass.deletedIds.contains(id) {
            deleted = resolveDeletionMarker(id: id, contents: contents, effectiveDeletedIds: &pass.deletedIds, resurrectedIds: &pass.resurrectedIds, markerTimes: &pass.markerTimes)
            if deleted { pass.markersFound.insert(id) } else { pass.markersGone.insert(id) }
        }
        if !deleted, pass.deletingIds.contains(id) { removeOvertakenPendingDeletion(id, contents: contents) }
        return deleted
    }

    private func removeOvertakenPendingDeletion(_ id: String, contents: ConversationFileContents) {
        do {
            try DataAreaQueue.conversation(id).run("take the delete of \(id) off the list") {
                try ConversationDeletion.removeOvertakenPendingDeletion(conversationId: id, contents: contents, root: area.conversationsURL)
            }
        } catch {
            Logger.database.errorFile("[Index] cannot take the delete of conversation \(id), which came back, off the list: \(error.logCode)")
        }
    }

    /// Up to 708, what was changed in a conversation that is not downloaded was stored under its path without the capitals, as
    /// the id of its row was made. The row still has both paths: before it is replaced, the changes go to the real one, unless
    /// another package has the other.
    private func takeOldEdits(of row: ConversationIndexEntry, in pass: Pass) throws {
        guard row.isPlaceholderId, row.id != ConversationIndex.placeholderId(forPackagePath: row.packagePath) else { return }
        let old = String(row.id.dropFirst(ConversationIndex.placeholderIdPrefix.count))
        guard try pass.editor.entry(path: old) == nil, pass.discoveredPaths?.contains(old) != true else { return }
        do { try PendingConversationEdits.move(from: old, to: row.packagePath, in: pass.pendingFile) } catch {
            Logger.database.errorFile("[Index] cannot store what was changed in \(SyncLog.package(row.packagePath)) under its path: \(error.logCode)")
        }
    }

    /// Brings the row of one package up to date with its file.
    private func process(_ pkg: DataAreaPackageSnapshot, in pass: Pass) throws -> PackageOutcome {
        let path = pkg.relativePath
        let editor = pass.editor
        let current = try editor.entry(path: path)
        if let current { try takeOldEdits(of: current, in: pass) }

        func removeCurrent() throws {
            guard let current else { return }
            try editor.remove(id: current.id)
            pass.stats.removedCount += 1
        }

        if pass.erasedPaths.contains(path) {
            try removeCurrent()
            return .waiting
        }

        // Pending deletion of a placeholder conversation (Ato 5768 H1): keep hidden while not downloaded,
        // and finalize `Deleted/<realUUID>` + remove package once downloaded without ever exposing in UI.
        if let pendingPlaceholder = pass.pendingPlaceholders[path] {
            guard pkg.isDownloaded else {
                try removeCurrent()
                return .waiting
            }
            switch ConversationDeletion.completePendingPlaceholderDeletion(pendingPlaceholder, root: area.conversationsURL) {
            case let .completed(realId, _):
                pass.deletedIds.insert(realId)
                pass.markersFound.insert(realId)
                pass.stats.skippedMarkedCount += 1
                try removeCurrent()
                if try editor.entry(id: realId) != nil { try editor.remove(id: realId) }
                return .deleted(realId)
            case let .resurrected(realId):
                pass.deletedIds.remove(realId)
                pass.markersGone.insert(realId)
                pass.resurrectedIds.insert(realId)
            case .missing:
                // Pending deletion was already cleared concurrently (for example resurrected on its conversation
                // queue): fall through to normal package indexing and marker evaluation.
                guard FDConvStore.packageStatus(of: pkg.packageURL) == .downloaded else {
                    try removeCurrent()
                    return .missing
                }
            case .waitingForDownload:
                try removeCurrent()
                return .waiting
            case .failed:
                try removeCurrent()
                return .unreadable
            }
        }

        guard pkg.isDownloaded else {
            pass.noteReadable(path)
            if current.map(\.isPlaceholderId) ?? true, pass.deletingPaths.contains(path) || wasDeletedHere(path, in: pass) {
                // Deleted while it was not downloaded: known only by its path now, it must not come back as "downloading".
                try removeCurrent()
                return .waiting
            }
            pass.stats.placeholderCount += 1
            // An earlier version made the id of a placeholder without the capitals of its path.
            if var known = current, known.problem == nil, !known.isPlaceholderId || known.id == ConversationIndex.placeholderId(forPackagePath: path) {
                guard known.isDownloaded || known.jsonlSize != -1 || known.jsonlMtimeMs != -1 else {
                    pass.stats.skippedUnchangedCount += 1
                    return .placeholder
                }
                known.isDownloaded = false
                known.jsonlSize = -1
                known.jsonlMtimeMs = -1
                try editor.put(known, replaceFTS: false)
            } else {
                let placeholder = ConversationIndexEntry(
                    id: ConversationIndex.placeholderId(forPackagePath: path),
                    packagePath: path,
                    createdMs: pkg.pathCreatedMs ?? ConversationTimestamp.milliseconds(of: Date()),
                    isDownloaded: false,
                )
                if let current {
                    try editor.remove(id: current.id)
                    pass.replaced[current.id] = placeholder.id
                }
                try editor.put(placeholder, replaceFTS: false)
            }
            return .placeholder
        }

        let isDuplicateRow = current?.problem == .duplicate
        let conversationId = isDuplicateRow ? current?.originalId : current?.id
        // Downloaded package: check if unchanged (same jsonl size + mtime, already indexed with real id,
        // no downloaded deletion marker to evaluate, no pending local edit to flush, and no missing
        // custom attachment icon bytes).
        let hasPendingEdit = !isDuplicateRow && !pass.pendingEdits.isEmpty && pass.pendingEdits.contains {
            $0.matches(conversationId: current?.isPlaceholderId == false ? current?.id : nil, packagePath: path)
        }
        let missingAttachmentIcon = current?.icon?.isAttachment == true && current?.iconData == nil
        let isForced = pass.forced.contains(path)
        if pass.maxPackagesToParse != nil,
           let current,
           current.problem == .unreadable,
           current.isDownloaded,
           current.jsonlSize == pkg.jsonlSize,
           current.jsonlMtimeMs == pkg.jsonlMtimeMs,
           !isForced
        {
            pass.stats.skippedUnchangedCount += 1
            pass.noteUnreadable(path)
            return .unchanged(current.id)
        }
        if let current, let conversationId,
           current.isDownloaded,
           !current.isPlaceholderId,
           current.problem != .unreadable,
           !isUnreadable(path, in: pass),
           current.jsonlSize == pkg.jsonlSize,
           current.jsonlMtimeMs == pkg.jsonlMtimeMs,
           !pass.deletedIds.contains(conversationId),
           !hasPendingEdit,
           !missingAttachmentIcon,
           !isForced,
           try !isDuplicateRow || editor.entry(id: conversationId) != nil
        {
            pass.stats.skippedUnchangedCount += 1
            pass.noteReadable(path)
            return .unchanged(current.id)
        }

        if let limit = pass.maxPackagesToParse {
            guard pass.parseAttempts < limit else {
                pass.hitParseLimit = true
                return .deferred
            }
            pass.parseAttempts += 1
        }

        // Parse the package off-main via coordinated read, evaluating any downloaded deletion marker.
        var outcome = parse(pkg, in: pass)
        if case let .parsed(parsedEntry, _) = outcome,
           PendingConversationEdits.matching(conversationId: parsedEntry.id, packagePath: path, in: pass.pendingFile) != nil,
           try !isHeldElsewhere(parsedEntry, in: pass)
        {
            // Flush any pending local edit for this now-downloaded conversation before storing its row. Never into a
            // second copy of a conversation: those are only read.
            do {
                if try PendingConversationEdits.flushIfDownloaded(
                    conversationId: parsedEntry.id, packagePath: path, root: area.conversationsURL,
                ) {
                    pass.stats.flushedPendingEditsCount += 1
                    let stat = LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: pkg.packageURL))
                    outcome = parse(DataAreaPackageSnapshot(
                        relativePath: path, packageURL: pkg.packageURL, isDownloaded: true,
                        jsonlSize: stat.size, jsonlMtimeMs: stat.mtimeMs, pathCreatedMs: pkg.pathCreatedMs,
                    ), in: pass)
                }
            } catch {
                Logger.database.errorFile("[Index] cannot flush pending edit for \(parsedEntry.id), keeping local record: \(error.logCode)")
            }
        }

        switch outcome {
        case let .deleted(id):
            pass.noteReadable(path)
            PendingConversationEdits.discardIfDeleted(conversationId: id, packagePath: path, root: area.conversationsURL)
            pass.stats.skippedMarkedCount += 1
            if try current != nil || editor.entry(id: id) != nil {
                pass.removals.append("\(id) removed: marker deletedAt=\(SyncLog.time(pass.markerTimes[id])) deletedHere=\(pass.deletingIds.contains(id) ? "yes" : "no")")
            }
            try removeCurrent()
            if try editor.entry(id: id) != nil { try editor.remove(id: id) }
            return .deleted(id)

        case .unreadable:
            // A package deleted between scanning and reading is gone, not damaged.
            if presence(of: path) == .absent {
                try removePackageRow(at: path, in: pass)
                return .missing
            }
            pass.noteUnreadable(path)
            if let current, current.problem == nil, !current.isPlaceholderId {
                // The conversation keeps its row (title, preview) with a red dot, unless another package can stand in.
                try settle(current.id, in: pass)
                return .unreadable
            }
            let broken = Self.problemEntry(.unreadable, package: pkg)
            guard current != broken else { return .unreadable }
            if let current, current.id != broken.id {
                try editor.remove(id: current.id)
                pass.replaced[current.id] = broken.id
            }
            try editor.put(broken, replaceFTS: false)
            return .unreadable

        case let .parsed(entry, messages):
            pass.noteReadable(path)
            if let current, current == entry, missingAttachmentIcon, !isForced {
                pass.stats.skippedUnchangedCount += 1
                return .unchanged(entry.id)
            }
            pass.stats.parsedCount += 1
            return try .indexed(place(entry, messages: messages, in: pass))
        }
    }

    // MARK: Packages of the Same Conversation

    /// The row of a package that is not a conversation, under its file name. Made from the package alone, so a rebuilt
    /// index has the same row.
    private static func problemEntry(
        _ problem: ConversationPackageProblem, path: String, conversationId: String? = nil, createdMs: Int64, lastActivityMs: Int64? = nil,
        rowCount: Int = 0, jsonlSize: Int64, jsonlMtimeMs: Int64,
    ) -> ConversationIndexEntry {
        let prefix = problem == .duplicate ? ConversationIndex.duplicateIdPrefix : ConversationIndex.brokenIdPrefix
        return ConversationIndexEntry(
            id: ConversationIndex.rowId(prefix, forPackagePath: path),
            originalId: conversationId?.lowercased(),
            packagePath: path,
            createdMs: createdMs,
            title: path.split(separator: "/").last.map(String.init) ?? path,
            autoRename: false,
            lastActivityMs: lastActivityMs,
            rowCount: rowCount,
            // Not an empty conversation: nothing may reuse or silently remove it.
            hasChatMessages: true,
            jsonlSize: jsonlSize,
            jsonlMtimeMs: jsonlMtimeMs,
            isDownloaded: true,
        )
    }

    private static func problemEntry(_ problem: ConversationPackageProblem, package: DataAreaPackageSnapshot) -> ConversationIndexEntry {
        problemEntry(
            problem, path: package.relativePath, createdMs: package.pathCreatedMs ?? package.jsonlMtimeMs,
            jsonlSize: package.jsonlSize, jsonlMtimeMs: package.jsonlMtimeMs,
        )
    }

    private static func duplicateEntry(of entry: ConversationIndexEntry) -> ConversationIndexEntry {
        problemEntry(
            .duplicate, path: entry.packagePath, conversationId: entry.id, createdMs: entry.createdMs, lastActivityMs: entry.lastActivityMs,
            rowCount: entry.rowCount, jsonlSize: entry.jsonlSize, jsonlMtimeMs: entry.jsonlMtimeMs,
        )
    }

    /// Which of two packages of one conversation is used: the one with the newest content; then, for equal copies, the
    /// one under the name the app gives it, the one written last, and the first by path.
    private static func isPreferred(_ lhs: ConversationIndexEntry, over rhs: ConversationIndexEntry) -> Bool {
        if lhs.lastActivityMs != rhs.lastActivityMs { return lhs.lastActivityMs > rhs.lastActivityMs }
        if lhs.rowCount != rhs.rowCount { return lhs.rowCount > rhs.rowCount }
        func hasOwnName(_ entry: ConversationIndexEntry) -> Bool {
            let id = entry.problem == .duplicate ? entry.originalId : entry.id
            return entry.packagePath == ConversationPackage.relativePath(conversationId: id, creationMilliseconds: entry.createdMs)
        }
        if hasOwnName(lhs) != hasOwnName(rhs) { return hasOwnName(lhs) }
        if lhs.jsonlMtimeMs != rhs.jsonlMtimeMs { return lhs.jsonlMtimeMs > rhs.jsonlMtimeMs }
        return lhs.packagePath < rhs.packagePath
    }

    /// Whether another package that is there already stands for the conversation of `entry`.
    private func isHeldElsewhere(_ entry: ConversationIndexEntry, in pass: Pass) throws -> Bool {
        guard let main = try pass.editor.entry(id: entry.id), main.packagePath != entry.packagePath else { return false }
        return isPresent(main.packagePath)
    }

    /// Stores a parsed package: as its conversation, or as a duplicate when another package of it is preferred. Returns
    /// the id of the row the package has now.
    private func place(_ entry: ConversationIndexEntry, messages: [ConversationIndexMessageText], in pass: Pass) throws -> String {
        let editor = pass.editor
        let path = entry.packagePath
        if let current = try editor.entry(path: path), current.id != entry.id {
            let wasConversation = current.problem == nil && !current.isPlaceholderId
            try editor.remove(id: current.id)
            if wasConversation { try settle(current.id, in: pass) }
            if current.problem != .duplicate, !wasConversation { pass.replaced[current.id] = entry.id }
        }
        if let main = try editor.entry(id: entry.id), main.packagePath != path, isPresent(main.packagePath) {
            if isUnreadable(main.packagePath, in: pass) {
                try editor.put(entry, messages: messages, replaceFTS: true)
                if let package = snapshot(at: main.packagePath) { try editor.put(Self.problemEntry(.unreadable, package: package), replaceFTS: false) }
            } else if Self.isPreferred(entry, over: main) {
                try editor.put(entry, messages: messages, replaceFTS: true)
                try editor.put(Self.duplicateEntry(of: main), replaceFTS: false)
                Logger.database.infoFile("[Index] two packages of conversation \(entry.id): using \(SyncLog.package(path)), \(SyncLog.package(main.packagePath)) is a duplicate")
            } else {
                let duplicate = Self.duplicateEntry(of: entry)
                try editor.put(duplicate, replaceFTS: false)
                for (old, new) in pass.replaced where new == entry.id { pass.replaced[old] = duplicate.id }
                Logger.database.infoFile("[Index] two packages of conversation \(entry.id): using \(SyncLog.package(main.packagePath)), \(SyncLog.package(path)) is a duplicate")
                return duplicate.id
            }
            return entry.id
        }
        try editor.put(entry, messages: messages, replaceFTS: true)
        try settle(entry.id, in: pass)
        return try editor.entry(path: path)?.id ?? entry.id
    }

    /// Lets the best duplicate of a conversation take its place when the package in use is gone, cannot be read, or has
    /// older content.
    private func settle(_ id: String, in pass: Pass) throws {
        let editor = pass.editor
        while true {
            let candidates = try editor.duplicates(ofConversationId: id).filter { isPresent($0.packagePath) && !isUnreadable($0.packagePath, in: pass) }
            guard let best = candidates.min(by: { Self.isPreferred($0, over: $1) }) else { return }
            let main = try editor.entry(id: id)
            let mainUnreadable = main.map { isUnreadable($0.packagePath, in: pass) } ?? false
            if let main, !mainUnreadable, !Self.isPreferred(best, over: main) { return }
            guard let package = snapshot(at: best.packagePath), package.isDownloaded else { return }
            switch parse(package, in: pass) {
            case let .parsed(entry, messages) where entry.id == id:
                try editor.remove(id: best.id)
                try editor.put(entry, messages: messages, replaceFTS: true)
                if let main {
                    if !mainUnreadable {
                        try editor.put(Self.duplicateEntry(of: main), replaceFTS: false)
                    } else if let broken = snapshot(at: main.packagePath) {
                        try editor.put(Self.problemEntry(.unreadable, package: broken), replaceFTS: false)
                    }
                }
                Logger.database.infoFile("[Index] conversation \(id) now uses its other package \(SyncLog.package(best.packagePath))")
                return
            case let .parsed(entry, messages):
                // The file holds another conversation now.
                try editor.remove(id: best.id)
                try editor.put(entry, messages: messages, replaceFTS: true)
            case .deleted:
                try editor.remove(id: best.id)
            case .unreadable:
                pass.noteUnreadable(best.packagePath)
                try editor.remove(id: best.id)
                try editor.put(Self.problemEntry(.unreadable, package: package), replaceFTS: false)
            }
        }
    }

    /// The package at `path` is gone: its row goes, and a duplicate of its conversation takes over.
    private func removePackageRow(at path: String, in pass: Pass) throws {
        pass.noteReadable(path)
        guard let row = try pass.editor.entry(path: path) else { return }
        try pass.editor.remove(id: row.id)
        pass.stats.removedCount += 1
        let isConversation = row.problem == nil && !row.isPlaceholderId
        pass.removals.append(
            "\(isConversation ? row.id : SyncLog.name(row.id)) removed from list: package gone, "
                + "marker=\(pass.deletedIds.contains(row.id) ? "yes" : "no") deletedHere=\(pass.deletingIds.contains(row.id) ? "yes" : "no")",
        )
        if row.problem == nil, !row.isPlaceholderId { try settle(row.id, in: pass) }
    }

    // MARK: Writing and Publishing

    /// Writes what the pass changed and publishes it. `isLast` settles what only the end of a full pass knows.
    private func commit(_ pass: Pass, isLast: Bool, publish: Bool = true) throws {
        SyncLog.info(each: pass.removals) { "\($0) conversations removed from list" }
        pass.removals.removeAll()
        if try pass.editor.flush() { pass.stats.changed = true }
        if isLast || publish { try writeDeletedIds(of: pass) }

        let (added, cleared) = state.withLock { s -> (Set<String>, Set<String>) in
            let previous = s.unreadablePackages
            if isLast, pass.discoveredPaths != nil {
                s.unreadablePackages = pass.unreadable
            } else {
                s.unreadablePackages.subtract(pass.readable)
                s.unreadablePackages.formUnion(pass.unreadable)
            }
            return (s.unreadablePackages.subtracting(previous), previous.subtracting(s.unreadablePackages))
        }
        pass.unreadableAdded.formUnion(added)
        pass.unreadableCleared.formUnion(cleared)
        if !added.isEmpty || !cleared.isEmpty { pass.stats.changed = true }
        guard publish else { return }

        if deliverInitialBatchIfNeeded() {
            // The first batch is the whole list so far.
            _ = pass.editor.takeChanges()
            pass.replaced.removeAll()
            pass.unreadableAdded.removeAll()
            pass.unreadableCleared.removeAll()
            return
        }
        var changes = pass.editor.takeChanges()
        pass.stats.replacedPlaceholders.merge(pass.replaced) { _, new in new }
        changes.replacedPlaceholders = pass.replaced
        changes.isOwnWrite = pass.isOwnWrite
        changes.unreadableAdded = pass.unreadableAdded
        changes.unreadableCleared = pass.unreadableCleared
        pass.replaced.removeAll()
        pass.unreadableAdded.removeAll()
        pass.unreadableCleared.removeAll()
        if pass.discoveredPaths != nil {
            changes.deletedMarkersAdded = pass.deletedIds.subtracting(publishedDeletedIds)
            changes.deletedMarkersRemoved = publishedDeletedIds.subtracting(pass.deletedIds)
        } else {
            changes.deletedMarkersAdded = pass.markersFound.subtracting(publishedDeletedIds)
            changes.deletedMarkersRemoved = pass.markersGone.subtracting(pass.markersFound).intersection(publishedDeletedIds)
        }
        publishedDeletedIds.formUnion(changes.deletedMarkersAdded)
        publishedDeletedIds.subtract(changes.deletedMarkersRemoved)
        self.publish(changes)
    }

    private func writeDeletedIds(of pass: Pass) throws {
        let persisted = try index.allDeletedIds()
        if pass.discoveredPaths != nil {
            guard persisted != pass.deletedIds else { return }
            try index.replaceDeletedIds(pass.deletedIds)
            pass.stats.changed = true
        } else {
            for id in pass.markersFound.subtracting(persisted) { try index.recordDeletedId(id) }
            for id in pass.markersGone.subtracting(pass.markersFound).intersection(persisted) { try index.removeDeletedId(id) }
        }
    }

    private func enqueueDiscovery(_ discovery: DataAreaDiscovery) {
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            let progressive = state.withLock { $0.isFullBuildPending }
            if !progressive, isSettled(discovery) {
                noteICloudState(hasStorageQuotaError: discovery.reportsStorageQuotaStatus ? discovery.hasStorageQuotaError : nil, downloadFailures: discovery.downloadFailures)
                requestMarkerDownloads(for: discovery.undownloadedDeletedIds)
                requestDownloadsNewestFirst(from: discovery.packages)
                takeArrivedIconPictures()
                return
            }
            _ = performReconcile(discovery: discovery, progressive: progressive, allowCorruptionRetry: true)
            state.withLock { $0.isFullBuildPending = false }
        }
    }

    /// Whether iCloud lists what it listed before and nothing waits for another look: the app came to the front, and
    /// every row would be compared with the disk again. A local listing is the disk and is always taken.
    private func isSettled(_ discovery: DataAreaDiscovery) -> Bool {
        guard area.kind == .iCloud, state.withLock({ $0.settledListing == discovery && $0.unreadablePackages.isEmpty && $0.scheduledRechecks.isEmpty }) else { return false }
        return PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: area.conversationsURL)).isEmpty
            && FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: area.conversationsURL)).isEmpty
    }

    /// A listing does not tell of an icon picture that arrived after its conversation: only the rows without theirs are
    /// looked at, and a package is read only once the picture is here.
    private func takeArrivedIconPictures() {
        do {
            for (path, name) in try index.missingIconPictures() {
                guard !isStopped else { return }
                let picture = ConversationPackage.attachmentURL(package: area.conversationsURL.appendingPathComponent(path, isDirectory: true), fileName: name)
                switch DataAreaItems.status(of: picture) {
                case .downloaded: _ = try reconcileSinglePackage(path: path, replacing: nil, isWritten: false)
                case .notDownloaded: try? area.startDownloading(picture)
                case .missing: break
                }
            }
        } catch {
            Logger.database.errorFile("[Index] cannot look for icon pictures that arrived: \(error.logCode)")
        }
    }

    private func enqueueDelta(_ delta: DataAreaDelta) {
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            _ = performDelta(delta, joinsOwnWrites: true)
        }
    }

    private func performIncrementalBounded(
        providedDiscovery: DataAreaDiscovery?,
        maxPackagesToParse: Int,
        maxDownloadRequests: Int,
        maxMarkerDownloadRequests: Int,
        shouldCancel: @Sendable () -> Bool,
        requestDownload: (@Sendable (URL) throws -> Void)?,
    ) -> IncrementalBackgroundResult {
        guard !isStopped, !shouldCancel() else {
            return IncrementalBackgroundResult(cancelled: true)
        }
        guard !index.needsFullRebuild else {
            Logger.database.infoFile("[Index] background incremental pass skipped: index requires full rebuild")
            return IncrementalBackgroundResult(skippedNeedsFullRebuild: true)
        }

        let discovery: DataAreaDiscovery = if let providedDiscovery {
            providedDiscovery
        } else {
            DataAreaItems.withoutMaterializing { scanner.scan() }
        }
        guard !isStopped, !shouldCancel() else {
            return IncrementalBackgroundResult(cancelled: true)
        }

        var result = IncrementalBackgroundResult()
        do {
            let pass = try makePass(discovery: discovery)
            pass.dropsAbsent = (area.kind == .local)
            pass.schedulesRechecks = false
            pass.maxPackagesToParse = maxPackagesToParse
            let discoveredPaths = pass.discoveredPaths ?? []

            // 1. Handle rows absent from this listing without blindly dropping unmaterialized iCloud rows or
            //    scheduling delayed foreground recheck timers.
            var unlisted: [String] = []
            for row in pass.editor.allEntries {
                if isStopped || shouldCancel() {
                    result.cancelled = true
                    break
                }
                let isStray = try pass.editor.entry(path: row.packagePath)?.id != row.id
                if isStray || pass.pendingPlaceholders[row.packagePath] != nil {
                    try pass.editor.remove(id: row.id)
                    pass.stats.removedCount += 1
                } else if !discoveredPaths.contains(row.packagePath) {
                    unlisted.append(row.packagePath)
                }
            }
            if !result.cancelled {
                for path in unlisted.sorted() {
                    if isStopped || shouldCancel() {
                        result.cancelled = true
                        break
                    }
                    try processUnlisted(path, in: pass)
                }
            }

            // 2. Process discovered packages newest-first while respecting `maxPackagesToParse` and `shouldCancel`.
            let sortedPackages = discovery.packages.sorted(by: LocalDirectoryPackageScanner.isNewerPackage)
            var newlyDiscoveredUndownloaded: [URL] = []
            var existingUndownloaded: [URL] = []
            var seenUndownloadedPaths: Set<String> = []

            if !result.cancelled {
                for listedPkg in sortedPackages {
                    if isStopped || shouldCancel() {
                        result.cancelled = true
                        break
                    }
                    let priorRow = try pass.editor.entry(path: listedPkg.relativePath)
                    guard let pkg = try current(listedPkg, in: pass) else { continue }
                    let outcome = try process(pkg, in: pass)
                    if case .placeholder = outcome {
                        // Never trigger downloads for broken/duplicate problem rows.
                        let rowAfter = try pass.editor.entry(path: pkg.relativePath)
                        if priorRow?.problem == nil, rowAfter?.problem == nil, rowAfter?.isDownloaded == false {
                            let canonical = pkg.packageURL.standardizedFileURL.path
                            if seenUndownloadedPaths.insert(canonical).inserted {
                                if priorRow == nil {
                                    result.newlyDiscoveredUndownloadedCount += 1
                                    newlyDiscoveredUndownloaded.append(pkg.packageURL)
                                } else {
                                    existingUndownloaded.append(pkg.packageURL)
                                }
                            }
                        }
                    }
                }
            }

            // Remove any pending placeholder deletion whose package is no longer in the data area.
            if !result.cancelled {
                for (path, entry) in pass.pendingPlaceholders where !discoveredPaths.contains(path) {
                    let package = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
                    if FDConvStore.packageStatus(of: package) == .missing {
                        try? FDConvStore.removePendingDeletion(entry, in: FDConvStore.pendingDeletionsURL(root: area.conversationsURL))
                    }
                }
            }

            if !result.cancelled {
                try commit(pass, isLast: true)
            } else {
                try commit(pass, isLast: false, publish: true)
            }

            result.parsedCount = pass.stats.parsedCount
            result.skippedUnchangedCount = pass.stats.skippedUnchangedCount
            result.removedCount = pass.stats.removedCount
            result.hasMorePackagesToParse = pass.hitParseLimit
            result.changed = pass.stats.changed

            // 3. Include previously indexed undownloaded rows kept in iCloud when their directory was not materialized,
            //    explicitly excluding broken/duplicate `packageProblem` rows.
            let keptUndownloaded = pass.editor.allEntries
                .filter { !$0.isDownloaded && $0.problem == nil && !$0.packagePath.isEmpty }
                .sorted { $0.createdMs != $1.createdMs ? $0.createdMs > $1.createdMs : $0.packagePath > $1.packagePath }
            for row in keptUndownloaded {
                let url = area.conversationsURL.appendingPathComponent(row.packagePath, isDirectory: true)
                if seenUndownloadedPaths.insert(url.standardizedFileURL.path).inserted {
                    existingUndownloaded.append(url)
                }
            }

            // 4. Issue bounded one-shot download requests for undownloaded deletion markers and packages without
            //    starting any background polling timer or instantiating `ConversationDownloadRequester`.
            if !result.cancelled, !isStopped, !shouldCancel() {
                for markerId in discovery.undownloadedDeletedIds.sorted().prefix(maxMarkerDownloadRequests) {
                    if isStopped || shouldCancel() {
                        result.cancelled = true
                        break
                    }
                    let markerURL = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: markerId)
                    do {
                        try area.startDownloading(markerURL)
                        result.markerDownloadRequestsIssued += 1
                    } catch {
                        Logger.database.errorFile("[Index] background marker download request failed for \(markerId): \(error.logCode)")
                    }
                }
            }

            let orderedUndownloaded = newlyDiscoveredUndownloaded + existingUndownloaded
            result.totalUndownloadedCount = orderedUndownloaded.count
            let packageDownloads = DataAreaPackageDownloads(area: area)
            let downloadAction: @Sendable (URL) throws -> Void = requestDownload ?? { url in
                try packageDownloads.startDownloading(url)
            }
            if !result.cancelled, !isStopped, !shouldCancel() {
                for packageURL in orderedUndownloaded.prefix(maxDownloadRequests) {
                    if isStopped || shouldCancel() {
                        result.cancelled = true
                        break
                    }
                    do {
                        try downloadAction(packageURL)
                        result.downloadRequestsIssued += 1
                    } catch {
                        Logger.database.errorFile("[Index] background package download request failed for \(ConversationDownloadRequester.name(packageURL)): \(error.logCode)")
                    }
                }
            }
            result.hasMoreUndownloaded = orderedUndownloaded.count > result.downloadRequestsIssued
            return result
        } catch let error as ConversationIndex.IndexError where error.isCorruption {
            // Never wipe and trigger a full rebuild inside a background task; defer to foreground launch.
            Logger.database.errorFile("[Index] background incremental pass aborted on corrupt index (\(error.logCode)); deferring rebuild to foreground")
            result.skippedNeedsFullRebuild = true
            return result
        } catch {
            Logger.database.errorFile("[Index] background incremental pass failed: \(error.logCode)")
            return result
        }
    }

    /// Reconciles only what `delta` names, on the reconciler queue (off main thread).
    @discardableResult
    public func reconcile(delta: DataAreaDelta) -> ReconcileStats {
        queue.sync { performDelta(delta) }
    }

    private func performDelta(_ delta: DataAreaDelta, joinsOwnWrites: Bool = false) -> ReconcileStats {
        guard !isStopped else { return ReconcileStats() }
        noteICloudState(hasStorageQuotaError: delta.hasStorageQuotaError, downloadFailures: delta.downloadFailures)
        requestMarkerDownloads(for: delta.undownloadedDeletedIds)
        do {
            let pass = try makePass()
            pass.forced = delta.replacedPaths
            // What appeared goes first: a package that moved then changes its row instead of losing and regaining it.
            noteListed(delta.packages)
            for pkg in delta.packages.sorted(by: LocalDirectoryPackageScanner.isNewerPackage) {
                guard !isStopped else { return pass.stats }
                if joinsOwnWrites, !delta.replacedPaths.contains(pkg.relativePath), self.joinsOwnWrites(pkg) { continue }
                mergeConflictVersions(of: pkg, in: pass)
                if let pkg = try current(pkg, in: pass) { _ = try process(pkg, in: pass) }
            }
            for path in delta.removedPaths.sorted() {
                try processUnlisted(path, in: pass)
                if let pending = pass.pendingPlaceholders[path], presence(of: path) == .absent {
                    try? FDConvStore.removePendingDeletion(pending, in: FDConvStore.pendingDeletionsURL(root: area.conversationsURL))
                }
            }
            for id in delta.addedDeletedIds.sorted() {
                pass.deletedIds.insert(id)
                pass.markersFound.insert(id)
                var paths = try pass.editor.duplicates(ofConversationId: id).map(\.packagePath)
                if let main = try pass.editor.entry(id: id) { paths.append(main.packagePath) }
                for path in paths {
                    if let pkg = snapshot(at: path), pkg.isDownloaded { _ = try process(pkg, in: pass) } else if presence(of: path) == .absent { try removePackageRow(at: path, in: pass) }
                }
                // Records written after the delete won: the marker is gone.
                if pass.markersGone.contains(id) { pass.markersFound.remove(id) }
            }
            try commit(pass, isLast: true)
            requestDownloadsNewestFirst(from: delta.packages)
            if !delta.removedDeletedIds.isEmpty {
                // A marker went away: its package has no row to find it by, so every package is looked at.
                scanner.triggerScan()
            }
            return pass.stats
        } catch let error as ConversationIndex.IndexError where error.isCorruption {
            return rebuildAfterCorruption(error, discovery: scanner.scan(), isScannerListing: area.kind == .local)
        } catch {
            Logger.database.errorFile("[Index] reconcile failed: \(error.logCode)")
            return ReconcileStats()
        }
    }

    private func noteICloudState(hasStorageQuotaError: Bool?, downloadFailures: [String: String]?) {
        if area.kind == .iCloud, let hasStorageQuotaError {
            DataAreaStorageQuotaTracker.shared.updateMetadataQuotaStatus(
                hasQuotaError: hasStorageQuotaError,
                forAreaRoot: area.rootURL,
                clearWriteErrors: false,
            )
        }
        if let downloadFailures {
            downloadRequester.noteMetadataFailures(Dictionary(uniqueKeysWithValues: downloadFailures.map {
                (area.conversationsURL.appendingPathComponent($0.key, isDirectory: true), $0.value)
            }))
        }
    }

    /// The first listing of iCloud's after launch (and one a rebuild uses) is completed with every package on disk.
    private func completedWithDisk(_ listed: DataAreaDiscovery, progressive: Bool) -> DataAreaDiscovery {
        let isFirst = state.withLock { s in
            defer { s.didListDisk = true }
            return !s.didListDisk
        }
        // A local data area's listing is the disk already.
        guard area.kind == .iCloud, isFirst || progressive else { return listed }
        var completed = listed
        let disk = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
        completed.deletedIds.formUnion(disk.deletedIds)
        completed.undownloadedDeletedIds.subtract(disk.deletedIds)
        let deleting = FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: area.conversationsURL)).filter(\.marked).map(\.package)
        let known = Set(listed.packages.map(\.relativePath)).union(deleting)
        completed.packages += disk.packages.filter { !known.contains($0.relativePath) }
        return completed
    }

    /// - Parameters:
    ///   - isScannerListing: false for a look at the disk between listings (`reconcileDisk`).
    ///   - dropsAbsent: whether a row neither listed nor on disk goes.
    private func performReconcile(
        discovery listed: DataAreaDiscovery, progressive: Bool, allowCorruptionRetry: Bool, isScannerListing: Bool = true, dropsAbsent: Bool = true,
    ) -> ReconcileStats {
        guard !isStopped else { return ReconcileStats() }
        state.withLock { $0.fullPasses += 1 }
        // A rebuild while the list is already shown is published once whole.
        let publishesMonths = progressive && !state.withLock { $0.initialDelivered }
        if isScannerListing { noteListed(listed.packages) }
        let discovery = isScannerListing ? completedWithDisk(listed, progressive: progressive) : listed
        noteICloudState(
            hasStorageQuotaError: discovery.reportsStorageQuotaStatus ? discovery.hasStorageQuotaError : nil,
            downloadFailures: discovery.downloadFailures,
        )
        var stats = ReconcileStats()
        do {
            let pass = try makePass(discovery: discovery)
            pass.dropsAbsent = dropsAbsent
            defer { stats = pass.stats }
            let discoveredPaths = pass.discoveredPaths ?? []

            // 1. Drop rows whose packages vanished or are pending placeholder deletions. Rows for downloaded packages
            //    with downloaded markers are evaluated in step 2 so post-delete reply resurrection can run first.
            //    A package the listing does not have is looked for on the disk: only one gone from there loses its row.
            var unlisted: [String] = []
            for row in pass.editor.allEntries {
                let isStray = try pass.editor.entry(path: row.packagePath)?.id != row.id
                if isStray || pass.pendingPlaceholders[row.packagePath] != nil {
                    try pass.editor.remove(id: row.id)
                    pass.stats.removedCount += 1
                } else if !discoveredPaths.contains(row.packagePath) {
                    unlisted.append(row.packagePath)
                }
            }
            for path in unlisted.sorted() { try processUnlisted(path, in: pass) }
            if pass.keptOnDisk + pass.keptMadeHere + pass.keptUnchecked > 0 {
                Logger.database.infoFile("[Index] keeping \(pass.keptOnDisk + pass.keptMadeHere + pass.keptUnchecked) conversations the listing does not have: \(pass.keptOnDisk) on disk, \(pass.keptMadeHere) made here, \(pass.keptUnchecked) not checkable")
            }

            // 2. Group packages by month (`yyyy-MM`) newest-first so recent conversations appear first on full build.
            let grouped = Dictionary(grouping: discovery.packages, by: \.monthKey)
            for month in grouped.keys.sorted(by: >) {
                guard !isStopped else { return pass.stats }
                pass.stats.monthOrder.append(month)
                for pkg in (grouped[month] ?? []).sorted(by: LocalDirectoryPackageScanner.isNewerPackage) {
                    guard !isStopped else { return pass.stats }
                    mergeConflictVersions(of: pkg, in: pass)
                    if let pkg = try current(pkg, in: pass) { _ = try process(pkg, in: pass) }
                }
                try commit(pass, isLast: false, publish: publishesMonths)
            }

            // Remove any pending placeholder deletion whose package is no longer in the data area.
            for (path, entry) in pass.pendingPlaceholders where !discoveredPaths.contains(path) {
                let package = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
                if FDConvStore.packageStatus(of: package) == .missing {
                    try? FDConvStore.removePendingDeletion(entry, in: FDConvStore.pendingDeletionsURL(root: area.conversationsURL))
                }
            }

            try commit(pass, isLast: true)
            index.markRebuildCompleted()
            if isScannerListing, dropsAbsent, discovery == listed, pass.keptOnDisk + pass.keptMadeHere + pass.keptUnchecked == 0,
               !listed.packages.contains(where: \.hasUnresolvedConflicts)
            {
                state.withLock { $0.settledListing = listed }
            }

            Logger.database.infoFile("[Index] reconcile pass completed (\(discovery.packages.count) packages, \(discovery.packages.count { !$0.isDownloaded }) not downloaded)")

            // Request downloads of undownloaded deletion markers and all not-downloaded packages newest-to-oldest.
            requestMarkerDownloads(for: discovery.undownloadedDeletedIds)
            requestDownloadsNewestFirst(from: discovery.packages)
            if isScannerListing {
                state.withLock { $0.hasListed = true }
                endWaitingForListing()
            }
            return pass.stats
        } catch let error as ConversationIndex.IndexError where error.isCorruption && allowCorruptionRetry {
            return rebuildAfterCorruption(error, discovery: listed, isScannerListing: isScannerListing, dropsAbsent: dropsAbsent)
        } catch {
            Logger.database.errorFile("[Index] reconcile failed: \(error.logCode)")
            deliverInitialBatchIfNeeded()
            return stats
        }
    }

    /// The index is a cache: a damaged one is made again from the packages, and the list is published whole.
    private func rebuildAfterCorruption(
        _ error: ConversationIndex.IndexError, discovery: DataAreaDiscovery, isScannerListing: Bool = true, dropsAbsent: Bool = true,
    ) -> ReconcileStats {
        Logger.database.errorFile("[Index] index corrupted during reconcile (\(error.logCode)); deleting and rebuilding")
        do {
            try index.wipeAndRecreate()
        } catch {
            Logger.database.errorFile("[Index] cannot recreate index after corruption: \(error.logCode)")
            deliverInitialBatchIfNeeded()
            return ReconcileStats()
        }
        // The disk alone does not have what only iCloud lists.
        let needsListing = area.kind == .iCloud && !isScannerListing
        if needsListing { state.withLock { $0.hasListed = false } }
        let onReload = state.withLock { s -> (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)? in
            guard !s.stopped, s.initialDelivered else { return nil }
            s.isReloading = true
            return s.onReload
        }
        let stats = performReconcile(
            discovery: discovery, progressive: true, allowCorruptionRetry: false, isScannerListing: isScannerListing, dropsAbsent: dropsAbsent,
        )
        state.withLock { $0.isReloading = false }
        if let onReload, !isStopped {
            publishedDeletedIds = (try? index.allDeletedIds()) ?? []
            onReload((try? index.allEntries()) ?? [], publishedDeletedIds)
        }
        if needsListing { scanner.triggerScan() }
        return stats
    }

    /// Returns whether this was the first batch.
    @discardableResult
    private func deliverInitialBatchIfNeeded() -> Bool {
        let (isFirst, callback) = state.withLock { s -> (Bool, (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)?) in
            guard !s.stopped, s.started, !s.initialDelivered else { return (false, nil) }
            s.initialDelivered = true
            let cb = s.onInitialBatch
            s.onInitialBatch = nil
            s.onStoppedBeforeInitialBatch = nil
            return (true, cb)
        }
        guard isFirst else { return false }
        publishedDeletedIds = (try? index.allDeletedIds()) ?? []
        callback?((try? index.allEntries()) ?? [], publishedDeletedIds)
        return true
    }

    private func publish(_ changes: ConversationIndexChangeSet) {
        guard !changes.isEmpty else { return }
        let callback = state.withLock { s -> (@Sendable (ConversationIndexChangeSet) -> Void)? in
            guard !s.stopped, s.initialDelivered, !s.isReloading else { return nil }
            return s.onChange
        }
        callback?(changes)
    }
}
