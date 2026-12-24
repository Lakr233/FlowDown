import Foundation
import os

/// Metadata for one `.fdconv` package discovered in a data area (no package contents read).
public struct DataAreaPackageSnapshot: Equatable, Hashable, Sendable {
    /// Relative path under `Conversations/` (`yyyy-MM/yyyy-MM-dd/HH-mm-ss-<id8>.fdconv`).
    public let relativePath: String
    /// Full package URL on disk.
    public let packageURL: URL
    /// True when the package and its `conversation.jsonl` are downloaded locally.
    public let isDownloaded: Bool
    /// Size in bytes of `conversation.jsonl` when downloaded (`-1` when not downloaded).
    public let jsonlSize: Int64
    /// Modification date in milliseconds of `conversation.jsonl` when downloaded (`-1` when not downloaded).
    public let jsonlMtimeMs: Int64
    /// Creation timestamp in milliseconds parsed from the relative path (UTC), if available.
    public let pathCreatedMs: Int64?
    /// iCloud says it keeps another device's version of the package beside it, not merged yet.
    public var hasUnresolvedConflicts: Bool

    public init(
        relativePath: String,
        packageURL: URL,
        isDownloaded: Bool,
        jsonlSize: Int64,
        jsonlMtimeMs: Int64,
        pathCreatedMs: Int64? = nil,
        hasUnresolvedConflicts: Bool = false,
    ) {
        self.hasUnresolvedConflicts = hasUnresolvedConflicts
        self.relativePath = relativePath
        self.packageURL = packageURL
        self.isDownloaded = isDownloaded
        self.jsonlSize = jsonlSize
        self.jsonlMtimeMs = jsonlMtimeMs
        self.pathCreatedMs = pathCreatedMs ?? ConversationPackage.creationMilliseconds(fromRelativePath: relativePath)
    }

    public var monthKey: String { ConversationPackage.monthKey(fromRelativePath: relativePath) }
}

/// One point-in-time snapshot of all conversation packages and deletion markers discovered in a data area.
public struct DataAreaDiscovery: Equatable, Sendable {
    /// Packages sorted newest-first (`pathCreatedMs` descending, then `relativePath` descending).
    public var packages: [DataAreaPackageSnapshot]
    /// Lowercased conversation ids whose deletion marker in `Deleted/` is downloaded locally.
    public var deletedIds: Set<String>
    /// Lowercased conversation ids whose deletion marker in `Deleted/` is in iCloud and not downloaded yet
    /// (download is requested; never applied as deleted until downloaded).
    public var undownloadedDeletedIds: Set<String>
    /// True when `NSMetadataQuery` reported a storage-quota uploading error on any item in the data area.
    public var hasStorageQuotaError: Bool
    /// True only when this discovery inspected ubiquitous item metadata (`NSMetadataQuery`) and therefore
    /// authoritatively knows whether storage-quota uploading errors exist. Local directory scans leave this false so
    /// `reconcileNow()` never clears an active quota-full status reported by `NSMetadataQuery`.
    public var reportsStorageQuotaStatus: Bool
    /// Why iCloud could not download a package not on this device, by relative path, as the metadata query reports it
    /// (`NSMetadataUbiquitousItemDownloadingErrorKey`); nil when this discovery did not look (a directory scan).
    public var downloadFailures: [String: String]?

    public init(
        packages: [DataAreaPackageSnapshot] = [],
        deletedIds: Set<String> = [],
        undownloadedDeletedIds: Set<String> = [],
        hasStorageQuotaError: Bool = false,
        reportsStorageQuotaStatus: Bool = false,
        downloadFailures: [String: String]? = nil,
    ) {
        self.packages = packages
        self.deletedIds = deletedIds
        self.undownloadedDeletedIds = undownloadedDeletedIds
        self.hasStorageQuotaError = hasStorageQuotaError
        self.reportsStorageQuotaStatus = reportsStorageQuotaStatus
        self.downloadFailures = downloadFailures
    }
}

/// Discovers `.fdconv` packages and deletion markers in a data area and emits live updates off the main thread.
///
/// iCloud data areas use `UbiquitousMetadataPackageScanner` (`NSMetadataQuery` with `NSMetadataQueryUbiquitousDataScope`);
/// local data areas and tests use `LocalDirectoryPackageScanner` (or a fake scanner) behind this same protocol.
public protocol DataAreaPackageScanner: AnyObject, Sendable {
    /// Performs an on-demand metadata scan of the data area (off the main thread).
    func scan() -> DataAreaDiscovery
    /// Starts observing live changes, off main: the initial discovery and every full look go to `onUpdate`, what changed
    /// since to `onDelta`.
    func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta: @escaping @Sendable (DataAreaDelta) -> Void)
    /// Triggers an asynchronous rescan and delivers the result to the registered `onUpdate` callback.
    func triggerScan()
    /// Looks once, metadata only, for changes nothing told of (made while the app was suspended).
    func checkForChanges()
    /// The packages of open conversations (relative paths), whose files are watched themselves.
    func setOpenPackages(_ paths: Set<String>)
    /// Stops observing live changes and releases any presenters, descriptors or queries.
    func stop()
}

