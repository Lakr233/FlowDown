import Foundation
import os

/// Watches a data area's small-file folders (`Models/`, `MCP/`, `Templates/`, `ManagedModels/`, `Deleted/`) for foreign-device
/// additions, updates, conflict versions, and deletions, emitting affected `SmallFileKind` sets off the main thread.
///
/// iCloud data areas use `UbiquitousSmallFileScanner` (`NSMetadataQuery` on its own serial `OperationQueue`);
/// local data areas and sandboxed tests use `LocalSmallFileScanner` (5 lightweight `NSFilePresenter` directory
/// watchers registered strictly off-main via `DataAreaFilePresenterRegistry`).
public protocol SmallFileScanner: AnyObject, Sendable {
    func start(onChange: @escaping @Sendable (Set<SmallFileKind>) -> Void)
    func triggerScan(kinds: Set<SmallFileKind>)
    func stop()
    func stopAndWait()
    func stopAndWaitAsync() async
}

public extension SmallFileScanner {
    func stopAndWait() { stop() }
    func stopAndWaitAsync() async { stop() }
}

/// Chooses the production small-file scanner for a `DataArea`.
public enum SmallFileScanners {
    public static func make(for area: any DataArea) -> any SmallFileScanner {
        if area.kind == .iCloud, FileManager.default.isUbiquitousItem(at: area.rootURL) {
            return UbiquitousSmallFileScanner(area: area)
        }
        return LocalSmallFileScanner(area: area)
    }
}

// MARK: - Local Directory Watcher (NSFilePresenter via DataAreaFilePresenterRegistry)

/// Off-main `NSFilePresenter` directory watcher for `Models/`, `MCP/`, `Templates/`, `ManagedModels/`, and `Deleted/`.
///
/// Uses a dedicated private serial `OperationQueue` (NEVER `.main`) and routes every `addFilePresenter` /
/// `removeFilePresenter` call through `DataAreaFilePresenterRegistry` so main-thread callers never stall behind slow
/// coordinated I/O (commit 4.1 rule).
public final class LocalSmallFileScanner: SmallFileScanner, @unchecked Sendable {
    public let area: any DataArea
    public let presenterOperationQueue: OperationQueue

    private let scanQueue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var started = false
        var stopped = false
        var onChange: (@Sendable (Set<SmallFileKind>) -> Void)?
        var pendingKinds: Set<SmallFileKind> = []
        var pendingWork: DispatchWorkItem?
        var presenters: [SmallFileDirectoryPresenter] = []
    }

    public init(area: any DataArea) {
        self.area = area
        scanQueue = DispatchQueue(label: "wiki.qaq.flowdown.small-files-scanner.local.\(area.identity)", qos: .userInitiated)
        let opQueue = OperationQueue()
        opQueue.name = "wiki.qaq.flowdown.small-files-presenter.\(area.identity)"
        opQueue.maxConcurrentOperationCount = 1
        opQueue.qualityOfService = .userInitiated
        presenterOperationQueue = opQueue
    }

    deinit {
        stop()
    }

    public func start(onChange: @escaping @Sendable (Set<SmallFileKind>) -> Void) {
        let presentersToAdd: [SmallFileDirectoryPresenter] = state.withLock { s in
            guard !s.started, !s.stopped else { return [] }
            s.started = true
            s.onChange = onChange
            let entries: [(URL, Set<SmallFileKind>)] = [
                (area.modelsURL, [.model]),
                (area.mcpURL, [.mcp]),
                (area.templatesURL, [.template]),
                (area.managedModelsURL, [.managedModel]),
                (area.deletedURL, Set(SmallFileKind.allCases)),
            ]
            let made = entries.map { url, kinds in
                SmallFileDirectoryPresenter(url: url, queue: presenterOperationQueue) { [weak self] in
                    self?.scheduleDebouncedChange(kinds: kinds)
                }
            }
            s.presenters = made
            return made
        }
        guard !presentersToAdd.isEmpty else { return }
        for presenter in presentersToAdd {
            DataAreaFilePresenterRegistry.add(presenter)
        }
    }

    public func triggerScan(kinds: Set<SmallFileKind> = Set(SmallFileKind.allCases)) {
        guard !kinds.isEmpty else { return }
        scanQueue.async { [weak self] in
            guard let self else { return }
            let callback = state.withLock { $0.stopped ? nil : $0.onChange }
            callback?(kinds)
        }
    }

    public func stop() {
        let (presenters, pending) = state.withLock { s -> ([SmallFileDirectoryPresenter], DispatchWorkItem?) in
            s.stopped = true
            s.onChange = nil
            s.pendingKinds = []
            let p = s.presenters
            s.presenters = []
            let w = s.pendingWork
            s.pendingWork = nil
            return (p, w)
        }
        pending?.cancel()
        for presenter in presenters {
            presenter.deactivate()
            DataAreaFilePresenterRegistry.remove(presenter)
        }
    }

    public func stopAndWait() {
        stop()
        DataAreaFilePresenterRegistry.waitForPendingOperations()
        if !Thread.isMainThread { scanQueue.sync {} }
    }

    public func stopAndWaitAsync() async {
        stop()
        await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()
        await withCheckedContinuation { continuation in
            scanQueue.async { continuation.resume() }
        }
    }

    private func scheduleDebouncedChange(kinds: Set<SmallFileKind>) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let (callback, flushed) = state.withLock { s -> ((@Sendable (Set<SmallFileKind>) -> Void)?, Set<SmallFileKind>) in
                guard !s.stopped else { return (nil, []) }
                let k = s.pendingKinds
                s.pendingKinds = []
                s.pendingWork = nil
                return (s.onChange, k)
            }
            guard !flushed.isEmpty else { return }
            callback?(flushed)
        }
        let previous = state.withLock { s -> DispatchWorkItem? in
            guard !s.stopped else { return nil }
            s.pendingKinds.formUnion(kinds)
            let old = s.pendingWork
            s.pendingWork = work
            return old
        }
        previous?.cancel()
        guard !state.withLock({ $0.stopped }) else { return }
        scanQueue.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }
}

