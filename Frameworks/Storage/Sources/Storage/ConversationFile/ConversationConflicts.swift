import Foundation
import os

/// Conflict versions of a conversation's package (step 3, mapping 二.1.4 and the shared rule for conflicts): two devices
/// wrote the same package before either saw the other's, and iCloud keeps the other device's copy beside the current one
/// (`NSFileVersion`, through the data area's `DataAreaVersionProvider`). Every version is merged into the current file
/// with step 1's union merge (`ConversationMerge`: records by id, erased wins, canonical order), so two devices that
/// resolve the same versions write the same bytes and stop there. The attachment files a version has and the current
/// package lacks are copied in first, but for those of messages deleted long ago (`AttachmentCleanup`): names are content
/// hashes, so a name never holds other bytes. The merged file is
/// written with a coordinated replace (a temporary file renamed over it), then the versions are marked resolved and
/// removed (left, they use the user's iCloud space), in the same coordinated write.
///
/// Whether iCloud gives versions of the package as a whole or of its jsonl alone is seen on devices only (mapping 八);
/// both are handled.
public enum ConversationConflicts {
    /// Collects every downloaded regular file inside `package/files/` that currently has `NSFileVersion` conflicts.
    static func userFileConflicts(
        in package: URL,
        versions: any DataAreaVersionProvider,
    ) -> [(relativePath: String, fileURL: URL, conflicts: [DataAreaConflictVersion])] {
        DataAreaItems.withoutMaterializing {
            let filesRoot = ConversationPackage.filesURL(package: package)
            guard !ConversationPackage.isSymbolicLink(filesRoot),
                  DataAreaItems.status(of: filesRoot) == .downloaded
            else { return [] }
            var found: [(relativePath: String, fileURL: URL, conflicts: [DataAreaConflictVersion])] = []
            func walk(_ dir: URL, prefix: String) {
                guard !ConversationPackage.isSymbolicLink(dir),
                      let items = try? DataAreaItems.contents(of: dir)
                else { return }
                for item in items where item.status == .downloaded && !ConversationPackage.isSymbolicLink(item.url) {
                    let rel = prefix.isEmpty ? item.name : "\(prefix)/\(item.name)"
                    guard let normalized = ConversationPackage.normalizedConversationFileRelativePath(rel) else { continue }
                    if item.isDirectory {
                        walk(item.url, prefix: normalized)
                    } else {
                        let conflicts = versions.conflictVersions(of: item.url)
                        if !conflicts.isEmpty {
                            found.append((normalized, item.url, conflicts))
                        }
                    }
                }
            }
            walk(filesRoot, prefix: "")
            return found
        }
    }

    /// Resolves the conflict versions of `package` (of the package, its jsonl, and individual files inside `files/`):
    /// returns whether there were any. Only the versions merged are removed. Throws, leaving the others as they are,
    /// when a version cannot be read whole (its attachments too), and leaving all when they cannot be merged
    /// (another conversation's file).
    /// Off the main thread, outside any coordinated access (the conversation's queue: `ConversationPackageWatcher`).
    @discardableResult
    public static func resolve(package: URL, versions: any DataAreaVersionProvider) throws -> Bool {
        let jsonl = ConversationPackage.jsonlURL(package: package)
        let hasInitialUserFileConflicts = !userFileConflicts(in: package, versions: versions).isEmpty
        guard !versions.conflictVersions(of: jsonl).isEmpty
            || !versions.conflictVersions(of: package).isEmpty
            || hasInitialUserFileConflicts
        else { return false }
        var log: (inputs: [ConversationFileContents], result: ConversationMerge.Result)?
        var unreadCount = 0
        let (count, unread) = try DataAreaFiles.writing(package, options: .forMerging) { actual -> (Int, (any Error)?) in
            let current = ConversationPackage.jsonlURL(package: actual)
            // Listed again: the write may have waited long, and what came meanwhile is merged too.
            let fileVersions = versions.conflictVersions(of: current)
            let packageVersions = versions.conflictVersions(of: actual)
            let perUserFileVersions = userFileConflicts(in: actual, versions: versions)
            guard !fileVersions.isEmpty || !packageVersions.isEmpty || !perUserFileVersions.isEmpty else { return (0, nil) }
            var unread: (any Error)?
            var mergedUserFileCount = 0
            for entry in perUserFileVersions {
                var resolvedForFile: [DataAreaConflictVersion] = []
                for version in entry.conflicts {
                    do {
                        let versionStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: version.url) }
                        if versionStatus == .notDownloaded {
                            throw DataAreaError.notDownloaded(path: version.url.path)
                        }
                        if try ConversationPackage.mergeSingleFile(
                            from: version.url,
                            relativePath: entry.relativePath,
                            into: actual,
                            preserveConflicts: true,
                        ) {
                            resolvedForFile.append(version)
                        }
                    } catch {
                        (unread, unreadCount) = (unread ?? error, unreadCount + 1)
                    }
                }
                if !resolvedForFile.isEmpty {
                    try versions.removeConflictVersions(resolvedForFile, of: entry.fileURL)
                    mergedUserFileCount += resolvedForFile.count
                }
            }