public extension DataAreaPackageScanner {
    func checkForChanges() { triggerScan() }
    func setOpenPackages(_: Set<String>) {}
}

/// Chooses the production scanner for a `DataArea`.
public enum DataAreaPackageScanners {
    public static func make(for area: any DataArea) -> any DataAreaPackageScanner {
        if area.kind == .iCloud, FileManager.default.isUbiquitousItem(at: area.rootURL) {
            return UbiquitousMetadataPackageScanner(area: area)
        }
        return LocalDirectoryPackageScanner(area: area)
    }
}

// MARK: - Local Directory Scanner

/// Metadata-only directory scanner for `LocalDataArea` and sandboxed tests behind `DataAreaPackageScanner`.
///
/// Uses `DataAreaItems.list(in:)` so iOS 17 `.icloud` placeholders are recognized as not downloaded without ever
/// deleting or modifying them, and stats `conversation.jsonl` via `URLResourceValues` without reading file contents.
/// Watches the folders themselves (`LocalPackageTree`) and attaches two lightweight `NSFilePresenter` directory watchers
/// on `Conversations/` and `Deleted/` (on a private serial `OperationQueue`, never the main queue), which also tell of
/// coordinated writes in folders beyond the descriptor limit. Either way only the place that changed is looked at.
public final class LocalDirectoryPackageScanner: DataAreaPackageScanner, @unchecked Sendable {
    public let conversationsURL: URL
    public let deletedURL: URL
    public let presenterOperationQueue: OperationQueue