private final class SmallFileDirectoryPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let callbackState: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(url: URL, queue: OperationQueue, onChange: @escaping @Sendable () -> Void) {
        presentedItemURL = url
        presentedItemOperationQueue = queue
        callbackState = OSAllocatedUnfairLock(initialState: onChange)
        super.init()
    }

    func deactivate() {
        callbackState.withLock { $0 = nil }
    }

    private func notify() {
        callbackState.withLock { $0 }?()
    }

    func presentedItemDidChange() { notify() }
    func presentedSubitemDidChange(at _: URL) { notify() }
    func presentedSubitemDidAppear(at _: URL) { notify() }
    func presentedItemDidGain(_: NSFileVersion) { notify() }
    func presentedSubitem(at _: URL, didGain _: NSFileVersion) { notify() }
    func accommodatePresentedSubitemDeletion(at _: URL, completionHandler: @escaping ((any Error)?) -> Void) {
        completionHandler(nil)
        notify()
    }
    func presentedSubitem(at _: URL, didMoveTo _: URL) { notify() }
}

// MARK: - iCloud NSMetadataQuery Small-File Watcher

/// `NSMetadataQuery` watcher for small files (`Models/`, `MCP/`, `Templates/`, `ManagedModels/`, `Deleted/`) in an iCloud `DataArea`.
///
/// Runs all query notifications on its own serial `OperationQueue` (never main), requests background download
/// immediately for any not-downloaded small file or small-file marker (table 4), and exposes pure `parseItems` for
/// deterministic unit testing without live iCloud.
public final class UbiquitousSmallFileScanner: SmallFileScanner, @unchecked Sendable {
    public struct ParsedUpdate: Equatable, Sendable {
        public var affectedKinds: Set<SmallFileKind>
        public var notDownloadedURLs: [URL]
        public var hasStorageQuotaError: Bool

        public init(
            affectedKinds: Set<SmallFileKind> = [],
            notDownloadedURLs: [URL] = [],
            hasStorageQuotaError: Bool = false,
        ) {
            self.affectedKinds = affectedKinds
            self.notDownloadedURLs = notDownloadedURLs
            self.hasStorageQuotaError = hasStorageQuotaError
        }
    }

    public let area: any DataArea
    public let operationQueue: OperationQueue

    private let state = OSAllocatedUnfairLock(initialState: State())

    private final class MetadataQueryBox: @unchecked Sendable {
        let query: NSMetadataQuery
        init(_ query: NSMetadataQuery) { self.query = query }
    }

    private struct State {
        var started = false
        var stopped = false
        var query: MetadataQueryBox?
        var observers: [NSObjectProtocol] = []
        var onChange: (@Sendable (Set<SmallFileKind>) -> Void)?
    }

    /// Tracks previously seen small-file metadata and per-URL download backoff (operationQueue only).
    private nonisolated(unsafe) var tracker: DeltaTracker?