            guard !fileVersions.isEmpty || !packageVersions.isEmpty else {
                return (mergedUserFileCount, unread)
            }
            let existing = try Data(contentsOf: current)
            var files = [existing]
            var mergedFiles: [DataAreaConflictVersion] = []
            var mergedPackages: [DataAreaConflictVersion] = []
            let jsonls = fileVersions.map(\.url) + packageVersions.map { ConversationPackage.jsonlURL(package: $0.url) }
            let expired = (try? jsonls.map { try Data(contentsOf: $0) }).map { AttachmentCleanup.expired(merging: files + $0, in: package) } ?? []
            for version in fileVersions {
                do {
                    try files.append(Data(contentsOf: version.url))
                    mergedFiles.append(version)
                } catch { (unread, unreadCount) = (unread ?? error, unreadCount + 1) }
            }
            for version in packageVersions {
                do {
                    let theirs = try Data(contentsOf: ConversationPackage.jsonlURL(package: version.url))
                    if let missingUserFile = try ConversationPackage.undownloadedFiles(in: version.url).first {
                        throw DataAreaError.notDownloaded(path: missingUserFile.path)
                    }
                    try copyMissingAttachments(from: version.url, into: actual, except: expired)
                    try ConversationPackage.mergeFiles(from: version.url, into: actual, preserveConflicts: true, skipUndownloaded: false)
                    files.append(theirs)
                    mergedPackages.append(version)
                } catch { (unread, unreadCount) = (unread ?? error, unreadCount + 1) }
            }
            let jsonlCount = mergedFiles.count + mergedPackages.count
            if jsonlCount > 0 {
                let inputs = files.map(ConversationFileContents.parse)
                let result = try ConversationMerge.merge(contents: inputs)
                let merged = result.data
                if merged != existing { try DataAreaFiles.replaceItem(at: current, with: merged) }
                log = (inputs, result)
                if !mergedFiles.isEmpty { try versions.removeConflictVersions(mergedFiles, of: current) }
                if !mergedPackages.isEmpty { try versions.removeConflictVersions(mergedPackages, of: actual) }
            }
            return (jsonlCount + mergedUserFileCount, unread)
        }
        if count > 0, let log { note(log.result, of: log.inputs, versions: count, unread: unreadCount, package: package) }
        if let unread { throw unread }
        return count > 0
    }

    /// Whether anything was lost is seen from the counts: `result` is what was here and what only the others had.
    private static func note(
        _ result: ConversationMerge.Result, of inputs: [ConversationFileContents], versions: Int, unread: Int, package: URL,
    ) {
        func byId(_ lines: [ConversationLine]) -> [String: Set<Data>] {
            lines.reduce(into: [:]) { found, line in if let id = line.id { found[id, default: []].insert(line.raw) } }
        }
        let here = byId(inputs[0].lines), others = byId(inputs.dropFirst().flatMap(\.lines))
        SyncLog.info(
            "conflict \(SyncLog.package(package)) versions=\(versions) here=\(here.count) others=\(others.count) "
                + "onlyHere=\(here.keys.count { others[$0] == nil }) onlyOthers=\(others.keys.count { here[$0] == nil }) "
                + "sameIdDiffers=\(here.count { mine in others[mine.key].map { $0 != mine.value } ?? false }) "
                + "result=\(result.contents.lines.count) droppedLines=\(result.droppedLineCount) unread=\(unread) "
                + "last=\(SyncLog.record(result.contents.lines.last))",
        )
    }

    /// `resolve` for a package of a data area, with the versions that area has. Nothing outside every data area.
    @discardableResult
    public static func resolve(package: URL) throws -> Bool {
        guard let area = DataAreaRegistry.area(containing: package) else { return false }
        return try resolve(package: package, versions: area.versions)
    }

    /// The attachment files of `source` (a version of the package) that `package` does not have, each written as a
    /// temporary file renamed into place. Inside the coordinated write of `package`. Throws before anything is copied when
    /// one of them is not downloaded yet.
    static func copyMissingAttachments(from source: URL, into package: URL, except expired: Set<String>) throws {
        let manager = FileManager.default
        let folder = source.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        let names: [String]
        do { names = try manager.contentsOfDirectory(atPath: folder.path) } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        for name in names {
            guard let waiting = DataAreaItems.placeholderTarget(name), !expired.contains(waiting),
                  !manager.fileExists(atPath: ConversationPackage.attachmentURL(package: package, fileName: waiting).path)
            else { continue }
            throw DataAreaError.notDownloaded(path: folder.appendingPathComponent(waiting, isDirectory: false).path)
        }
        for name in names.sorted() where !name.hasPrefix(".") && !expired.contains(name) {
            let target = ConversationPackage.attachmentURL(package: package, fileName: name)
            guard !manager.fileExists(atPath: target.path) else { continue }
            let data = try Data(contentsOf: folder.appendingPathComponent(name, isDirectory: false))
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DataAreaFiles.replaceItem(at: target, with: data)
        }
    }
}