    private let scanQueue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var started = false
        var stopped = false
        var onUpdate: (@Sendable (DataAreaDiscovery) -> Void)?
        var onDelta: (@Sendable (DataAreaDelta) -> Void)?
        var presenters: [DirectoryPresenter] = []
        /// Places something happened in, looked at together after a moment (a move touches two folders).
        var places: Set<LocalPackageTree.Place> = []
        var isLookScheduled = false
    }

    /// Scan queue only, but for `stop()`.
    private nonisolated(unsafe) var tree: LocalPackageTree!
    /// Packages that just appeared or changed, looked at again until they stay the same: another process may still be
    /// writing them, and their folder does not tell (scan queue only).
    private nonisolated(unsafe) var settling: [String: Int] = [:]
    private static let settlingDelays: [TimeInterval] = [0.5, 1, 2, 4, 8]

    public convenience init(area: any DataArea) {
        self.init(area: area, descriptorLimit: LocalPackageTree.defaultDescriptorLimit)
    }

    init(area: any DataArea, descriptorLimit: Int) {
        conversationsURL = area.conversationsURL.standardizedFileURL
        deletedURL = area.deletedURL.standardizedFileURL
        scanQueue = DispatchQueue(label: "wiki.qaq.flowdown.index-scanner.local.\(area.identity)", qos: .default)
        let opQueue = OperationQueue()
        opQueue.name = "wiki.qaq.flowdown.index-presenter.\(area.identity)"
        opQueue.maxConcurrentOperationCount = 1
        opQueue.qualityOfService = .default
        presenterOperationQueue = opQueue
        tree = LocalPackageTree(conversationsURL: conversationsURL, deletedURL: deletedURL, queue: scanQueue, descriptorLimit: descriptorLimit) { [weak self] place in
            self?.somethingChanged(in: [place])
        }
    }

    deinit {
        stop()
    }

    public func scan() -> DataAreaDiscovery {
        Self.scanDirectories(conversationsURL: conversationsURL, deletedURL: deletedURL)
    }

    public func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta: @escaping @Sendable (DataAreaDelta) -> Void) {
        let presenters = state.withLock { s -> [DirectoryPresenter]? in
            guard !s.started, !s.stopped else { return nil }
            s.started = true
            s.onUpdate = onUpdate
            s.onDelta = onDelta
            s.presenters = [conversationsURL, deletedURL].map { folder in
                DirectoryPresenter(url: folder, queue: presenterOperationQueue) { [weak self] url in
                    guard let self else { return }
                    somethingChanged(in: [place(of: url)])
                }
            }
            return s.presenters
        }
        guard let presenters else { return }
        for presenter in presenters { DataAreaFilePresenterRegistry.add(presenter) }
        triggerScan()
    }

    public func triggerScan() {
        scanQueue.async { [weak self] in
            guard let self, !isStopped else { return }
            _ = tree.check([.everything])
            let callback = state.withLock { $0.stopped ? nil : $0.onUpdate }
            callback?(tree.discovery)
            settleLater(tree.incomplete)
        }
    }

    public func checkForChanges() { somethingChanged(in: [.everything]) }

    public func setOpenPackages(_ paths: Set<String>) {
        scanQueue.async { [weak self] in
            guard let self, !isStopped else { return }
            tree.setOpenPackages(paths)
            // What was written just before the watch began.
            if !paths.isEmpty { somethingChanged(in: Set(paths.map { .package($0) })) }
        }
    }

    public func stop() {
        let presenters = state.withLock { s -> [DirectoryPresenter] in
            s.stopped = true
            s.onUpdate = nil
            s.onDelta = nil
            defer { s.presenters = [] }
            return s.presenters
        }
        tree.stop()
        for presenter in presenters { DataAreaFilePresenterRegistry.remove(presenter) }
    }

    private var isStopped: Bool { state.withLock { $0.stopped } }

    private func somethingChanged(in places: Set<LocalPackageTree.Place>) {
        let schedule = state.withLock { s -> Bool in
            guard !s.stopped, s.started else { return false }
            s.places.formUnion(places)
            guard !s.isLookScheduled else { return false }
            s.isLookScheduled = true
            return true
        }
        guard schedule else { return }
        scanQueue.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
            guard let self else { return }
            let places = state.withLock { s -> Set<LocalPackageTree.Place> in
                s.isLookScheduled = false
                defer { s.places = [] }
                return s.places
            }
            look(at: places)
        }
    }

    private func look(at places: Set<LocalPackageTree.Place>) {
        guard !isStopped else { return }
        let delta = tree.check(places)
        if !delta.isEmpty { state.withLock { $0.stopped ? nil : $0.onDelta }?(delta) }
        for package in delta.packages where settling[package.relativePath] == Self.settlingDelays.count { settling[package.relativePath] = nil }
        settleLater(tree.incomplete.union(delta.packages.lazy.filter(\.isDownloaded).map(\.relativePath)))
    }

    private func settleLater(_ paths: Set<String>) {
        for path in paths where settling[path] == nil { settle(path, look: 0) }
    }

    private func settle(_ path: String, look: Int) {
        guard look < Self.settlingDelays.count else {
            // A package that stays without its jsonl is not looked at for ever; its folder tells when it changes.
            settling[path] = tree.incomplete.contains(path) ? look : nil
            return
        }
        settling[path] = look
        scanQueue.asyncAfter(deadline: .now() + Self.settlingDelays[look]) { [weak self] in
            guard let self, !isStopped else { return }
            let delta = tree.check([.package(path)])
            if !delta.isEmpty { state.withLock { $0.stopped ? nil : $0.onDelta }?(delta) }
            if delta.isEmpty, !tree.incomplete.contains(path) { settling[path] = nil } else { settle(path, look: look + 1) }
        }
    }

    /// Where a changed item is; everything when it is not known.
    private func place(of url: URL) -> LocalPackageTree.Place {
        func plain(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            return path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        }
        let path = plain(url)
        let deleted = plain(deletedURL)
        if path == deleted || path.hasPrefix(deleted + "/") { return .markers }
        let root = plain(conversationsURL) + "/"
        guard path.hasPrefix(root) else { return .everything }
        let parts = path.dropFirst(root.count).split(separator: "/").map(String.init)
        switch parts.count {
        case 0: return .everything
        case 1: return .month(parts[0])
        case 2: return .day(parts[0] + "/" + parts[1])
        default:
            let name = DataAreaItems.placeholderTarget(parts[2]) ?? parts[2]
            guard name.hasSuffix("." + ConversationFileFormat.packageExtension) else { return .day(parts[0] + "/" + parts[1]) }
            return .package("\(parts[0])/\(parts[1])/\(name)")
        }
    }

    /// Scans `conversationsURL` and `deletedURL` using metadata-only resource values (never reads jsonl contents).
    public static func scanDirectories(conversationsURL: URL, deletedURL: URL) -> DataAreaDiscovery {
        var deletedIds: Set<String> = []
        var undownloadedDeletedIds: Set<String> = []
        for item in DataAreaItems.list(in: deletedURL) where !item.isDirectory {
            let id = item.name.lowercased()
            guard ConversationDeletion.isValidMarkerConversationId(id) else { continue }
            switch item.status {
            case .downloaded:
                deletedIds.insert(id)
            case .notDownloaded:
                undownloadedDeletedIds.insert(id)
            case .missing:
                break
            }
        }

        var packages: [DataAreaPackageSnapshot] = []
        let monthFolders = DataAreaItems.list(in: conversationsURL)
            .filter { $0.isDirectory && $0.status == .downloaded }
            .sorted { $0.name > $1.name }

        for month in monthFolders {
            let dayFolders = DataAreaItems.list(in: month.url)
                .filter { $0.isDirectory && $0.status == .downloaded }
                .sorted { $0.name > $1.name }
            for day in dayFolders {
                for item in DataAreaItems.list(in: day.url) where item.url.pathExtension == ConversationFileFormat.packageExtension {
                    let relPath = "\(month.name)/\(day.name)/\(item.name)"
                    if let snapshot = snapshot(forPackageURL: item.url, relativePath: relPath, packageStatus: item.status) {
                        packages.append(snapshot)
                    }
                }
            }
        }
        packages.sort(by: Self.isNewerPackage)
        return DataAreaDiscovery(packages: packages, deletedIds: deletedIds, undownloadedDeletedIds: undownloadedDeletedIds)
    }

    static func snapshot(forPackageURL packageURL: URL, relativePath: String, packageStatus: DataAreaItemStatus) -> DataAreaPackageSnapshot? {
        switch packageStatus {
        case .missing:
            return nil
        case .notDownloaded:
            return DataAreaPackageSnapshot(
                relativePath: relativePath,
                packageURL: packageURL,
                isDownloaded: false,
                jsonlSize: -1,
                jsonlMtimeMs: -1,
            )
        case .downloaded:
            let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
            switch DataAreaItems.status(of: jsonlURL) {
            case .missing:
                return nil
            case .notDownloaded:
                return DataAreaPackageSnapshot(
                    relativePath: relativePath,
                    packageURL: packageURL,
                    isDownloaded: false,
                    jsonlSize: -1,
                    jsonlMtimeMs: -1,
                )
            case .downloaded:
                let stat = jsonlStat(of: jsonlURL)
                return DataAreaPackageSnapshot(
                    relativePath: relativePath,
                    packageURL: packageURL,
                    isDownloaded: true,
                    jsonlSize: stat.size,
                    jsonlMtimeMs: stat.mtimeMs,
                )
            }
        }
    }

    static func jsonlStat(of jsonlURL: URL) -> (size: Int64, mtimeMs: Int64) {
        var fresh = URL(fileURLWithPath: jsonlURL.path, isDirectory: false)
        fresh.removeAllCachedResourceValues()
        let values = try? fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values?.fileSize ?? 0)
        let mtimeMs: Int64 = if let date = values?.contentModificationDate {
            Int64((date.timeIntervalSince1970 * 1000).rounded())
        } else {
            0
        }
        return (size, mtimeMs)
    }

    static func isNewerPackage(_ lhs: DataAreaPackageSnapshot, _ rhs: DataAreaPackageSnapshot) -> Bool {
        let lt = lhs.pathCreatedMs ?? .min
        let rt = rhs.pathCreatedMs ?? .min
        if lt != rt { return lt > rt }
        return lhs.relativePath > rhs.relativePath
    }
}