    /// Pure diff + exponential-backoff tracker for small-file `NSMetadataQuery` updates (unit-testable without iCloud).
    public struct DeltaTracker: Sendable {
        private struct Entry: Equatable, Sendable {
            var kind: SmallFileKind
            var downloadingStatus: String?
            var fileSize: Int64?
            var modificationDate: Date?
            var isQuotaError: Bool
            var downloadURL: URL?
        }

        private struct Backoff: Sendable {
            var attempts: Int
            var nextAllowedAt: Date
        }

        private let area: any DataArea
        private let deletedPrefix: String
        private let folderPrefixes: [(SmallFileKind, String)]
        private var entries: [String: Entry] = [:]
        private var downloadBackoff: [String: Backoff] = [:]
        private let baseBackoff: TimeInterval
        private let maxBackoff: TimeInterval

        public init(area: any DataArea, baseBackoff: TimeInterval = 15, maxBackoff: TimeInterval = 300) {
            self.area = area
            deletedPrefix = UbiquitousSmallFileScanner.normalizedPrefix(of: area.deletedURL)
            folderPrefixes = SmallFileKind.allCases.map {
                ($0, UbiquitousSmallFileScanner.normalizedPrefix(of: $0.folderURL(in: area)))
            }
            self.baseBackoff = baseBackoff
            self.maxBackoff = maxBackoff
        }

        public mutating func resetDownloadBackoff() {
            downloadBackoff.removeAll()
        }

        /// Processes a full snapshot (`NSMetadataQueryDidFinishGathering` or fallback) and emits ONLY kinds whose
        /// small-file metadata actually changed, plus not-downloaded URLs whose backoff window is due.
        public mutating func applyFull(
            _ items: [UbiquitousMetadataPackageScanner.MetadataItemSnapshot],
            now: Date = Date(),
        ) -> ParsedUpdate {
            var nextEntries: [String: Entry] = [:]
            var hasStorageQuotaError = false
            for item in items {
                guard let (path, entry) = classify(item) else { continue }
                if entry.isQuotaError { hasStorageQuotaError = true }
                nextEntries[path] = entry
            }

            var affected: Set<SmallFileKind> = []
            for (path, oldEntry) in entries where nextEntries[path] == nil {
                affected.insert(oldEntry.kind)
                if let url = oldEntry.downloadURL {
                    downloadBackoff.removeValue(forKey: url.standardizedFileURL.path)
                }
            }
            var dueDownloads: [URL] = []
            var seenDownloadPaths: Set<String> = []
            for (path, newEntry) in nextEntries {
                if entries[path] != newEntry {
                    affected.insert(newEntry.kind)
                }
                if let url = newEntry.downloadURL {
                    let key = url.standardizedFileURL.path
                    if seenDownloadPaths.insert(key).inserted, shouldRequestDownload(forKey: key, now: now) {
                        dueDownloads.append(url)
                    }
                } else if let oldURL = entries[path]?.downloadURL {
                    downloadBackoff.removeValue(forKey: oldURL.standardizedFileURL.path)
                }
            }
            entries = nextEntries
            dueDownloads.sort { $0.path < $1.path }
            return ParsedUpdate(
                affectedKinds: affected,
                notDownloadedURLs: dueDownloads,
                hasStorageQuotaError: hasStorageQuotaError,
            )
        }

        /// Processes an incremental `NSMetadataQueryDidUpdate` notification (`userInfo` added/changed/removed).
        public mutating func applyDelta(
            added: [UbiquitousMetadataPackageScanner.MetadataItemSnapshot],
            changed: [UbiquitousMetadataPackageScanner.MetadataItemSnapshot],
            removed: [URL],
            now: Date = Date(),
        ) -> ParsedUpdate {
            var affected: Set<SmallFileKind> = []
            var dueDownloads: [URL] = []
            var seenDownloadPaths: Set<String> = []

            for url in removed {
                guard UbiquitousSmallFileScanner.hasSmallFileExtension(url.lastPathComponent) else { continue }
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                if let old = entries.removeValue(forKey: path) {
                    affected.insert(old.kind)
                    if let dl = old.downloadURL {
                        downloadBackoff.removeValue(forKey: dl.standardizedFileURL.path)
                    }
                }
            }

            for item in added + changed {
                guard let (path, newEntry) = classify(item) else { continue }
                let oldEntry = entries[path]
                if oldEntry != newEntry {
                    entries[path] = newEntry
                    affected.insert(newEntry.kind)
                }
                if let url = newEntry.downloadURL {
                    let key = url.standardizedFileURL.path
                    if seenDownloadPaths.insert(key).inserted, shouldRequestDownload(forKey: key, now: now) {
                        dueDownloads.append(url)
                    }
                } else if let oldURL = oldEntry?.downloadURL {
                    downloadBackoff.removeValue(forKey: oldURL.standardizedFileURL.path)
                }
            }

            let hasQuotaError = entries.values.contains { $0.isQuotaError }
            dueDownloads.sort { $0.path < $1.path }
            return ParsedUpdate(
                affectedKinds: affected,
                notDownloadedURLs: dueDownloads,
                hasStorageQuotaError: hasQuotaError,
            )
        }

