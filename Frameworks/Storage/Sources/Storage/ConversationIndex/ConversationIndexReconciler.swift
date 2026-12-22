import Foundation
import os

/// Reconciles a data area's `.fdconv` packages and `Deleted/` markers into `ConversationIndex` on a background queue
/// (step 3, commit 4; mapping sections 二.10, 二.13, 四).
///
/// - First build processes months newest-first (`yyyy-MM` descending), publishing the newest month first so recent
///   conversations appear immediately while older months finish in the background.
/// - Subsequent updates compare `jsonlSize` + `jsonlMtimeMs` + downloaded status and reparse only changed packages.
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
        /// Rows kept although the last listing lacked them, and the pass that kept them.
        var unlistedPaths: Set<String> = []
        var passNumber = 0
        var pendingQueueOperations = 0
        var onInitialBatch: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)?
        var onChange: (@Sendable ([ConversationIndexEntry], Set<String>, [String: String]) -> Void)?
        var onStoppedBeforeInitialBatch: (@Sendable () -> Void)?
    }

    /// Whether explicit reconciliation, index update, or marker-download work is currently queued or executing
    /// (excludes delayed future unlisted-check timers).
    public var hasPendingWork: Bool {
        state.withLock { $0.pendingQueueOperations > 0 }
    }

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
    ///   - onChange: called on the reconciler queue whenever the index changes after `onInitialBatch`.
    ///   - onStoppedBeforeInitialBatch: called at most once if `stop()` runs before `onInitialBatch` is delivered (or
    ///     if `start()` returns early because the reconciler was already stopped), so awaiting callers never deadlock.
    public func start(
        initialFullBuild: Bool,
        beforeFirstScan: (@Sendable () -> Void)? = nil,
        onInitialBatch: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)? = nil,
        onChange: (@Sendable ([ConversationIndexEntry], Set<String>, [String: String]) -> Void)? = nil,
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
            if !initialFullBuild { requestDownloadsFromIndex() }
            beforeFirstScan?()
            guard !isStopped else { return }
            scanner.start { [weak self] discovery in
                self?.enqueueDiscovery(discovery)
            }
        }
    }

    /// Stops live watching and drops callbacks so no further work touches the index or UI.
    /// If an initial cold-rebuild batch was never delivered, invokes `onStoppedBeforeInitialBatch` once outside the lock.
    public func stop() {
        let (stoppedBeforeInitial, wasRunning) = state.withLock { s -> ((@Sendable () -> Void)?, Bool) in
            let wasRunning = s.started && !s.stopped
            s.stopped = true
            s.onInitialBatch = nil
            s.onChange = nil
            let fallback = s.initialDelivered ? nil : s.onStoppedBeforeInitialBatch
            s.onStoppedBeforeInitialBatch = nil
            return (fallback, wasRunning)
        }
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
        enqueueOnQueue { [weak self] in
            var completed = false
            let finish: (PackageReconcileResult) -> Void = { result in
                guard !completed else { return }
                completed = true
                onResult(result)
            }
            defer { finish(.unreadable) }
            guard let self, !isStopped else { return }
            guard let relPath = FDConvStore.relativePath(ofPackage: packageURL, root: area.conversationsURL) else {
                finish(.missing)
                return
            }
            let existing = try? index.entry(packagePath: relPath)
            let status = FDConvStore.packageStatus(of: packageURL)
            switch status {
            case .missing:
                guard ConversationListingCheck(area: area).presence(of: relPath) == .absent, !isAwaitingListing(packagePath: relPath) else {
                    // Not written yet, or the disk cannot say: the row stays, and it is looked for again.
                    finish(.notDownloaded)
                    return
                }
                var removals: [String] = []
                if let existing { removals.append(existing.id) }
                if let replacingPlaceholderId {
                    let lower = replacingPlaceholderId.lowercased()
                    if !removals.contains(lower) { removals.append(lower) }
                }
                if !removals.isEmpty {
                    try? index.delete(ids: removals)
                    notifyChange(replacedPlaceholders: [:])
                }
                finish(.missing)
                return
            case .notDownloaded:
                finish(.notDownloaded)
                return
            case .downloaded:
                break
            }

            let pendingDeletionsFile = FDConvStore.pendingDeletionsURL(root: area.conversationsURL)
            var resurrectedPlaceholderId: String?
            if let pendingPlaceholder = FDConvStore.pendingDeletions(in: pendingDeletionsFile).first(where: {
                $0.isPlaceholder && $0.package == relPath
            }) {
                var removals: [String] = []
                if let existing { removals.append(existing.id) }
                if let replacingPlaceholderId {
                    let lower = replacingPlaceholderId.lowercased()
                    if !removals.contains(lower) { removals.append(lower) }
                }
                switch ConversationDeletion.completePendingPlaceholderDeletion(pendingPlaceholder, root: area.conversationsURL) {
                case let .completed(realId, _):
                    if !removals.contains(realId) { removals.append(realId) }
                    do {
                        try index.delete(ids: removals)
                        try index.recordDeletedId(realId)
                    } catch {
                        Logger.database.errorFile("[Index] cannot record finalized placeholder deletion \(realId): \(error)")
                    }
                    notifyChange(replacedPlaceholders: [:])
                    finish(.deleted(id: realId))
                    return
                case let .resurrected(realId):
                    resurrectedPlaceholderId = realId
                    try? index.removeDeletedId(realId)
                case .missing:
                    if FDConvStore.packageStatus(of: packageURL) != .downloaded {
                        try? index.delete(ids: removals)
                        notifyChange(replacedPlaceholders: [:])
                        finish(.missing)
                        return
                    }
                case .waitingForDownload:
                    try? index.delete(ids: removals)
                    notifyChange(replacedPlaceholders: [:])
                    finish(.notDownloaded)
                    return
                case .failed:
                    try? index.delete(ids: removals)
                    notifyChange(replacedPlaceholders: [:])
                    finish(.unreadable)
                    return
                }
            }

            let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
            var stat = LocalDirectoryPackageScanner.jsonlStat(of: jsonlURL)
            var effectiveDeletedIds: Set<String> = []
            var undownloadedMarkerIds: Set<String> = []
            for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
                let id = item.name.lowercased()
                guard ConversationDeletion.isValidMarkerConversationId(id) else { continue }
                switch item.status {
                case .downloaded: effectiveDeletedIds.insert(id)
                case .notDownloaded: undownloadedMarkerIds.insert(id)
                case .missing: break
                }
            }
            if !undownloadedMarkerIds.isEmpty {
                requestMarkerDownloads(for: undownloadedMarkerIds)
            }

            var resurrectedIds: Set<String> = []
            if let resurrectedPlaceholderId { resurrectedIds.insert(resurrectedPlaceholderId) }
            let checkDeleted: (String, ConversationFileContents) -> Bool = { id, contents in
                self.resolveDeletionMarker(
                    id: id,
                    contents: contents,
                    effectiveDeletedIds: &effectiveDeletedIds,
                    resurrectedIds: &resurrectedIds,
                )
            }
            var outcome = ConversationPackageIndexer.parse(
                packageURL: packageURL,
                relativePath: relPath,
                jsonlSize: stat.size,
                jsonlMtimeMs: stat.mtimeMs,
                isDeleted: checkDeleted,
            )

            let pendingFile = PendingConversationEdits.fileURL(root: area.conversationsURL)
            if case let .parsed(parsedEntry, _) = outcome,
               PendingConversationEdits.matching(conversationId: parsedEntry.id, packagePath: relPath, in: pendingFile) != nil
            {
                do {
                    if try PendingConversationEdits.flushIfDownloaded(
                        conversationId: parsedEntry.id,
                        packagePath: relPath,
                        root: area.conversationsURL,
                    ) {
                        stat = LocalDirectoryPackageScanner.jsonlStat(of: jsonlURL)
                        outcome = ConversationPackageIndexer.parse(
                            packageURL: packageURL,
                            relativePath: relPath,
                            jsonlSize: stat.size,
                            jsonlMtimeMs: stat.mtimeMs,
                            isDeleted: checkDeleted,
                        )
                    }
                } catch {
                    Logger.database.errorFile("[Index] cannot flush pending edit for \(parsedEntry.id) in single-package reconcile: \(error)")
                }
            }

            var replaced: [String: String] = [:]
            do {
                switch outcome {
                case let .deleted(id):
                    state.withLock { _ = $0.unreadablePackages.remove(relPath) }
                    try? PendingConversationEdits.remove(conversationId: id, packagePath: relPath, in: pendingFile)
                    var removals = [id]
                    if let existing, existing.id != id { removals.append(existing.id) }
                    if let replacingPlaceholderId {
                        let lower = replacingPlaceholderId.lowercased()
                        if !removals.contains(lower) { removals.append(lower) }
                    }
                    try index.delete(ids: removals)
                    try index.recordDeletedId(id)
                    notifyChange(replacedPlaceholders: [:])
                    finish(.deleted(id: id))
                case let .parsed(entry, messages):
                    state.withLock { _ = $0.unreadablePackages.remove(relPath) }
                    if resurrectedIds.contains(entry.id) {
                        try index.removeDeletedId(entry.id)
                    }
                    var removals: [String] = []
                    if let existing, existing.id != entry.id {
                        removals.append(existing.id)
                        if existing.isPlaceholderId { replaced[existing.id] = entry.id }
                    }
                    if let replacingPlaceholderId {
                        let lower = replacingPlaceholderId.lowercased()
                        if lower != entry.id {
                            if !removals.contains(lower) { removals.append(lower) }
                            replaced[lower] = entry.id
                        }
                    }
                    try index.upsertBatch([.init(entry: entry, messages: messages, replaceFTS: true)], removingIds: removals)
                    notifyChange(replacedPlaceholders: replaced)
                    finish(.indexed(id: entry.id, replacedPlaceholder: !replaced.isEmpty))
                case .unreadable:
                    state.withLock { _ = $0.unreadablePackages.insert(relPath) }
                    notifyChange(replacedPlaceholders: [:])
                    finish(.unreadable)
                }
            } catch {
                Logger.database.errorFile("[Index] cannot refresh single package \(relPath): \(error)")
                finish(.unreadable)
            }
        }
    }

    /// Writes an optimistic metadata row into `index.sqlite` on the reconciler queue (after local create/edit).
    public func upsertOptimistic(_ entry: ConversationIndexEntry) {
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            do {
                try index.upsert(entry, messages: nil, replaceFTS: false)
            } catch {
                Logger.database.errorFile("[Index] cannot upsert optimistic entry \(entry.id): \(error)")
            }
        }
    }

    /// Deletes a conversation row (and its FTS rows) from `index.sqlite` and optionally records its deletion marker
    /// id on the reconciler queue (after local delete, or without a marker when rolling back a failed duplicate).
    public func removeOptimistic(id: String, recordDeletedMarker: Bool = true) {
        forgetCreatedHere(id: id)
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            do {
                try index.delete(ids: [id.lowercased()])
                if recordDeletedMarker {
                    try index.recordDeletedId(id)
                }
            } catch {
                Logger.database.errorFile("[Index] cannot remove optimistic entry \(id): \(error)")
            }
        }
    }

    /// Performs a strictly bounded incremental background reconciliation and one-shot download-request pass.
    ///
    /// Anti-heat / anti-battery guarantees:
    /// - Never runs a full index rebuild (`skippedNeedsFullRebuild = true` if `index.needsFullRebuild` or corrupt).
    /// - Never calls `index.wipeAndRecreate()` or starts `ConversationDownloadRequester` background polling loops.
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
            let packages = try index.allEntries().filter { !$0.isDownloaded && !$0.packagePath.isEmpty }.map {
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
            Logger.database.errorFile("[Index] cannot read the cached index for downloads: \(error)")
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
                    Logger.database.errorFile("[Index] cannot request download for deletion marker \(id): \(error)")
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
                    try DataAreaQueue.conversation(id).run("remove resurrected deletion marker for \(id)") {
                        try DataAreaFiles.remove(markerURL)
                    }
                    Logger.database.infoFile("[Index] conversation \(id) has records written after its delete: removed marker and keeping conversation")
                } catch {
                    Logger.database.errorFile("[Index] cannot remove deletion marker of resurrected conversation \(id): \(error)")
                }
                effectiveDeletedIds.remove(id)
                resurrectedIds.insert(id)
                return false
            }
            return true
        }
    }

    private func enqueueDiscovery(_ discovery: DataAreaDiscovery) {
        enqueueOnQueue { [weak self] in
            guard let self, !isStopped else { return }
            let progressive = state.withLock { $0.isFullBuildPending }
            _ = performReconcile(discovery: discovery, progressive: progressive, allowCorruptionRetry: true)
            state.withLock { $0.isFullBuildPending = false }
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

        let listed: DataAreaDiscovery = if let providedDiscovery {
            providedDiscovery
        } else {
            DataAreaItems.withoutMaterializing { scanner.scan() }
        }
        guard !isStopped, !shouldCancel() else {
            return IncrementalBackgroundResult(cancelled: true)
        }

        var result = IncrementalBackgroundResult()
        do {
            let existing = try index.allEntries()
            let existingDeleted = try index.allDeletedIds()
            let pendingDeletionsFile = FDConvStore.pendingDeletionsURL(root: area.conversationsURL)
            let pendingDeletions = FDConvStore.pendingDeletions(in: pendingDeletionsFile)
            let checked = checkListing(
                listed,
                rows: existing,
                knownDeletedIds: existingDeleted,
                pendingDeletions: pendingDeletions,
                progressive: false,
                isScannerListing: false,
                dropsAbsent: area.kind == .local,
            )
            let discovery = checked.discovery
            var effectiveDeletedIds = discovery.deletedIds
            var resurrectedIds: Set<String> = []
            var pendingPlaceholderByPath: [String: FDConvStore.PendingDeletion] = [:]
            for entry in pendingDeletions where entry.isPlaceholder && !entry.package.isEmpty {
                pendingPlaceholderByPath[entry.package] = entry
            }

            var byPath: [String: ConversationIndexEntry] = [:]
            for row in existing { byPath[row.packagePath] = row }

            let discoveredPaths = Set(discovery.packages.map(\.relativePath))
            var upserts: [ConversationIndex.UpsertItem] = []
            var removals: [String] = []
            var replacedPlaceholders: [String: String] = [:]

            for row in existing {
                let vanished = !discoveredPaths.contains(row.packagePath) && !checked.keptPaths.contains(row.packagePath)
                let pendingPlaceholderDelete = pendingPlaceholderByPath[row.packagePath] != nil
                if vanished || pendingPlaceholderDelete {
                    removals.append(row.id)
                    byPath[row.packagePath] = nil
                    result.removedCount += 1
                }
            }

            let pendingFile = PendingConversationEdits.fileURL(root: area.conversationsURL)
            let pendingEdits = PendingConversationEdits.all(in: pendingFile)
            let sortedPackages = discovery.packages.sorted(by: LocalDirectoryPackageScanner.isNewerPackage)

            var newlyDiscoveredUndownloaded: [URL] = []
            var existingUndownloaded: [URL] = []

            for pkg in sortedPackages {
                if isStopped || shouldCancel() {
                    result.cancelled = true
                    break
                }
                let current = byPath[pkg.relativePath]

                if let pendingPlaceholder = pendingPlaceholderByPath[pkg.relativePath] {
                    if !pkg.isDownloaded {
                        if let current {
                            removals.append(current.id)
                            byPath[pkg.relativePath] = nil
                            result.removedCount += 1
                        }
                        continue
                    }
                    var placeholderResurrected = false
                    switch ConversationDeletion.completePendingPlaceholderDeletion(pendingPlaceholder, root: area.conversationsURL) {
                    case let .completed(realId, _):
                        effectiveDeletedIds.insert(realId)
                        if let current {
                            removals.append(current.id)
                            byPath[pkg.relativePath] = nil
                            result.removedCount += 1
                        }
                        if realId != current?.id { removals.append(realId) }
                    case let .resurrected(realId):
                        effectiveDeletedIds.remove(realId)
                        resurrectedIds.insert(realId)
                        placeholderResurrected = true
                    case .missing:
                        if FDConvStore.packageStatus(of: pkg.packageURL) == .downloaded {
                            placeholderResurrected = true
                        } else if let current {
                            removals.append(current.id)
                            byPath[pkg.relativePath] = nil
                            result.removedCount += 1
                        }
                    case .waitingForDownload, .failed:
                        if let current {
                            removals.append(current.id)
                            byPath[pkg.relativePath] = nil
                            result.removedCount += 1
                        }
                    }
                    if !placeholderResurrected { continue }
                }

                if !pkg.isDownloaded {
                    if var known = current {
                        if known.isDownloaded || known.jsonlSize != -1 || known.jsonlMtimeMs != -1 {
                            known.isDownloaded = false
                            known.jsonlSize = -1
                            known.jsonlMtimeMs = -1
                            upserts.append(.init(entry: known, messages: nil, replaceFTS: false))
                            byPath[pkg.relativePath] = known
                        } else {
                            result.skippedUnchangedCount += 1
                        }
                        existingUndownloaded.append(pkg.packageURL)
                    } else {
                        let createdMs = pkg.pathCreatedMs ?? ConversationTimestamp.milliseconds(of: Date())
                        let placeholder = ConversationIndexEntry(
                            id: ConversationIndex.placeholderId(forPackagePath: pkg.relativePath),
                            packagePath: pkg.relativePath,
                            createdMs: createdMs,
                            isDownloaded: false,
                        )
                        upserts.append(.init(entry: placeholder, messages: nil, replaceFTS: false))
                        byPath[pkg.relativePath] = placeholder
                        result.newlyDiscoveredUndownloadedCount += 1
                        newlyDiscoveredUndownloaded.append(pkg.packageURL)
                    }
                    continue
                }

                let hasPendingEdit = !pendingEdits.isEmpty && pendingEdits.contains {
                    $0.matches(conversationId: current?.isPlaceholderId == false ? current?.id : nil, packagePath: pkg.relativePath)
                }
                let missingAttachmentIcon = current?.icon?.isAttachment == true && current?.iconData == nil
                if let current,
                   current.isDownloaded,
                   !current.isPlaceholderId,
                   current.jsonlSize == pkg.jsonlSize,
                   current.jsonlMtimeMs == pkg.jsonlMtimeMs,
                   !effectiveDeletedIds.contains(current.id),
                   !hasPendingEdit,
                   !missingAttachmentIcon
                {
                    result.skippedUnchangedCount += 1
                    continue
                }

                if result.parsedCount >= maxPackagesToParse {
                    result.hasMorePackagesToParse = true
                    continue
                }

                var statSize = pkg.jsonlSize
                var statMtime = pkg.jsonlMtimeMs
                let checkDeleted: (String, ConversationFileContents) -> Bool = { id, contents in
                    self.resolveDeletionMarker(
                        id: id,
                        contents: contents,
                        effectiveDeletedIds: &effectiveDeletedIds,
                        resurrectedIds: &resurrectedIds,
                    )
                }
                var outcome = ConversationPackageIndexer.parse(
                    packageURL: pkg.packageURL,
                    relativePath: pkg.relativePath,
                    jsonlSize: statSize,
                    jsonlMtimeMs: statMtime,
                    isDeleted: checkDeleted,
                )

                if case let .parsed(parsedEntry, _) = outcome,
                   PendingConversationEdits.matching(conversationId: parsedEntry.id, packagePath: pkg.relativePath, in: pendingFile) != nil
                {
                    do {
                        if try PendingConversationEdits.flushIfDownloaded(
                            conversationId: parsedEntry.id,
                            packagePath: pkg.relativePath,
                            root: area.conversationsURL,
                        ) {
                            let refreshedStat = LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: pkg.packageURL))
                            statSize = refreshedStat.size
                            statMtime = refreshedStat.mtimeMs
                            outcome = ConversationPackageIndexer.parse(
                                packageURL: pkg.packageURL,
                                relativePath: pkg.relativePath,
                                jsonlSize: statSize,
                                jsonlMtimeMs: statMtime,
                                isDeleted: checkDeleted,
                            )
                        }
                    } catch {
                        Logger.database.errorFile("[Index] cannot flush pending edit for \(parsedEntry.id) in background pass: \(error)")
                    }
                }

                switch outcome {
                case let .deleted(deletedId):
                    try? PendingConversationEdits.remove(conversationId: deletedId, packagePath: pkg.relativePath, in: pendingFile)
                    if let current {
                        removals.append(current.id)
                        byPath[pkg.relativePath] = nil
                        result.removedCount += 1
                    }
                    if deletedId != current?.id { removals.append(deletedId) }
                case .unreadable:
                    state.withLock { _ = $0.unreadablePackages.insert(pkg.relativePath) }
                case let .parsed(entry, messages):
                    state.withLock { _ = $0.unreadablePackages.remove(pkg.relativePath) }
                    if let current, current == entry, missingAttachmentIcon {
                        result.skippedUnchangedCount += 1
                        continue
                    }
                    if let current, current.id != entry.id {
                        removals.append(current.id)
                        if current.isPlaceholderId {
                            replacedPlaceholders[current.id] = entry.id
                        }
                    }
                    upserts.append(.init(entry: entry, messages: messages, replaceFTS: true))
                    byPath[pkg.relativePath] = entry
                    result.parsedCount += 1
                }
            }

            if !upserts.isEmpty || !removals.isEmpty {
                try index.upsertBatch(upserts, removingIds: removals)
                result.changed = true
            }
            if existingDeleted != effectiveDeletedIds {
                try index.replaceDeletedIds(effectiveDeletedIds)
                result.changed = true
            }
            if result.changed {
                notifyChange(replacedPlaceholders: replacedPlaceholders)
            }

            // Include previously indexed undownloaded rows kept in iCloud when their directory was not materialized.
            var seenUndownloadedPaths = Set((newlyDiscoveredUndownloaded + existingUndownloaded).map { $0.standardizedFileURL.path })
            let keptUndownloaded = existing
                .filter { !$0.isDownloaded && !$0.packagePath.isEmpty && checked.keptPaths.contains($0.packagePath) }
                .sorted { $0.createdMs != $1.createdMs ? $0.createdMs > $1.createdMs : $0.packagePath > $1.packagePath }
            for row in keptUndownloaded {
                let url = area.conversationsURL.appendingPathComponent(row.packagePath, isDirectory: true)
                if seenUndownloadedPaths.insert(url.standardizedFileURL.path).inserted {
                    existingUndownloaded.append(url)
                }
            }

            // Issue bounded one-shot download requests for undownloaded deletion markers and packages without starting
            // any background polling timer.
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
                        Logger.database.errorFile("[Index] background marker download request failed for \(markerId): \(error)")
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
                        Logger.database.errorFile("[Index] background package download request failed for \(ConversationDownloadRequester.name(packageURL)): \(error)")
                    }
                }
            }
            result.hasMoreUndownloaded = orderedUndownloaded.count > result.downloadRequestsIssued
            return result
        } catch let error as ConversationIndex.IndexError where error.isCorruption {
            // Never wipe and trigger a full rebuild inside a background task; defer to foreground launch.
            Logger.database.errorFile("[Index] background incremental pass aborted on corrupt index (\(error)); deferring rebuild to foreground")
            result.skippedNeedsFullRebuild = true
            return result
        } catch {
            Logger.database.errorFile("[Index] background incremental pass failed: \(error)")
            return result
        }
    }

    /// The delays between looks at the rows the last listing lacked (`scheduleUnlistedLook`).
    private static let unlistedLookDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30, 60]

    /// Looks at the disk again for the rows kept although the listing lacked them: a conversation deleted on another
    /// device can leave the listing before its package leaves the disk, and nothing would say so afterwards.
    private func scheduleUnlistedLook(pass: Int, attempt: Int = 0) {
        guard attempt < Self.unlistedLookDelays.count else { return }
        queue.asyncAfter(deadline: .now() + Self.unlistedLookDelays[attempt]) { [weak self] in
            guard let self else { return }
            let paths = state.withLock { !$0.stopped && $0.passNumber == pass ? $0.unlistedPaths : [] }
            guard !paths.isEmpty else { return }
            let check = ConversationListingCheck(area: area)
            var gone: [String] = []
            for path in paths.sorted() where check.presence(of: path) == .absent {
                guard let row = try? index.entry(packagePath: path) else { continue }
                if isAwaitingListing(packagePath: path), !check.hasMarker(row.id) { continue }
                gone.append(row.id)
                state.withLock { _ = $0.unlistedPaths.remove(path) }
            }
            if !gone.isEmpty {
                do {
                    try index.delete(ids: gone)
                    Logger.database.infoFile("[Index] removed \(gone.count) conversations whose files left the disk after the listing")
                    notifyChange(replacedPlaceholders: [:])
                } catch {
                    Logger.database.errorFile("[Index] cannot remove conversations whose files left the disk: \(error)")
                }
            }
            scheduleUnlistedLook(pass: pass, attempt: attempt + 1)
        }
    }

    /// Checks `listed` against the disk (`ConversationListingCheck`) and notes what stays without being listed.
    private func checkListing(
        _ listed: DataAreaDiscovery, rows: [ConversationIndexEntry], knownDeletedIds: Set<String>,
        pendingDeletions: [FDConvStore.PendingDeletion], progressive: Bool, isScannerListing: Bool, dropsAbsent: Bool,
    ) -> ConversationListingCheck.Result {
        let (createdHere, isFirst) = state.withLock { s in
            let isFirst = !s.didListDisk
            if isScannerListing { s.didListDisk = true }
            return (Set(s.createdHere.keys), isFirst)
        }
        let result = ConversationListingCheck(area: area).check(
            listed, rows: rows, knownDeletedIds: knownDeletedIds, pendingDeletions: pendingDeletions, createdHere: createdHere,
            // A local data area's listing is the disk already.
            listsDisk: isScannerListing && area.kind == .iCloud && (isFirst || progressive), dropsAbsent: dropsAbsent,
        )
        guard isScannerListing else { return result }
        let (pass, isNews) = state.withLock { s in
            for package in listed.packages { s.createdHere[package.relativePath] = nil }
            let isNews = s.unlistedPaths != result.unlistedPaths
            s.unlistedPaths = result.unlistedPaths
            s.passNumber += 1
            return (s.passNumber, isNews)
        }
        if isNews, !result.unlistedPaths.isEmpty {
            Logger.database.infoFile("[Index] keeping \(result.unlistedPaths.count) conversations the listing does not have: \(result.onDiskPaths.count) on disk, \(result.keptPaths.count - result.unknown.count) made here, \(result.unknown.count) not checkable")
        }
        if isNews, let first = result.unknown.min(by: { $0.key < $1.key }) {
            Logger.database.errorFile("[Index] cannot check \(result.unknown.count) conversation files, keeping their rows; \(first.key): \(first.value)")
        }
        if !result.unlistedPaths.isEmpty { scheduleUnlistedLook(pass: pass) }
        return result
    }

    /// - Parameters:
    ///   - isScannerListing: false for a look at the disk between listings (`reconcileDisk`).
    ///   - dropsAbsent: whether a row neither listed nor on disk goes.
    private func performReconcile(
        discovery listed: DataAreaDiscovery, progressive: Bool, allowCorruptionRetry: Bool, isScannerListing: Bool = true, dropsAbsent: Bool = true,
    ) -> ReconcileStats {
        guard !isStopped else { return ReconcileStats() }
        // A rebuild while the list is already shown (a damaged index) is published once whole: its first months alone
        // would take every older conversation off the list.
        let publishesMonths = progressive && !state.withLock { $0.initialDelivered }
        if area.kind == .iCloud, listed.reportsStorageQuotaStatus {
            DataAreaStorageQuotaTracker.shared.updateMetadataQuotaStatus(
                hasQuotaError: listed.hasStorageQuotaError,
                forAreaRoot: area.rootURL,
                clearWriteErrors: false,
            )
        }
        if let failures = listed.downloadFailures {
            downloadRequester.noteMetadataFailures(Dictionary(uniqueKeysWithValues: failures.map {
                (area.conversationsURL.appendingPathComponent($0.key, isDirectory: true), $0.value)
            }))
        }
        var stats = ReconcileStats()
        var discoveredUnreadable: Set<String> = []
        do {
            let existing = try index.allEntries()
            let existingDeleted = try index.allDeletedIds()
            let pendingDeletionsFile = FDConvStore.pendingDeletionsURL(root: area.conversationsURL)
            let pendingDeletions = FDConvStore.pendingDeletions(in: pendingDeletionsFile)
            let checked = checkListing(
                listed, rows: existing, knownDeletedIds: existingDeleted, pendingDeletions: pendingDeletions, progressive: progressive,
                isScannerListing: isScannerListing, dropsAbsent: dropsAbsent,
            )
            let discovery = checked.discovery
            var effectiveDeletedIds = discovery.deletedIds
            var persistedDeletedIds = existingDeleted
            var resurrectedIds: Set<String> = []

            func syncDeletedIds() throws {
                if persistedDeletedIds != effectiveDeletedIds {
                    try index.replaceDeletedIds(effectiveDeletedIds)
                    persistedDeletedIds = effectiveDeletedIds
                    stats.changed = true
                }
            }

            var pendingPlaceholderByPath: [String: FDConvStore.PendingDeletion] = [:]
            for entry in pendingDeletions where entry.isPlaceholder && !entry.package.isEmpty {
                pendingPlaceholderByPath[entry.package] = entry
            }

            var byPath: [String: ConversationIndexEntry] = [:]
            for row in existing { byPath[row.packagePath] = row }

            // 1. Drop rows whose packages are gone from the disk (`ConversationListingCheck`) or are pending placeholder
            //    deletions. Rows for downloaded packages with downloaded markers are evaluated in step 2 so post-delete
            //    reply resurrection can run first.
            let discoveredPaths = Set(discovery.packages.map(\.relativePath))
            var initialRemovals: [String] = []
            for row in existing {
                let vanished = !discoveredPaths.contains(row.packagePath) && !checked.keptPaths.contains(row.packagePath)
                let pendingPlaceholderDelete = pendingPlaceholderByPath[row.packagePath] != nil
                if vanished || pendingPlaceholderDelete {
                    initialRemovals.append(row.id)
                    byPath[row.packagePath] = nil
                }
            }
            if !initialRemovals.isEmpty {
                try index.delete(ids: initialRemovals)
                stats.removedCount += initialRemovals.count
                stats.changed = true
            }

            // 2. Group packages by month (`yyyy-MM`) newest-first so recent conversations appear first on full build.
            let grouped = Dictionary(grouping: discovery.packages, by: \.monthKey)
            let months = grouped.keys.sorted(by: >)
            let pendingFile = PendingConversationEdits.fileURL(root: area.conversationsURL)
            let pendingEdits = PendingConversationEdits.all(in: pendingFile)

            var didDeliverProgressiveInitial = false
            for month in months {
                guard !isStopped else { return stats }
                stats.monthOrder.append(month)
                let monthPackages = (grouped[month] ?? []).sorted(by: LocalDirectoryPackageScanner.isNewerPackage)
                var upserts: [ConversationIndex.UpsertItem] = []
                var removals: [String] = []
                var batchReplaced: [String: String] = [:]

                for pkg in monthPackages {
                    guard !isStopped else { return stats }
                    let current = byPath[pkg.relativePath]

                    // Pending deletion of a placeholder conversation (Ato 5768 H1): keep hidden while not downloaded,
                    // and finalize `Deleted/<realUUID>` + remove package once downloaded without ever exposing in UI.
                    if let pendingPlaceholder = pendingPlaceholderByPath[pkg.relativePath] {
                        if !pkg.isDownloaded {
                            if let current {
                                removals.append(current.id)
                                byPath[pkg.relativePath] = nil
                                stats.removedCount += 1
                            }
                            continue
                        }
                        var placeholderResurrected = false
                        switch ConversationDeletion.completePendingPlaceholderDeletion(pendingPlaceholder, root: area.conversationsURL) {
                        case let .completed(realId, _):
                            effectiveDeletedIds.insert(realId)
                            stats.skippedMarkedCount += 1
                            if let current {
                                removals.append(current.id)
                                byPath[pkg.relativePath] = nil
                                stats.removedCount += 1
                            }
                            if realId != current?.id { removals.append(realId) }
                        case let .resurrected(realId):
                            effectiveDeletedIds.remove(realId)
                            resurrectedIds.insert(realId)
                            placeholderResurrected = true
                        case .missing:
                            if FDConvStore.packageStatus(of: pkg.packageURL) == .downloaded {
                                // Pending deletion was already cleared concurrently (for example resurrected on its
                                // conversation queue): fall through to normal package indexing and marker evaluation.
                                placeholderResurrected = true
                            } else if let current {
                                removals.append(current.id)
                                byPath[pkg.relativePath] = nil
                                stats.removedCount += 1
                            }
                        case .waitingForDownload, .failed:
                            if let current {
                                removals.append(current.id)
                                byPath[pkg.relativePath] = nil
                                stats.removedCount += 1
                            }
                        }
                        if !placeholderResurrected { continue }
                    }

                    if !pkg.isDownloaded {
                        stats.placeholderCount += 1
                        if var known = current {
                            if known.isDownloaded || known.jsonlSize != -1 || known.jsonlMtimeMs != -1 {
                                known.isDownloaded = false
                                known.jsonlSize = -1
                                known.jsonlMtimeMs = -1
                                upserts.append(.init(entry: known, messages: nil, replaceFTS: false))
                                byPath[pkg.relativePath] = known
                            } else {
                                stats.skippedUnchangedCount += 1
                            }
                        } else {
                            let createdMs = pkg.pathCreatedMs ?? ConversationTimestamp.milliseconds(of: Date())
                            let placeholder = ConversationIndexEntry(
                                id: ConversationIndex.placeholderId(forPackagePath: pkg.relativePath),
                                packagePath: pkg.relativePath,
                                createdMs: createdMs,
                                isDownloaded: false,
                            )
                            upserts.append(.init(entry: placeholder, messages: nil, replaceFTS: false))
                            byPath[pkg.relativePath] = placeholder
                        }
                        continue
                    }

                    // Downloaded package: check if unchanged (same jsonl size + mtime, already indexed with real id,
                    // no downloaded deletion marker to evaluate, no pending local edit to flush, and no missing
                    // custom attachment icon bytes).
                    let hasPendingEdit = !pendingEdits.isEmpty && pendingEdits.contains {
                        $0.matches(conversationId: current?.isPlaceholderId == false ? current?.id : nil, packagePath: pkg.relativePath)
                    }
                    let missingAttachmentIcon = current?.icon?.isAttachment == true && current?.iconData == nil
                    if let current,
                       current.isDownloaded,
                       !current.isPlaceholderId,
                       current.jsonlSize == pkg.jsonlSize,
                       current.jsonlMtimeMs == pkg.jsonlMtimeMs,
                       !effectiveDeletedIds.contains(current.id),
                       !hasPendingEdit,
                       !missingAttachmentIcon
                    {
                        stats.skippedUnchangedCount += 1
                        continue
                    }

                    // Parse the package off-main via coordinated read, evaluating any downloaded deletion marker.
                    var statSize = pkg.jsonlSize
                    var statMtime = pkg.jsonlMtimeMs
                    let checkDeleted: (String, ConversationFileContents) -> Bool = { id, contents in
                        self.resolveDeletionMarker(
                            id: id,
                            contents: contents,
                            effectiveDeletedIds: &effectiveDeletedIds,
                            resurrectedIds: &resurrectedIds,
                        )
                    }
                    var outcome = ConversationPackageIndexer.parse(
                        packageURL: pkg.packageURL,
                        relativePath: pkg.relativePath,
                        jsonlSize: statSize,
                        jsonlMtimeMs: statMtime,
                        isDeleted: checkDeleted,
                    )

                    if case let .parsed(parsedEntry, _) = outcome {
                        // Flush any pending local edit for this now-downloaded conversation before storing its row.
                        if PendingConversationEdits.matching(conversationId: parsedEntry.id, packagePath: pkg.relativePath, in: pendingFile) != nil {
                            do {
                                if try PendingConversationEdits.flushIfDownloaded(
                                    conversationId: parsedEntry.id,
                                    packagePath: pkg.relativePath,
                                    root: area.conversationsURL,
                                ) {
                                    stats.flushedPendingEditsCount += 1
                                    let refreshedStat = LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: pkg.packageURL))
                                    statSize = refreshedStat.size
                                    statMtime = refreshedStat.mtimeMs
                                    outcome = ConversationPackageIndexer.parse(
                                        packageURL: pkg.packageURL,
                                        relativePath: pkg.relativePath,
                                        jsonlSize: statSize,
                                        jsonlMtimeMs: statMtime,
                                        isDeleted: checkDeleted,
                                    )
                                }
                            } catch {
                                Logger.database.errorFile("[Index] cannot flush pending edit for \(parsedEntry.id), keeping local record: \(error)")
                            }
                        }
                    }

                    switch outcome {
                    case let .deleted(deletedId):
                        try? PendingConversationEdits.remove(conversationId: deletedId, packagePath: pkg.relativePath, in: pendingFile)
                        stats.skippedMarkedCount += 1
                        if let current {
                            removals.append(current.id)
                            byPath[pkg.relativePath] = nil
                            stats.removedCount += 1
                        }
                        if deletedId != current?.id { removals.append(deletedId) }
                    case .unreadable:
                        discoveredUnreadable.insert(pkg.relativePath)
                        continue
                    case let .parsed(entry, messages):
                        if let current, current == entry, missingAttachmentIcon {
                            stats.skippedUnchangedCount += 1
                            continue
                        }
                        if let current, current.id != entry.id {
                            removals.append(current.id)
                            if current.isPlaceholderId {
                                batchReplaced[current.id] = entry.id
                                stats.replacedPlaceholders[current.id] = entry.id
                            }
                        }
                        upserts.append(.init(entry: entry, messages: messages, replaceFTS: true))
                        byPath[pkg.relativePath] = entry
                        stats.parsedCount += 1
                    }
                }

                if !upserts.isEmpty || !removals.isEmpty {
                    try index.upsertBatch(upserts, removingIds: removals)
                    stats.changed = true
                }

                if publishesMonths {
                    try syncDeletedIds()
                    if !didDeliverProgressiveInitial {
                        didDeliverProgressiveInitial = true
                        deliverInitialBatchIfNeeded()
                    } else if !upserts.isEmpty || !removals.isEmpty {
                        notifyChange(replacedPlaceholders: batchReplaced)
                    }
                }
            }

            // Remove any pending placeholder deletion whose package is no longer in the data area.
            for (path, entry) in pendingPlaceholderByPath where !discoveredPaths.contains(path) {
                let package = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
                if FDConvStore.packageStatus(of: package) == .missing {
                    try? FDConvStore.removePendingDeletion(entry, in: pendingDeletionsFile)
                }
            }

            try syncDeletedIds()
            index.markRebuildCompleted()

            let snapshotUnreadable = discoveredUnreadable
            let unreadableChanged = state.withLock { s -> Bool in
                guard s.unreadablePackages != snapshotUnreadable else { return false }
                s.unreadablePackages = snapshotUnreadable
                return true
            }
            if unreadableChanged { stats.changed = true }

            if !didDeliverProgressiveInitial {
                deliverInitialBatchIfNeeded()
            }
            if !publishesMonths, stats.changed {
                notifyChange(replacedPlaceholders: stats.replacedPlaceholders)
            }

            Logger.database.infoFile("[Index] reconcile pass completed (\(discovery.packages.count) packages, \(discovery.packages.count { !$0.isDownloaded }) not downloaded)")

            // Request downloads of undownloaded deletion markers and all not-downloaded packages newest-to-oldest.
            requestMarkerDownloads(for: discovery.undownloadedDeletedIds)
            requestDownloadsNewestFirst(from: discovery.packages)
            return stats
        } catch let error as ConversationIndex.IndexError where error.isCorruption && allowCorruptionRetry {
            Logger.database.errorFile("[Index] index corrupted during reconcile (\(error)); deleting and rebuilding")
            do {
                try index.wipeAndRecreate()
                return performReconcile(
                    discovery: listed, progressive: true, allowCorruptionRetry: false, isScannerListing: isScannerListing, dropsAbsent: dropsAbsent,
                )
            } catch {
                Logger.database.errorFile("[Index] cannot recreate index after corruption: \(error)")
                deliverInitialBatchIfNeeded()
                return stats
            }
        } catch {
            Logger.database.errorFile("[Index] reconcile failed: \(error)")
            deliverInitialBatchIfNeeded()
            return stats
        }
    }

    private func deliverInitialBatchIfNeeded() {
        let callback = state.withLock { s -> (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)? in
            guard !s.stopped, !s.initialDelivered else { return nil }
            s.initialDelivered = true
            let cb = s.onInitialBatch
            s.onInitialBatch = nil
            s.onStoppedBeforeInitialBatch = nil
            return cb
        }
        guard let callback else { return }
        let entries = (try? index.allEntries()) ?? []
        let deleted = (try? index.allDeletedIds()) ?? []
        callback(entries, deleted)
    }

    private func notifyChange(replacedPlaceholders: [String: String]) {
        let callback = state.withLock { s -> (@Sendable ([ConversationIndexEntry], Set<String>, [String: String]) -> Void)? in
            guard !s.stopped, s.initialDelivered else { return nil }
            return s.onChange
        }
        guard let callback else { return }
        let entries = (try? index.allEntries()) ?? []
        let deleted = (try? index.allDeletedIds()) ?? []
        callback(entries, deleted, replacedPlaceholders)
    }
}