/// Minimal `NSFilePresenter` watching a directory for coordinated subitem changes on its own serial queue.
private final class DirectoryPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let folder: URL
    private let onChange: @Sendable (URL) -> Void

    init(url: URL, queue: OperationQueue, onChange: @escaping @Sendable (URL) -> Void) {
        folder = url
        presentedItemURL = url
        presentedItemOperationQueue = queue
        self.onChange = onChange
        super.init()
    }

    func presentedItemDidChange() { onChange(folder) }
    func presentedSubitemDidChange(at url: URL) { onChange(url) }
    func presentedSubitemDidAppear(at url: URL) { onChange(url) }
    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping ((any Error)?) -> Void) {
        completionHandler(nil)
        onChange(url)
    }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) {
        onChange(oldURL)
        onChange(newURL)
    }
}

// MARK: - iCloud NSMetadataQuery Scanner

/// `NSMetadataQuery` scanner for an iCloud `DataArea` (`NSMetadataQueryUbiquitousDataScope`).
///
/// Runs all query notifications and item parsing on its own private serial `OperationQueue` (never the main thread).
/// Pure item parsing (`discovery(from:conversationsURL:deletedURL:)`) is exposed for unit testing without live iCloud.
public final class UbiquitousMetadataPackageScanner: DataAreaPackageScanner, @unchecked Sendable {
    /// Snapshot of the `NSMetadataItem` attributes needed for discovery (enables unit tests without live iCloud).
    public struct MetadataItemSnapshot: Equatable, Sendable {
        public let url: URL
        /// `NSMetadataUbiquitousItemDownloadingStatusKey` value, or nil if unavailable.
        public let downloadingStatus: String?
        public let fileSize: Int64?
        public let modificationDate: Date?
        /// Whether `NSMetadataUbiquitousItemUploadingErrorKey` indicates an iCloud storage quota error.
        public let isQuotaError: Bool
        /// `NSMetadataUbiquitousItemIsUploadedKey`, or nil if unavailable.
        public let isUploaded: Bool?
        /// True when `isUploaded` reports the item has local changes not yet in iCloud.
        /// Display only: feeds the sidebar "Uploading N conversations" count, never sync decisions.
        public var isAwaitingUpload: Bool { isUploaded == false }
        /// `NSMetadataUbiquitousItemUploadingErrorKey`: domain and code, for the log.
        public let uploadingError: String?
        /// `NSMetadataUbiquitousItemDownloadingErrorKey`: why iCloud could not download the item.
        public let downloadingError: String?
        /// `NSMetadataUbiquitousItemHasUnresolvedConflictsKey`.
        public let hasUnresolvedConflicts: Bool