        private mutating func shouldRequestDownload(forKey key: String, now: Date) -> Bool {
            if let existing = downloadBackoff[key], now < existing.nextAllowedAt {
                return false
            }
            let attempts = (downloadBackoff[key]?.attempts ?? 0) + 1
            let delay = ConversationDownloadRequester.exponentialDelay(
                base: baseBackoff,
                cap: maxBackoff,
                exponent: attempts - 1,
            )
            downloadBackoff[key] = Backoff(attempts: attempts, nextAllowedAt: now.addingTimeInterval(delay))
            return true
        }

        private func classify(_ item: UbiquitousMetadataPackageScanner.MetadataItemSnapshot) -> (String, Entry)? {
            // Cheap filename check before calling `resolvingSymlinksInPath()` (avoids syscalls on conversation items).
            guard UbiquitousSmallFileScanner.hasSmallFileExtension(item.url.lastPathComponent) else { return nil }
            let resolvedPath = item.url.standardizedFileURL.resolvingSymlinksInPath().path
            let isNotDownloaded = item.downloadingStatus == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded

            if resolvedPath.hasPrefix(deletedPrefix) {
                let rel = String(resolvedPath.dropFirst(deletedPrefix.count))
                guard !rel.isEmpty, !rel.contains("/") else { return nil }
                let targetName = DataAreaItems.placeholderTarget(rel) ?? rel
                guard let parsed = SmallFileKind.parseMarkerName(targetName) else { return nil }
                let downloadURL: URL? = (isNotDownloaded || DataAreaItems.placeholderTarget(rel) != nil)
                    ? area.deletedURL.appendingPathComponent(targetName, isDirectory: false)
                    : nil
                return (resolvedPath, Entry(
                    kind: parsed.kind,
                    downloadingStatus: item.downloadingStatus,
                    fileSize: item.fileSize,
                    modificationDate: item.modificationDate,
                    isQuotaError: item.isQuotaError,
                    downloadURL: downloadURL,
                ))
            }

            for (kind, prefix) in folderPrefixes where resolvedPath.hasPrefix(prefix) {
                let rel = String(resolvedPath.dropFirst(prefix.count))
                guard !rel.isEmpty, !rel.contains("/") else { return nil }
                let targetName = DataAreaItems.placeholderTarget(rel) ?? rel
                guard kind.parseFileName(targetName) != nil else { return nil }
                let downloadURL: URL? = (isNotDownloaded || DataAreaItems.placeholderTarget(rel) != nil)
                    ? kind.folderURL(in: area).appendingPathComponent(targetName, isDirectory: false)
                    : nil
                return (resolvedPath, Entry(
                    kind: kind,
                    downloadingStatus: item.downloadingStatus,
                    fileSize: item.fileSize,
                    modificationDate: item.modificationDate,
                    isQuotaError: item.isQuotaError,
                    downloadURL: downloadURL,
                ))
            }
            return nil
        }
    }

    public init(area: any DataArea) {
        self.area = area
        let queue = OperationQueue()
        queue.name = "wiki.qaq.flowdown.small-files-metadata-query.\(area.identity)"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        operationQueue = queue
    }

    deinit {
        stop()
    }

