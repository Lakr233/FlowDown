import Foundation
import os

/// Reconciles a data area's `.fdconv` packages and `Deleted/` markers into `ConversationIndex` on a background queue
/// (step 3, commit 4; mapping sections 二.10, 二.13, 四).
///
/// - First build processes months newest-first (`yyyy-MM` descending), publishing the newest month first so recent
///   conversations appear immediately while older months finish in the background.
/// - Subsequent updates compare `jsonlSize` + `jsonlMtimeMs` + downloaded status and reparse only changed packages.
/// - Packages that vanish or gain a deletion marker are dropped; marked packages are never indexed.
/// - Not-downloaded packages appear with their creation date (parsed from the package path) or preserved metadata if
///   previously indexed and evicted; once downloaded, any pending local edits in `Local/pending-info-edits.json` are
///   flushed into the file (and removed locally only after write succeeds), and the index row updates with the title.
/// - Requests downloads of all not-downloaded packages newest-to-oldest in the background (table 四); never force-keeps
///   or deletes any package.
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
        var requestedDownloads: Set<String> = []
        var onInitialBatch: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)?
        var onChange: (@Sendable ([ConversationIndexEntry], Set<String>, [String: String]) -> Void)?
    }

    public init(area: any DataArea, index: ConversationIndex, scanner: (any DataAreaPackageScanner)? = nil) {
        self.area = area
        self.index = index
        self.scanner = scanner ?? DataAreaPackageScanners.make(for: area)
        queue = DispatchQueue(label: "wiki.qaq.flowdown.index.\(area.identity)", qos: .utility)
        downloadQueue = DispatchQueue(label: "wiki.qaq.flowdown.index-downloads.\(area.identity)", qos: .background)
    }

    /// Starts live reconciliation off the main thread.
    /// - Parameters:
    ///   - initialFullBuild: true when the index was created fresh or rebuilt and should emit newest-month-first
    ///     progressively; false when the first screen was already served from an existing `index.sqlite`.
    ///   - beforeFirstScan: optional background work to run on the reconciler queue before the scanner starts (for
    ///     example `FDConvSession.removeDeletedPackages()`).
    ///   - onInitialBatch: called once on the reconciler queue when the first batch (newest month, or empty) is ready.
    ///   - onChange: called on the reconciler queue whenever the index changes after `onInitialBatch`.
    public func start(
        initialFullBuild: Bool,
        beforeFirstScan: (@Sendable () -> Void)? = nil,
        onInitialBatch: (@Sendable ([ConversationIndexEntry], Set<String>) -> Void)? = nil,
        onChange: (@Sendable ([ConversationIndexEntry], Set<String>, [String: String]) -> Void)? = nil,
    ) {
        let shouldStart = state.withLock { s -> Bool in
            guard !s.started, !s.stopped else { return false }
            s.started = true
            s.isFullBuildPending = initialFullBuild
            s.initialDelivered = !initialFullBuild
            s.onInitialBatch = onInitialBatch
            s.onChange = onChange
            return true
        }
        guard shouldStart else { return }
        queue.async { [weak self] in
            guard let self, !isStopped else { return }
            beforeFirstScan?()
            guard !isStopped else { return }
            scanner.start { [weak self] discovery in
                self?.enqueueDiscovery(discovery)
            }
        }
    }

    /// Stops live watching and drops callbacks so no further work touches the index or UI.
    public func stop() {
        state.withLock { s in
            s.stopped = true
            s.onInitialBatch = nil
            s.onChange = nil
        }
        scanner.stop()
    }

    /// Stops live watching and waits for in-flight reconciler work to finish (off main thread / tests).
    public func stopAndWait() {
        stop()
        queue.sync {}
        downloadQueue.sync {}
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

    /// Refreshes a single package row in `index.sqlite` after a local write, off the main thread.
    public func reconcilePackage(at packageURL: URL, completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            var completed = false
            let finish = {
                guard !completed else { return }
                completed = true
                completion?()
            }
            defer { finish() }
            guard let self, !isStopped else { return }
            guard let relPath = FDConvStore.relativePath(ofPackage: packageURL, root: area.conversationsURL) else { return }
            let status = FDConvStore.packageStatus(of: packageURL)
            guard status == .downloaded else { return }
            let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
            let stat = LocalDirectoryPackageScanner.jsonlStat(of: jsonlURL)
            var deletedIds: Set<String> = []
            for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
                deletedIds.insert(item.name.lowercased())
            }
            let existing = try? index.entry(packagePath: relPath)
            let outcome = ConversationPackageIndexer.parse(
                packageURL: packageURL,
                relativePath: relPath,
                jsonlSize: stat.size,
                jsonlMtimeMs: stat.mtimeMs,
                deletedIds: deletedIds,
            )
            var replaced: [String: String] = [:]
            do {
                switch outcome {
                case let .deleted(id):
                    var removals = [id]
                    if let existing, existing.id != id { removals.append(existing.id) }
                    try index.delete(ids: removals)
                case let .parsed(entry, messages):
                    var removals: [String] = []
                    if let existing, existing.id != entry.id {
                        removals.append(existing.id)
                        if existing.isPlaceholderId { replaced[existing.id] = entry.id }
                    }
                    try index.upsertBatch([.init(entry: entry, messages: messages, replaceFTS: true)], removingIds: removals)
                case .unreadable:
                    return
                }
                finish()
                notifyChange(replacedPlaceholders: replaced)
            } catch {
                Logger.database.errorFile("[Index] cannot refresh single package \(relPath): \(error)")
            }
        }
    }

    /// Writes an optimistic metadata row into `index.sqlite` on the reconciler queue (after local create/edit).
    public func upsertOptimistic(_ entry: ConversationIndexEntry) {
        queue.async { [weak self] in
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
        queue.async { [weak self] in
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

    /// Waits for all work currently enqueued on the reconciler queue to finish (tests / async callers).
    public func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// Requests downloads of all not-downloaded packages newest-to-oldest on a background queue (mapping section 四).
    /// Never force-keeps or deletes any package.
    public func requestDownloadsNewestFirst(from packages: [DataAreaPackageSnapshot]) {
        let sorted = packages.filter { !$0.isDownloaded }.sorted(by: LocalDirectoryPackageScanner.isNewerPackage)
        guard !sorted.isEmpty else { return }
        let toRequest: [DataAreaPackageSnapshot] = state.withLock { s in
            guard !s.stopped else { return [] }
            var fresh: [DataAreaPackageSnapshot] = []
            for pkg in sorted where s.requestedDownloads.insert(pkg.relativePath).inserted {
                fresh.append(pkg)
            }
            return fresh
        }
        guard !toRequest.isEmpty else { return }
        downloadQueue.async { [weak self] in
            guard let self else { return }
            for pkg in toRequest {
                guard !isStopped else { return }
                do {
                    try area.startDownloading(pkg.packageURL)
                } catch {
                    Logger.database.errorFile("[Index] cannot request download for \(pkg.relativePath): \(error)")
                }
            }
        }
    }

    // MARK: Internals

    private var isStopped: Bool { state.withLock { $0.stopped } }

    private func enqueueDiscovery(_ discovery: DataAreaDiscovery) {
        queue.async { [weak self] in
            guard let self, !isStopped else { return }
            let progressive = state.withLock { $0.isFullBuildPending }
            _ = performReconcile(discovery: discovery, progressive: progressive, allowCorruptionRetry: true)
            state.withLock { $0.isFullBuildPending = false }
        }
    }

    private func performReconcile(discovery: DataAreaDiscovery, progressive: Bool, allowCorruptionRetry: Bool) -> ReconcileStats {
        guard !isStopped else { return ReconcileStats() }
        var stats = ReconcileStats()
        do {
            let existing = try index.allEntries()
            let existingDeleted = try index.allDeletedIds()
            if existingDeleted != discovery.deletedIds {
                try index.replaceDeletedIds(discovery.deletedIds)
                stats.changed = true
            }
            var byPath: [String: ConversationIndexEntry] = [:]
            for row in existing { byPath[row.packagePath] = row }

            // 1. Drop rows whose packages vanished or whose known id gained a deletion marker.
            let discoveredPaths = Set(discovery.packages.map(\.relativePath))
            var initialRemovals: [String] = []
            for row in existing {
                let vanished = !discoveredPaths.contains(row.packagePath)
                let marked = !row.isPlaceholderId && discovery.deletedIds.contains(row.id)
                if vanished || marked {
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
                    // not deleted, and no pending local edit waiting to flush into it).
                    let hasPendingEdit = !pendingEdits.isEmpty && pendingEdits.contains {
                        $0.matches(conversationId: current?.isPlaceholderId == false ? current?.id : nil, packagePath: pkg.relativePath)
                    }
                    if let current,
                       current.isDownloaded,
                       !current.isPlaceholderId,
                       current.jsonlSize == pkg.jsonlSize,
                       current.jsonlMtimeMs == pkg.jsonlMtimeMs,
                       !discovery.deletedIds.contains(current.id),
                       !hasPendingEdit
                    {
                        stats.skippedUnchangedCount += 1
                        continue
                    }

                    // Parse the package off-main via coordinated read.
                    var statSize = pkg.jsonlSize
                    var statMtime = pkg.jsonlMtimeMs
                    var outcome = ConversationPackageIndexer.parse(
                        packageURL: pkg.packageURL,
                        relativePath: pkg.relativePath,
                        jsonlSize: statSize,
                        jsonlMtimeMs: statMtime,
                        deletedIds: discovery.deletedIds,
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
                                        deletedIds: discovery.deletedIds,
                                    )
                                }
                            } catch {
                                Logger.database.errorFile("[Index] cannot flush pending edit for \(parsedEntry.id), keeping local record: \(error)")
                            }
                        }
                    }

                    switch outcome {
                    case let .deleted(deletedId):
                        stats.skippedMarkedCount += 1
                        if let current {
                            removals.append(current.id)
                            byPath[pkg.relativePath] = nil
                            stats.removedCount += 1
                        }
                        if deletedId != current?.id { removals.append(deletedId) }
                    case .unreadable:
                        continue
                    case let .parsed(entry, messages):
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

                if progressive {
                    if !didDeliverProgressiveInitial {
                        didDeliverProgressiveInitial = true
                        deliverInitialBatchIfNeeded()
                    } else if !upserts.isEmpty || !removals.isEmpty {
                        notifyChange(replacedPlaceholders: batchReplaced)
                    }
                }
            }

            index.markRebuildCompleted()

            if !didDeliverProgressiveInitial {
                deliverInitialBatchIfNeeded()
            }
            if !progressive, stats.changed {
                notifyChange(replacedPlaceholders: stats.replacedPlaceholders)
            }

            // Request downloads of all not-downloaded packages newest-to-oldest in the background (mapping section 四).
            requestDownloadsNewestFirst(from: discovery.packages)
            return stats
        } catch let error as ConversationIndex.IndexError where error.isCorruption && allowCorruptionRetry {
            Logger.database.errorFile("[Index] index corrupted during reconcile (\(error)); deleting and rebuilding")
            do {
                try index.wipeAndRecreate()
                return performReconcile(discovery: discovery, progressive: true, allowCorruptionRetry: false)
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