        public init(
            url: URL,
            downloadingStatus: String?,
            fileSize: Int64? = nil,
            modificationDate: Date? = nil,
            uploadingError: Error? = nil,
            isQuotaError: Bool = false,
            isUploaded: Bool? = nil,
            downloadingError: Error? = nil,
            hasUnresolvedConflicts: Bool = false,
        ) {
            self.hasUnresolvedConflicts = hasUnresolvedConflicts
            self.url = url
            self.downloadingStatus = downloadingStatus
            self.fileSize = fileSize
            self.modificationDate = modificationDate
            self.isQuotaError = isQuotaError || DataAreaStorageQuotaError.isQuotaError(uploadingError)
            self.isUploaded = isUploaded
            self.uploadingError = uploadingError?.logCode
            self.downloadingError = downloadingError?.localizedDescription
        }
    }

    public let conversationsURL: URL
    public let deletedURL: URL
    public let operationQueue: OperationQueue

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// A query still gathering after this long is logged: no index pass runs before it finishes.
    private static let gatheringWarningDelay: TimeInterval = 60

    private final class MetadataQueryBox: @unchecked Sendable {
        let query: NSMetadataQuery
        init(_ query: NSMetadataQuery) { self.query = query }
    }

    private struct State {
        var started = false
        var stopped = false
        var gathered = false
        var query: MetadataQueryBox?
        var observers: [NSObjectProtocol] = []
        var onUpdate: (@Sendable (DataAreaDiscovery) -> Void)?
        var onDelta: (@Sendable (DataAreaDelta) -> Void)?
    }

    /// The query's items as last told (operation queue only).
    private nonisolated(unsafe) var listing: UbiquitousPackageListing?

    public init(area: any DataArea) {
        conversationsURL = area.conversationsURL.standardizedFileURL
        deletedURL = area.deletedURL.standardizedFileURL
        let queue = OperationQueue()
        queue.name = "wiki.qaq.flowdown.index-metadata-query.\(area.identity)"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        operationQueue = queue
    }

    deinit {
        stop()
    }