    /// Configures an `NSMetadataQuery` strictly filtered to small-file extensions (`.fdmodel`, `.fdmcp`, `.fdtemplate`,
    /// `.fdmm` and their `.icloud` placeholders) so conversation updates never wake or rescan this query.
    public func makeMetadataQuery() -> NSMetadataQuery {
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDataScope]
        let predicates = SmallFileKind.allCases.flatMap { kind -> [NSPredicate] in
            let ext = "." + kind.fileExtension
            return [
                NSPredicate(format: "%K ENDSWITH[c] %@", NSMetadataItemFSNameKey, ext),
                NSPredicate(format: "%K ENDSWITH[c] %@", NSMetadataItemFSNameKey, ext + DataAreaItems.placeholderSuffix),
            ]
        }
        query.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: predicates)
        query.operationQueue = operationQueue
        return query
    }

    public func start(onChange: @escaping @Sendable (Set<SmallFileKind>) -> Void) {
        let queryBox = MetadataQueryBox(makeMetadataQuery())
        let shouldStart = state.withLock { s -> Bool in
            guard !s.started, !s.stopped else { return false }
            s.started = true
            s.onChange = onChange
            s.query = queryBox
            let center = NotificationCenter.default
            let gathered = center.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: queryBox.query, queue: operationQueue) { [weak self] _ in
                self?.processQueryResults()
            }
            let updated = center.addObserver(forName: .NSMetadataQueryDidUpdate, object: queryBox.query, queue: operationQueue) { [weak self] note in
                self?.processQueryUpdate(note.userInfo)
            }
            let netRecovered = center.addObserver(forName: ConversationDownloadRequester.networkDidRecoverNotification, object: nil, queue: operationQueue) { [weak self] _ in
                self?.handleNetworkRecovery()
            }
            s.observers = [gathered, updated, netRecovered]
            return true
        }
        guard shouldStart else { return }
        operationQueue.addOperation {
            queryBox.query.start()
        }
    }

    public func triggerScan(kinds: Set<SmallFileKind> = Set(SmallFileKind.allCases)) {
        operationQueue.addOperation { [weak self] in
            guard let self else { return }
            let callback = state.withLock { $0.stopped ? nil : $0.onChange }
            if !kinds.isEmpty { callback?(kinds) }
        }
    }

    public func stop() {
        let (queryBox, observers) = state.withLock { s -> (MetadataQueryBox?, [NSObjectProtocol]) in
            s.stopped = true
            s.onChange = nil
            let q = s.query
            s.query = nil
            let obs = s.observers
            s.observers = []
            return (q, obs)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let queryBox {
            operationQueue.addOperation { queryBox.query.stop() }
        }
    }

    public func stopAndWait() {
        stop()
        if !Thread.isMainThread { operationQueue.waitUntilAllOperationsAreFinished() }
    }

    public func stopAndWaitAsync() async {
        stop()
        await withCheckedContinuation { continuation in
            operationQueue.addOperation { continuation.resume() }
        }
    }

    private func handleNetworkRecovery() {
        guard !state.withLock({ $0.stopped }) else { return }
        tracker?.resetDownloadBackoff()
        processQueryResults()
    }

    private static func snapshot(of item: NSMetadataItem) -> UbiquitousMetadataPackageScanner.MetadataItemSnapshot? {
        guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else { return nil }
        let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
        let size = (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.int64Value
        let modDate = item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date
        let uploadingError = item.value(forAttribute: NSMetadataUbiquitousItemUploadingErrorKey) as? Error
        return UbiquitousMetadataPackageScanner.MetadataItemSnapshot(
            url: url,
            downloadingStatus: status,
            fileSize: size,
            modificationDate: modDate,
            uploadingError: uploadingError,
        )
    }

    private func ensureTracker() -> DeltaTracker {
        if let existing = tracker { return existing }
        let created = DeltaTracker(area: area)
        tracker = created
        return created
    }

    private func deliver(_ parsed: ParsedUpdate, callback: @Sendable (Set<SmallFileKind>) -> Void) {
        if parsed.hasStorageQuotaError {
            DataAreaStorageQuotaTracker.shared.updateMetadataQuotaStatus(
                hasQuotaError: true,
                forAreaRoot: area.rootURL,
                clearWriteErrors: false,
            )
        }
        for url in parsed.notDownloadedURLs {
            try? area.startDownloading(url)
        }
        if !parsed.affectedKinds.isEmpty {
            callback(parsed.affectedKinds)
        }
    }

    private func processQueryUpdate(_ userInfo: [AnyHashable: Any]?) {
        let callback = state.withLock { $0.stopped ? nil : $0.onChange }
        guard let callback else { return }
        func items(_ key: String) -> [UbiquitousMetadataPackageScanner.MetadataItemSnapshot]? {
            guard let value = userInfo?[key] else { return [] }
            guard let raw = value as? [NSMetadataItem] else { return nil }
            let snaps = raw.compactMap(Self.snapshot(of:))
            return snaps.count == raw.count ? snaps : nil
        }
        guard tracker != nil,
              userInfo != nil,
              let added = items(NSMetadataQueryUpdateAddedItemsKey),
              let changed = items(NSMetadataQueryUpdateChangedItemsKey),
              let removed = items(NSMetadataQueryUpdateRemovedItemsKey),
              !(added.isEmpty && changed.isEmpty && removed.isEmpty)
        else {
            processQueryResults()
            return
        }
        var current = ensureTracker()
        let parsed = current.applyDelta(added: added, changed: changed, removed: removed.map(\.url))
        tracker = current
        deliver(parsed, callback: callback)
    }

    private func processQueryResults() {
        let (queryBox, callback) = state.withLock { s -> (MetadataQueryBox?, (@Sendable (Set<SmallFileKind>) -> Void)?) in
            guard !s.stopped else { return (nil, nil) }
            return (s.query, s.onChange)
        }
        guard let query = queryBox?.query, let callback else { return }
        query.disableUpdates()
        let snapshots = (query.results as? [NSMetadataItem] ?? []).compactMap(Self.snapshot(of:))
        query.enableUpdates()
        var current = ensureTracker()
        let parsed = current.applyFull(snapshots)
        tracker = current
        deliver(parsed, callback: callback)
    }

    /// Cheap filename suffix check so conversation items never incur `resolvingSymlinksInPath()` syscalls.
    public static func hasSmallFileExtension(_ fileName: String) -> Bool {
        let candidate = (DataAreaItems.placeholderTarget(fileName) ?? fileName).lowercased()
        for kind in SmallFileKind.allCases {
            if candidate.hasSuffix("." + kind.fileExtension) { return true }
        }
        return false
    }

    /// Pure parser mapping `NSMetadataItem` snapshots to affected small-file kinds and immediate download targets.
    public static func parseItems(
        _ items: [UbiquitousMetadataPackageScanner.MetadataItemSnapshot],
        in area: any DataArea,
    ) -> ParsedUpdate {
        let deletedPrefix = normalizedPrefix(of: area.deletedURL)
        let folderPrefixes: [(SmallFileKind, String)] = SmallFileKind.allCases.map {
            ($0, normalizedPrefix(of: $0.folderURL(in: area)))
        }
        var affected: Set<SmallFileKind> = []
        var toDownload: [URL] = []
        var seenDownloadPaths: Set<String> = []
        var hasStorageQuotaError = false

        func recordDownload(_ url: URL) {
            let key = url.standardizedFileURL.path
            if seenDownloadPaths.insert(key).inserted { toDownload.append(url) }
        }

        for item in items {
            guard hasSmallFileExtension(item.url.lastPathComponent) else { continue }
            let resolvedPath = item.url.standardizedFileURL.resolvingSymlinksInPath().path
            let isNotDownloaded = item.downloadingStatus == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded

            if resolvedPath.hasPrefix(deletedPrefix) {
                if item.isQuotaError { hasStorageQuotaError = true }
                let rel = String(resolvedPath.dropFirst(deletedPrefix.count))
                guard !rel.isEmpty, !rel.contains("/") else { continue }
                let targetName = DataAreaItems.placeholderTarget(rel) ?? rel
                guard let parsed = SmallFileKind.parseMarkerName(targetName) else { continue }
                affected.insert(parsed.kind)
                if isNotDownloaded || DataAreaItems.placeholderTarget(rel) != nil {
                    recordDownload(area.deletedURL.appendingPathComponent(targetName, isDirectory: false))
                }
                continue
            }

            for (kind, prefix) in folderPrefixes where resolvedPath.hasPrefix(prefix) {
                if item.isQuotaError { hasStorageQuotaError = true }
                let rel = String(resolvedPath.dropFirst(prefix.count))
                guard !rel.isEmpty, !rel.contains("/") else { continue }
                let targetName = DataAreaItems.placeholderTarget(rel) ?? rel
                guard kind.parseFileName(targetName) != nil else { continue }
                affected.insert(kind)
                if isNotDownloaded || DataAreaItems.placeholderTarget(rel) != nil {
                    recordDownload(kind.folderURL(in: area).appendingPathComponent(targetName, isDirectory: false))
                }
                break
            }
        }
        toDownload.sort { $0.path < $1.path }
        return ParsedUpdate(affectedKinds: affected, notDownloadedURLs: toDownload, hasStorageQuotaError: hasStorageQuotaError)
    }

    private static func normalizedPrefix(of url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasSuffix("/") ? path : path + "/"
    }
}