/// Watches an open conversation's package for what other devices write to it (step 3, mapping 二, the shared rule for
/// reading): iCloud bringing another device's records, or a conflict version. It is the package's `NSFilePresenter`, on
/// an operation queue of its own, serial and never the main queue (Ato 5711: a coordinated write waits for the presenters
/// of its item, and the main thread may be waiting for that write).
///
/// A change is looked at on the conversation's queue (`DataAreaQueue.conversation`), after the writes handed to it
/// before: the conflict versions merged first (`ConversationConflicts`), then the jsonl read in a coordinated access and
/// handed to `changed`. Notifications that come while a look is waiting add nothing, so a burst of writes is read once
/// or twice. The store's own writes come back here too (`DataAreaFiles` coordinates with no presenter); the store tells
/// them apart by content (`FDConvStore.isChanged(by:)`), so they cause no reload.
///
/// It also hears of the package moved or deleted by someone else, and passes that on to the store's
/// `ConversationPackageLocation`, which every write asks for the place.
public final class ConversationPackageWatcher: NSObject, NSFilePresenter, @unchecked Sendable {
    private let location: ConversationPackageLocation
    /// Where the package is.
    public var package: URL { location.url }
    public var presentedItemURL: URL? { package }
    public let presentedItemOperationQueue: OperationQueue