    /// Configures a new `NSMetadataQuery` scoped to `NSMetadataQueryUbiquitousDataScope` on `operationQueue`.
    public func makeMetadataQuery() -> NSMetadataQuery {
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDataScope]
        query.predicate = NSPredicate(format: "%K LIKE '*'", NSMetadataItemFSNameKey)
        query.operationQueue = operationQueue
        return query
    }

    public func scan() -> DataAreaDiscovery {
        LocalDirectoryPackageScanner.scanDirectories(conversationsURL: conversationsURL, deletedURL: deletedURL)
    }

    public func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta: @escaping @Sendable (DataAreaDelta) -> Void) {
        let queryBox = MetadataQueryBox(makeMetadataQuery())
        let startedAt = Date()
        let shouldStart = state.withLock { s -> Bool in
            guard !s.started, !s.stopped else { return false }
            s.started = true
            s.onUpdate = onUpdate
            s.onDelta = onDelta
            s.query = queryBox
            let center = NotificationCenter.default
            let gathered = center.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: queryBox.query, queue: operationQueue) { [weak self] _ in
                self?.noteGathered(since: startedAt)
                self?.processQueryResults()
            }
            let updated = center.addObserver(forName: .NSMetadataQueryDidUpdate, object: queryBox.query, queue: operationQueue) { [weak self] note in
                self?.processQueryUpdate(note.userInfo)
            }
            s.observers = [gathered, updated]
            return true
        }
        guard shouldStart else { return }
        operationQueue.addOperation {
            if !queryBox.query.start() {
                Logger.database.errorFile("[Index] the iCloud listing of conversations could not be started")
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.gatheringWarningDelay) { [weak self] in
            guard let self, state.withLock({ !$0.stopped && !$0.gathered }) else { return }
            Logger.database.errorFile("[Index] iCloud listing of conversations has not finished gathering after \(Int(Self.gatheringWarningDelay)) s")
        }
    }

    private func noteGathered(since startedAt: Date) {
        let isFirst = state.withLock { s -> Bool in
            defer { s.gathered = true }
            return !s.gathered
        }
        guard isFirst else { return }
        Logger.database.infoFile("[Index] iCloud listing of conversations finished gathering after \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) s")
    }

    /// The query keeps telling of changes; its whole answer is looked at again, once there is one.
    public func checkForChanges() {
        guard state.withLock({ $0.gathered && !$0.stopped }) else { return }
        triggerScan()
    }

    public func triggerScan() {
        operationQueue.addOperation { [weak self] in
            self?.processQueryResults()
        }
    }

    public func stop() {
        let (queryBox, observers) = state.withLock { s -> (MetadataQueryBox?, [NSObjectProtocol]) in
            s.stopped = true
            s.onUpdate = nil
            s.onDelta = nil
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
            DataAreaUploadActivityTracker.shared.update(
                pendingConversationCount: 0,
                forAreaRoot: conversationsURL.deletingLastPathComponent(),
            )
        }
    }

    /// Every item of the query: once it finished gathering, and when asked for.
    private func processQueryResults() {
        let (queryBox, callback) = state.withLock { s -> (MetadataQueryBox?, (@Sendable (DataAreaDiscovery) -> Void)?) in
            // Asked for earlier, it would be what iCloud told of so far. The whole listing comes by itself.
            guard s.gathered, !s.stopped else { return (nil, nil) }
            return (s.query, s.onUpdate)
        }
        guard let query = queryBox?.query, let callback else { return }
        query.disableUpdates()
        let snapshots = (query.results as? [NSMetadataItem] ?? []).compactMap(Self.snapshot(of:))
        query.enableUpdates()
        var listing = UbiquitousPackageListing(conversationsURL: conversationsURL, deletedURL: deletedURL)
        if let previous = self.listing { listing.log = previous.log }
        let discovery = listing.reset(to: snapshots)
        self.listing = listing
        noteAreaState(of: listing)
        callback(discovery)
    }

    /// Only the items an update names. Every item is looked at when they cannot be told from it.
    private func processQueryUpdate(_ userInfo: [AnyHashable: Any]?) {
        guard state.withLock({ $0.gathered && !$0.stopped }) else { return }
        func items(_ key: String, requireAllURLs: Bool) -> [MetadataItemSnapshot]? {
            guard let value = userInfo?[key] else { return [] }
            guard let items = value as? [NSMetadataItem] else { return nil }
            let snapshots = items.compactMap(Self.snapshot(of:))
            return (!requireAllURLs || snapshots.count == items.count) ? snapshots : nil
        }
        let hasDeltaKey = userInfo?[NSMetadataQueryUpdateAddedItemsKey] != nil
            || userInfo?[NSMetadataQueryUpdateChangedItemsKey] != nil
            || userInfo?[NSMetadataQueryUpdateRemovedItemsKey] != nil
        guard hasDeltaKey,
              let added = items(NSMetadataQueryUpdateAddedItemsKey, requireAllURLs: false),
              let changed = items(NSMetadataQueryUpdateChangedItemsKey, requireAllURLs: false),
              let removed = items(NSMetadataQueryUpdateRemovedItemsKey, requireAllURLs: true),
              listing != nil
        else { return processQueryResults() }
        guard !(added.isEmpty && changed.isEmpty && removed.isEmpty) else { return }
        let previousQuota = listing?.hasStorageQuotaError
        let previousFailures = listing?.currentDownloadFailures
        guard let delta = listing?.apply(added: added, changed: changed, removed: removed.map(\.url)) else {
            return processQueryResults()
        }
        if let listing { noteAreaState(of: listing) }
        let areaStateChanged = previousQuota != listing?.hasStorageQuotaError || previousFailures != listing?.currentDownloadFailures
        guard !delta.isEmpty || areaStateChanged else { return }
        state.withLock { $0.stopped ? nil : $0.onDelta }?(delta)
    }

    private func noteAreaState(of listing: UbiquitousPackageListing) {
        let areaRoot = conversationsURL.deletingLastPathComponent()
        DataAreaStorageQuotaTracker.shared.updateMetadataQuotaStatus(
            hasQuotaError: listing.hasStorageQuotaError,
            forAreaRoot: areaRoot,
            clearWriteErrors: !listing.hasStorageQuotaError,
        )
        DataAreaUploadActivityTracker.shared.update(
            pendingConversationCount: listing.pendingUploadCount,
            forAreaRoot: areaRoot,
        )
    }

    private static func snapshot(of item: NSMetadataItem) -> MetadataItemSnapshot? {
        guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else { return nil }
        return MetadataItemSnapshot(
            url: url,
            downloadingStatus: item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String,
            fileSize: (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.int64Value,
            modificationDate: item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date,
            uploadingError: item.value(forAttribute: NSMetadataUbiquitousItemUploadingErrorKey) as? Error,
            isUploaded: (item.value(forAttribute: NSMetadataUbiquitousItemIsUploadedKey) as? NSNumber)?.boolValue,
            downloadingError: item.value(forAttribute: NSMetadataUbiquitousItemDownloadingErrorKey) as? Error,
            hasUnresolvedConflicts: (item.value(forAttribute: NSMetadataUbiquitousItemHasUnresolvedConflictsKey) as? NSNumber)?.boolValue ?? false,
        )
    }

    /// Relative package paths under `conversationsURL` with at least one item still waiting to upload to iCloud.
    /// Read-only reporting for the sidebar status row; it never changes what gets synced.
    public static func pendingUploadPackagePaths(
        from items: [MetadataItemSnapshot],
        conversationsURL: URL,
    ) -> Set<String> {
        let convPrefix = normalizedPrefix(of: conversationsURL)
        var paths: Set<String> = []
        for item in items where item.isAwaitingUpload {
            let resolvedPath = item.url.standardizedFileURL.resolvingSymlinksInPath().path
            guard resolvedPath.hasPrefix(convPrefix) else { continue }
            let parts = resolvedPath.dropFirst(convPrefix.count)
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard parts.count >= 3 else { continue }
            let pkgPart = DataAreaItems.placeholderTarget(parts[2]) ?? parts[2]
            guard pkgPart.hasSuffix("." + ConversationFileFormat.packageExtension) else { continue }
            paths.insert("\(parts[0])/\(parts[1])/\(pkgPart)")
        }
        return paths
    }

    /// Converts `NSMetadataQuery` items into a `DataAreaDiscovery` scoped strictly to `conversationsURL` and `deletedURL`.
    public static func discovery(
        from items: [MetadataItemSnapshot],
        conversationsURL: URL,
        deletedURL: URL,
    ) -> DataAreaDiscovery {
        let areaPrefix = normalizedPrefix(of: conversationsURL.deletingLastPathComponent())
        let convPrefix = normalizedPrefix(of: conversationsURL)
        let delPrefix = normalizedPrefix(of: deletedURL)
        var deletedIds: Set<String> = []
        var undownloadedDeletedIds: Set<String> = []
        var byPath: [String: DataAreaPackageSnapshot] = [:]
        var hasStorageQuotaError = false
        var downloadFailures: [String: String] = [:]
        var conflicted: Set<String> = []

        for item in items {
            let resolvedPath = item.url.standardizedFileURL.resolvingSymlinksInPath().path
            if item.isQuotaError,
               resolvedPath.hasPrefix(areaPrefix) || resolvedPath.hasPrefix(convPrefix) || resolvedPath.hasPrefix(delPrefix)
            {
                hasStorageQuotaError = true
            }
            if resolvedPath.hasPrefix(delPrefix) {
                let rel = String(resolvedPath.dropFirst(delPrefix.count))
                guard !rel.isEmpty, !rel.contains("/") else { continue }
                let isPlaceholderName = DataAreaItems.placeholderTarget(rel) != nil
                let targetName = DataAreaItems.placeholderTarget(rel) ?? rel
                guard !targetName.hasPrefix(".") else { continue }
                let id = targetName.lowercased()
                guard ConversationDeletion.isValidMarkerConversationId(id) else { continue }
                let markerURL = deletedURL.appendingPathComponent(targetName, isDirectory: false)
                let downloaded = !isPlaceholderName && isMarkerDownloaded(item.downloadingStatus, markerURL: markerURL)
                if downloaded {
                    deletedIds.insert(id)
                    undownloadedDeletedIds.remove(id)
                } else if !deletedIds.contains(id) {
                    undownloadedDeletedIds.insert(id)
                }
                continue
            }
            guard resolvedPath.hasPrefix(convPrefix) else { continue }
            let rel = String(resolvedPath.dropFirst(convPrefix.count))
            guard let (packageRelPath, packageURL, isJsonlItem) = normalizePackage(relativePath: rel, conversationsURL: conversationsURL) else {
                continue
            }
            if item.hasUnresolvedConflicts { conflicted.insert(packageRelPath) }
            if let error = item.downloadingError, isJsonlItem || downloadFailures[packageRelPath] == nil {
                downloadFailures[packageRelPath] = error
            }
            let downloaded = isItemDownloaded(item.downloadingStatus, packageURL: packageURL)
            if downloaded {
                let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
                if DataAreaItems.status(of: jsonlURL) == .downloaded {
                    let stat = LocalDirectoryPackageScanner.jsonlStat(of: jsonlURL)
                    let candidate = DataAreaPackageSnapshot(
                        relativePath: packageRelPath,
                        packageURL: packageURL,
                        isDownloaded: true,
                        jsonlSize: stat.size,
                        jsonlMtimeMs: stat.mtimeMs,
                    )
                    byPath[packageRelPath] = candidate
                } else if isJsonlItem, let size = item.fileSize {
                    let mtimeMs = item.modificationDate.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0
                    byPath[packageRelPath] = DataAreaPackageSnapshot(
                        relativePath: packageRelPath,
                        packageURL: packageURL,
                        isDownloaded: true,
                        jsonlSize: size,
                        jsonlMtimeMs: mtimeMs,
                    )
                } else if byPath[packageRelPath] == nil {
                    byPath[packageRelPath] = DataAreaPackageSnapshot(
                        relativePath: packageRelPath,
                        packageURL: packageURL,
                        isDownloaded: false,
                        jsonlSize: -1,
                        jsonlMtimeMs: -1,
                    )
                }
            } else {
                // Not downloaded overrides nothing if a more specific downloaded jsonl wasn't present; a not-downloaded
                // jsonl marks the package as not downloaded.
                if isJsonlItem || byPath[packageRelPath] == nil {
                    byPath[packageRelPath] = DataAreaPackageSnapshot(
                        relativePath: packageRelPath,
                        packageURL: packageURL,
                        isDownloaded: false,
                        jsonlSize: -1,
                        jsonlMtimeMs: -1,
                    )
                }
            }
        }
        for path in conflicted { byPath[path]?.hasUnresolvedConflicts = true }
        let sorted = byPath.values.sorted(by: LocalDirectoryPackageScanner.isNewerPackage)
        return DataAreaDiscovery(
            packages: sorted,
            deletedIds: deletedIds,
            undownloadedDeletedIds: undownloadedDeletedIds,
            hasStorageQuotaError: hasStorageQuotaError,
            reportsStorageQuotaStatus: true,
            downloadFailures: downloadFailures.filter { byPath[$0.key]?.isDownloaded == false },
        )
    }

    static func normalizedPrefix(of url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasSuffix("/") ? path : path + "/"
    }

    static func normalizePackage(relativePath: String, conversationsURL: URL) -> (String, URL, Bool)? {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3 else { return nil }
        let pkgPart = DataAreaItems.placeholderTarget(parts[2]) ?? parts[2]
        guard pkgPart.hasSuffix("." + ConversationFileFormat.packageExtension) else { return nil }
        let rel = "\(parts[0])/\(parts[1])/\(pkgPart)"
        let url = conversationsURL.appendingPathComponent(rel, isDirectory: true)
        if parts.count == 3 { return (rel, url, false) }
        if parts.count == 4 {
            let filePart = DataAreaItems.placeholderTarget(parts[3]) ?? parts[3]
            if filePart == ConversationFileFormat.jsonlFileName { return (rel, url, true) }
        }
        return nil
    }

    private static func isItemDownloaded(_ status: String?, packageURL: URL) -> Bool {
        if let status {
            if status == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded { return false }
            if status == NSMetadataUbiquitousItemDownloadingStatusCurrent
                || status == NSMetadataUbiquitousItemDownloadingStatusDownloaded
            {
                return true
            }
        }
        return FDConvStore.packageStatus(of: packageURL) == .downloaded
    }

    private static func isMarkerDownloaded(_ status: String?, markerURL: URL) -> Bool {
        if let status {
            if status == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded { return false }
            if status == NSMetadataUbiquitousItemDownloadingStatusCurrent
                || status == NSMetadataUbiquitousItemDownloadingStatusDownloaded
            {
                return true
            }
        }
        return DataAreaItems.status(of: markerURL) == .downloaded
    }
}