    private let queue: DataAreaQueue
    private let versions: (any DataAreaVersionProvider)?
    private let changed: @Sendable (ConversationFileContents) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var started = false
        var stopped = false
        var scheduled = false
        var looks = 0
        var presenter: PackagePresenter?
        var onPresenterChanged: (@Sendable () -> Void)?
    }

    /// Child `NSFilePresenter` registered via `DataAreaFilePresenterRegistry` so `start()`, `stop()`, and `deinit`
    /// never block the main thread in `NSFileCoordinator.addFilePresenter` / `removeFilePresenter` and never retain
    /// `ConversationPackageWatcher` during `deinit`.
    private final class PackagePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
        enum Event {
            case changed
            case moved(URL)
            case deleted
        }

        private let url: OSAllocatedUnfairLock<URL>
        var presentedItemURL: URL? { url.withLock { $0 } }
        let presentedItemOperationQueue: OperationQueue
        private let onEvent: @Sendable (Event) -> Void

        init(url: URL, queue: OperationQueue, onEvent: @escaping @Sendable (Event) -> Void) {
            self.url = OSAllocatedUnfairLock(initialState: url)
            presentedItemOperationQueue = queue
            self.onEvent = onEvent
            super.init()
        }

        private func onChange() { onEvent(.changed) }

        func presentedItemDidMove(to newURL: URL) {
            url.withLock { $0 = newURL }
            onEvent(.moved(newURL))
        }

        /// Answered at once: the one deleting waits for it, and the conversation's queue may be waiting for the one deleting.
        func accommodatePresentedItemDeletion(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
            onEvent(.deleted)
            completionHandler(nil)
        }

        func presentedItemDidChange() { onChange() }
        func presentedSubitemDidChange(at _: URL) { onChange() }
        func presentedItemDidGain(_: NSFileVersion) { onChange() }
        func presentedSubitem(at _: URL, didGain _: NSFileVersion) { onChange() }
    }

    /// - Parameters:
    ///   - location: where the package is, the open store's (`FDConvStore.location`).
    ///   - versions: where the conflict versions are (the data area's), nil for none.
    ///   - changed: called on the conversation's queue with the jsonl as it is after a change.
    public init(location: ConversationPackageLocation, conversationId: String, versions: (any DataAreaVersionProvider)?, changed: @escaping @Sendable (ConversationFileContents) -> Void) {
        self.location = location
        self.versions = versions
        self.changed = changed
        queue = DataAreaQueue.conversation(conversationId)
        let operations = OperationQueue()
        operations.name = "wiki.qaq.flowdown.conversation-watcher.\(conversationId.lowercased())"
        operations.maxConcurrentOperationCount = 1
        operations.qualityOfService = .utility
        presentedItemOperationQueue = operations
        super.init()
    }

    deinit {
        stop()
    }

    /// How many times the package was looked at (tests).
    public var looks: Int { state.withLock { $0.looks } }

    /// The active `NSFilePresenter` registered for this package, if watching. Callers that own this package pass it to
    /// `NSFileCoordinator(filePresenter:)` so their own coordinated writes avoid self-relinquishment and self-read loops.
    public var filePresenter: (any NSFilePresenter)? { state.withLock { $0.presenter } }

    /// Called when the watcher swaps in a new `NSFilePresenter` (for example after an uncoordinated move), so an open
    /// store refreshes `ownFilePresenter` from `filePresenter` and avoids self-relinquishment on subsequent writes.
    public var onPresenterChanged: (@Sendable () -> Void)? {
        get { state.withLock { $0.onPresenterChanged } }
        set { state.withLock { $0.onPresenterChanged = newValue } }
    }

    /// Starts watching, and looks at the package once (versions that came while it was closed). Registration runs off
    /// the main thread via `DataAreaFilePresenterRegistry`; a follow-up `check()` after registration catches any write
    /// that arrived while registering.
    public func start() {
        let presenter = state.withLock { state -> PackagePresenter? in
            guard !state.started, !state.stopped else { return nil }
            state.started = true
            let proxy = makePresenter(at: package)
            state.presenter = proxy
            return proxy
        }
        guard let presenter else { return }
        DataAreaFilePresenterRegistry.add(presenter) { [weak self] in
            self?.check()
        }
        check()
    }

    /// Stops watching synchronously so callbacks drop immediately, and unregisters the file presenter off the main
    /// thread without blocking in `NSFileCoordinator.removeFilePresenter`.
    public func stop() {
        let presenter = state.withLock { state -> PackagePresenter? in
            state.stopped = true
            let current = state.presenter
            state.presenter = nil
            return current
        }
        if let presenter { DataAreaFilePresenterRegistry.remove(presenter) }
    }

    private func makePresenter(at url: URL) -> PackagePresenter {
        PackagePresenter(url: url, queue: presentedItemOperationQueue) { [weak self] event in self?.handle(event) }
    }

    private func handle(_ event: PackagePresenter.Event) {
        guard !state.withLock({ $0.stopped }) else { return }
        switch event {
        case .changed:
            check()
        case let .moved(url):
            location.presenterMoved(to: url)
            check()
        case .deleted:
            // Told before it happens, and what goes may come back at once (a newer version put in its place): looked at
            // when that is over.
            location.distrust()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.deletionDelay) { [weak self] in
                self?.location.distrust()
                self?.check()
            }
        }
    }

    /// How long after a delete is announced the package is looked for.
    static let deletionDelay: TimeInterval = 0.5

    /// The package was found somewhere its presenter was not told of: another one is registered there.
    private func followPackage(to package: URL) {
        let presenters = state.withLock { state -> (old: PackagePresenter, new: PackagePresenter, onChanged: (@Sendable () -> Void)?)? in
            guard !state.stopped, let old = state.presenter,
                  old.presentedItemURL?.resolvingSymlinksInPath().path != package.resolvingSymlinksInPath().path
            else { return nil }
            let new = makePresenter(at: package)
            state.presenter = new
            return (old, new, state.onPresenterChanged)
        }
        guard let presenters else { return }
        presenters.onChanged?()
        DataAreaFilePresenterRegistry.remove(presenters.old)
        DataAreaFilePresenterRegistry.add(presenters.new) { [weak self] in self?.check() }
    }

    /// Looks at the package on the conversation's queue, unless a look is waiting there already.
    public func check() {
        let schedules = state.withLock { state -> Bool in
            guard !state.stopped, !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        guard schedules else { return }
        queue.enqueue { [weak self] in self?.look() }
    }

    private func look() {
        let (stopped, presenter) = state.withLock { state -> (Bool, PackagePresenter?) in
            state.scheduled = false
            state.looks += 1
            return (state.stopped, state.presenter)
        }
        guard !stopped, let package = try? location.resolve() else { return }
        followPackage(to: package)
        if let versions {
            do { try ConversationConflicts.resolve(package: package, versions: versions) } catch {
                Logger.database.errorFile("[KWWK] cannot merge the conflict versions of \(SyncLog.package(package)): \(error.logCode)")
            }
        }
        guard FDConvStore.packageStatus(of: package) == .downloaded else { return }
        do {
            let data = try DataAreaFiles.read(ConversationPackage.jsonlURL(package: package), filePresenter: presenter)
            guard !state.withLock({ $0.stopped }) else { return }
            changed(ConversationFileContents.parse(data))
        } catch {
            Logger.database.errorFile("[KWWK] cannot read \(SyncLog.package(package)) after a change: \(error.logCode)")
        }
    }

    // MARK: NSFilePresenter

    public func presentedItemDidChange() { check() }
    public func presentedSubitemDidChange(at _: URL) { check() }
    public func presentedItemDidGain(_: NSFileVersion) { check() }
    public func presentedSubitem(at _: URL, didGain _: NSFileVersion) { check() }
}
