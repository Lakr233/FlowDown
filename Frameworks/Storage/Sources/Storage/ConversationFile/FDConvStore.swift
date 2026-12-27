import Foundation
import os

/// The 6.0 path's file store for one conversation: its `.fdconv` package, the file's parsed contents and its tree, and
/// every write to it (component C1 of the step 2 design).
///
/// One writer per package: the session manager hands out one store per conversation and uses it from one place at a
/// time. The store keeps the file and its tree in step: every write goes to the file first, then into memory.
///
/// Files (step 3, commit 2): every read and write of the package runs on the conversation's serial queue
/// (`DataAreaQueue.conversation`), never on the main thread, in a coordinated access (`DataAreaFiles`). The main thread
/// never waits for it (step 3, commit 3.5; Ato 5711 item 1): a write from the main thread changes memory at once and
/// hands its file work to the queue, which runs it after every write handed to it before (`handsFileWorkOver`); a
/// failure there is logged, and memory keeps the write until the file is read again. A caller that can await
/// (`appendWaitingForFile`, `storeAttachmentWaitingForFile`) gets the file's failure instead, and a caller off the main
/// thread waits for the queue as before. Records are appended (the file stays append-only); a turn ends with the file flushed
/// (`keepLastLineOnActiveBranch`, `synchronize`); an erase, and a half reply completed at
/// the next open (`recoverReplyDraft`), write the whole file again through a temporary file and a rename. What is local to this device is kept beside the folder of conversations, never in it
/// (`localStateFolder(forRoot:)`): the reply draft (`Local/ReplyDrafts/<id>.json`) and the list of deletions in progress
/// (`Local/pending-deletions.json`).
///
/// Writing rules (mapping v4 / v6):
/// - A new record's timestamp is `max(now, latest in the file + 1 ms, parent + 1 ms)`, so the newest record is always
///   the latest in the file and never earlier than its parent. A reply recovered at the next open has the time it was
///   received (`recoverReplyDraft`).
/// - After every other write, when the file's last line is not on the active branch (compared as `ConversationTree`
///   describes: the paths without erased and side entries), a `flowdown.select` record is appended under the active
///   leaf, so pi opens the file on the same branch as FlowDown. A turn that writes a reply with tool calls before
///   their results defers this to the end of the turn (`append(_:keepingLastLineOnActiveBranch:)`): in between, the
///   reply holds only unanswered calls, which the tree leaves out as hollow, and a select then would open a branch
///   beside it.
///
/// The database is only read, once: the first open of a conversation that has no package yet converts its rows
/// (`LegacyConversationConverter`) and leaves them as they are. New records go to the file only.
public final class FDConvStore {
    public enum StoreError: Error, Equatable, CustomStringConvertible {
        /// The conversation was removed in the database: it gets a deletion marker, not a package.
        case conversationDeleted(String)
        /// The package's file holds another conversation.
        case sessionMismatch(existing: String?, expected: String)
        /// No entry with this id in the file (or, for a parent, earlier in the same write).
        case unknownEntry(String)
        /// Not an assistant record with `stopReason` "aborted" that is still there.
        case notAnInterruptedReply(String)
        /// Records other than selects and side entries hang below the interrupted reply: replacing it would leave them
        /// under an erased record.
        case interruptedReplyContinued(String)
        /// The store was closed (its conversation is being deleted): nothing more is written.
        case closed(String)
        /// Not a message that can be edited (a user or assistant message on the active branch).
        case notEditable(String)
        /// No package exists on disk and the caller declined to create an empty one (for example, a duplicate whose
        /// copy failed).
        case missingPackage(String)

        public var description: String {
            switch self {
            case let .conversationDeleted(id): "conversation \(id) was deleted"
            case let .sessionMismatch(existing, expected): "the package holds conversation \(existing ?? "<no header>"), not \(expected)"
            case let .unknownEntry(id): "no entry \(id) in the conversation file"
            case let .notAnInterruptedReply(id): "entry \(id) is not an interrupted reply"
            case let .interruptedReplyContinued(id): "the conversation continues below the interrupted reply \(id)"
            case let .closed(id): "the file of conversation \(id) is closed"
            case let .notEditable(id): "entry \(id) is not a message that can be edited"
            case let .missingPackage(id): "conversation \(id) has no file"
            }
        }
    }

    /// A record to write. The store sets its timestamp.
    public struct Record: Sendable {
        public var id: String
        public var parentId: String?
        public var fd: EntryFD?
        public var body: ConversationEntryBody
        /// When it happened, for what is written long after; nil for now.
        var milliseconds: Int64?

        public init(id: String = FDConvStore.newId(), parentId: String?, fd: EntryFD? = nil, body: ConversationEntryBody) {
            self.id = id
            self.parentId = parentId
            self.fd = fd
            self.body = body
        }
    }

    public static let interruptedStopReason = "aborted"

    /// Lowercased, as the file header holds it.
    public let conversationId: String
    /// The folder of conversations the package is in.
    public let root: URL
    /// Where the package is (it can move while it is open): file work asks for the place as it runs (`withPackage`).
    public let location: ConversationPackageLocation
    public var packageURL: URL { location.url }
    public var jsonlURL: URL { ConversationPackage.jsonlURL(package: packageURL) }
    public private(set) var contents: ConversationFileContents
    public private(set) var tree: ConversationTree
    public var activeLeafId: String? { tree.activeLeafId }
    private struct RuntimeState {
        var isClosed = false
        var asyncWritesInFlight = 0
        var rewritesInFlight = 0
        var asyncWriteGeneration: UInt64 = 0
        var pendingTailReloadGeneration: UInt64 = 0
        var onReloadedFromFile: (@Sendable () -> Void)?
        var onReloadFailed: (@Sendable () -> Void)?
        var onAsyncWriteSucceeded: (@Sendable () -> Void)?
        var onUnwrittenChanged: (@Sendable () -> Void)?
        weak var ownFilePresenter: (any NSFilePresenter)?
    }

    private let runtimeState = OSAllocatedUnfairLock(initialState: RuntimeState())

    /// The `NSFilePresenter` owned by this store's open `ConversationPackageWatcher`, if any. Passed to
    /// `NSFileCoordinator(filePresenter:)` for the store's own reads and writes so `filecoordinationd` skips redundant
    /// self-relinquishment and self-change notifications while keeping full coordination with foreign writers and iCloud.
    public var ownFilePresenter: (any NSFilePresenter)? {
        get { runtimeState.withLock { $0.ownFilePresenter } }
        set { runtimeState.withLock { $0.ownFilePresenter = newValue } }
    }

    /// Closed (`close()`): every write throws `StoreError.closed`.
    public var isClosed: Bool { runtimeState.withLock { $0.isClosed } }
    /// How many async append writes handed to `queue` (`appendWithoutWaiting`) have not yet finished on `queue`.
    public var asyncWritesInFlight: Int { runtimeState.withLock { $0.asyncWritesInFlight } }
    /// Whether any async append or erase rewrite is currently in flight on `queue`.
    public var hasAsyncWritesInFlight: Bool { runtimeState.withLock { $0.asyncWritesInFlight > 0 || $0.rewritesInFlight > 0 } }
    /// Called on the main thread when an async file write (`appendWithoutWaiting`, `eraseInFile`) fails after retries
    /// and the store reloads its contents from disk (step 3, commit 4; Ato 5738 item 1).
    public var onReloadedFromFile: (@Sendable () -> Void)? {
        get { runtimeState.withLock { $0.onReloadedFromFile } }
        set { runtimeState.withLock { $0.onReloadedFromFile = newValue } }
    }

    /// Called on the main thread when reloading from disk after an async write failure also fails (`diskContents == nil`),
    /// so callers know reload did not succeed (Ato 5768 M1).
    public var onReloadFailed: (@Sendable () -> Void)? {
        get { runtimeState.withLock { $0.onReloadFailed } }
        set { runtimeState.withLock { $0.onReloadFailed = newValue } }
    }

    /// Called on the main thread after an async file write succeeds on disk, so the index can refresh this package.
    public var onAsyncWriteSucceeded: (@Sendable () -> Void)? {
        get { runtimeState.withLock { $0.onAsyncWriteSucceeded } }
        set { runtimeState.withLock { $0.onAsyncWriteSucceeded = newValue } }
    }

    /// Records shown but not in the file, as their write failed: every later write of records writes them first.
    private let unwritten: UnwrittenRecords
    /// Why a message, a reply, a tool's result or an edit shown is not in the file yet; nil when all are.
    public var unwrittenError: Error? { unwritten.error }
    /// Called on the main thread when `unwrittenError` came or went.
    public var onUnwrittenChanged: (@Sendable () -> Void)? {
        get { runtimeState.withLock { $0.onUnwrittenChanged } }
        set { runtimeState.withLock { $0.onUnwrittenChanged = newValue } }
    }

    /// Writes what is shown but not in the file once more, after every write handed to the queue before. Throws when the
    /// file still refuses something the person would miss. Nothing while the package is gone.
    @MainActor
    public func writeUnwritten() async throws {
        let id = conversationId
        let location = location
        let unwritten = unwritten
        let storeRef = StoreBox(self)
        try await queue.perform {
            guard !unwritten.isEmpty, !location.isMissing else { return }
            defer { storeRef.store?.tellUnwrittenChange() }
            do {
                try Self.asyncWriteRules.withLock { $0.beforeWrite }?(id, 1)
                try location.withPackage {
                    try unwritten.write(to: ConversationPackage.jsonlURL(package: $0), filePresenter: storeRef.store?.ownFilePresenter)
                }
            } catch {
                Logger.database.errorFile("[KWWK] still cannot write \(unwritten.lines.count) records to the file of conversation \(id): \(error.logCode)")
                if unwritten.error != nil, !location.isMissing { throw error }
            }
        }
    }

    /// How many times a failing async file write (`appendWithoutWaiting`, `eraseInFile`) is retried before reloading
    /// from disk (at least 1 retry = 2 total attempts; Ato 5738 item 1).
    public static var asyncWriteRetryCount: Int {
        get { asyncWriteRules.withLock { $0.retryCount } }
        set { asyncWriteRules.withLock { $0.retryCount = max(1, newValue) } }
    }

    /// Delay between async write retries (seconds; tests shorten it).
    public static var asyncWriteRetryDelay: TimeInterval {
        get { asyncWriteRules.withLock { $0.retryDelay } }
        set { asyncWriteRules.withLock { $0.retryDelay = max(0, newValue) } }
    }

    /// Runs before each async file write attempt (`attempt` is 1-based); tests inject transient or permanent write
    /// failures with it to verify retry and reload-from-file recovery.
    public static var beforeAsyncFileWrite: (@Sendable (_ conversationId: String, _ attempt: Int) throws -> Void)? {
        get { asyncWriteRules.withLock { $0.beforeWrite } }
        set { asyncWriteRules.withLock { $0.beforeWrite = newValue } }
    }

    private struct AsyncWriteRules {
        var retryCount = 1
        var retryDelay: TimeInterval = 0.05
        var beforeWrite: (@Sendable (_ conversationId: String, _ attempt: Int) throws -> Void)?
    }

    private static let asyncWriteRules = OSAllocatedUnfairLock(initialState: AsyncWriteRules())

    /// The lines whose entry decodes, and those entries (what the tree is built from), kept beside `contents`.
    private var treeLines: [ConversationLine] = []
    private var treeEntries: [ConversationEntry] = []
    private var latestMilliseconds: Int64?
    private let now: () -> Date
    /// Where the package's files are read and written (`DataAreaQueue.conversation`).
    let queue: DataAreaQueue
    /// What `eraseSubtree(from:with:)` does with the ids of `before` it leaves alone, those that are not the supplement
    /// rows shown right before the record (`supplementRows(before:)`; review of commit 18, Low 2): an error in the log, in
    /// release too, so a hint left by the session and the store no longer agreeing shows there (review of commit 19, Low
    /// 1), and a DEBUG assert, as the session passes only those. Tests set it to see the ids left alone without stopping.
    var ignoresBefore: (Set<String>) -> Void = { ids in
        Logger.database.errorFile("[KWWK] eraseSubtree(from:with:): left alone, not the supplement rows right before the record: \(ids.sorted())")
        assertionFailure("eraseSubtree(from:with:): not the supplement rows right before the record: \(ids.sorted())")
    }

    /// A new record id: a lowercase UUID.
    public static func newId() -> String { UUID().uuidString.lowercased() }

    /// `Application Support/Conversations/`: step 2's folder of conversations. Step 3 keeps them in the data area
    /// (`DataArea.conversationsURL`) and moves these there (`StepTwoFiles`).
    public static func defaultRoot() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Conversations", isDirectory: true)
    }

    /// Where the package of a conversation goes under `root` (named after its creation time, see `ConversationPackage`).
    public static func packageURL(conversationId: String, creation: Date, root: URL) -> URL {
        ConversationPackage.packageURL(root: root, conversationId: conversationId.lowercased(), creationMilliseconds: ConversationTimestamp.milliseconds(of: creation))
    }

    /// Whether the conversation has a package under `root` already (it was opened on the 6.0 path before), downloaded or
    /// not (`packageStatus`), including when renamed on disk.
    public static func hasPackage(conversationId: String, creation: Date, root: URL) -> Bool {
        packageStatus(of: locatePackage(conversationId: conversationId, creation: creation, indexedPath: nil, root: root)) != .missing
    }

    /// Whether a package is there with its jsonl, and downloaded: from the resource values of the package and its jsonl
    /// (`DataAreaItems.status(of:)`), a placeholder of either being a package not downloaded yet. A folder without a jsonl
    /// is no package.
    public static func packageStatus(of package: URL) -> DataAreaItemStatus {
        switch DataAreaItems.status(of: package) {
        case .missing: .missing
        case .notDownloaded: .notDownloaded
        case .downloaded: DataAreaItems.status(of: ConversationPackage.jsonlURL(package: package))
        }
    }

    /// A store for a package that exists but cannot be opened: empty and closed (every write throws `closed`), so nothing
    /// is written over the file and nothing else stands in for it.
    public static func unavailable(conversationId: String, packageURL: URL, root: URL? = nil) -> FDConvStore {
        let root = root ?? packageURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let store = FDConvStore(conversationId: conversationId.lowercased(), root: root, packageURL: packageURL, contents: .parse(Data()), now: { Date() })
        store.close()
        return store
    }

    private init(conversationId: String, root: URL, packageURL: URL, contents: ConversationFileContents, now: @escaping () -> Date) {
        self.conversationId = conversationId
        self.root = root
        location = ConversationPackageLocation(conversationId: conversationId, package: packageURL, root: root)
        self.now = now
        queue = DataAreaQueue.conversation(conversationId)
        unwritten = UnwrittenRecords(conversationId: conversationId, draftURL: Self.replyDraftURL(conversationId: conversationId, root: root))
        self.contents = ConversationFileContents(header: nil, lines: [])
        tree = ConversationTree(contents: self.contents)
        load(contents)
    }

    /// Opens a conversation's package under `root`. When there is none yet: converted from the conversation's database
    /// rows when `storage` has the conversation (its first open on the 6.0 path; the rows are only read), otherwise a
    /// new file holding just its header. A package in iCloud that is not downloaded yet is neither made nor converted
    /// again: its download is asked for and this throws `DataAreaError.notDownloaded` (commit 3 shows it as downloading).
    /// On the conversation's queue, its files in coordinated accesses.
    /// - Parameters:
    ///   - conversationId: the conversation's id as the database holds it.
    ///   - creation: the conversation's creation time; it names the package.
    ///   - localModels: on-device model ids and their names, for the conversion (`legacyModelLookup`).
    public static func open(
        conversationId: String,
        creation: Date,
        root: URL,
        packageOverride: URL? = nil,
        storage: (any LegacyDatabaseReading)? = nil,
        localModels: [String: String] = [:],
        createIfMissing: Bool = true,
        now: @escaping () -> Date = { Date() }
    ) throws -> FDConvStore {
        let id = conversationId.lowercased()
        return try DataAreaQueue.conversation(id).run("open the file of conversation \(id)") {
            try openOnQueue(
                id: id, conversationId: conversationId, creation: creation, root: root,
                packageOverride: packageOverride, storage: storage, localModels: localModels,
                createIfMissing: createIfMissing, now: now,
            )
        }
    }

    static func openOnQueue(
        id: String, conversationId: String, creation: Date, root: URL, packageOverride: URL? = nil,
        storage: (any LegacyDatabaseReading)?, localModels: [String: String], createIfMissing: Bool = true,
        applyPendingEdits: Bool = true, now: @escaping () -> Date,
    ) throws -> FDConvStore {
        let creationMs = ConversationTimestamp.milliseconds(of: creation)
        let computed = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        var package = packageOverride ?? computed
        // A placeholder id (`fdconv-pending:<path>`) must never open a real `FDConvStore` or flush pending edits on the
        // placeholder's queue (Ato 5768 H3): the reconciler reads the real UUID and runs on the real conversation queue.
        if id.hasPrefix(ConversationIndex.placeholderIdPrefix) {
            if packageStatus(of: package) == .notDownloaded {
                ConversationDownloadRequester.forPackage(package)?.requestOpened(package, conversationId: id)
                throw DataAreaError.notDownloaded(path: relativePath(ofPackage: package, root: root) ?? package.lastPathComponent)
            }
            throw StoreError.sessionMismatch(existing: nil, expected: id)
        }
        func findExistingPackage(excluding current: URL) -> URL? {
            if computed.standardizedFileURL != current.standardizedFileURL {
                switch packageStatus(of: computed) {
                case .notDownloaded: return computed
                case .downloaded:
                    if Self.conversationId(ofPackage: computed).map({ $0 == id }) ?? true { return computed }
                case .missing: break
                }
            }
            return existingPackage(conversationId: id, root: root)
        }
        // Not where it was expected (renamed or moved, or named after another creation time): the conversation's id finds it.
        // Never a second package for a conversation that has one.
        if packageStatus(of: package) == .missing, let existing = findExistingPackage(excluding: package) {
            Logger.database.infoFile("[KWWK] conversation \(id) is not at \(SyncLog.package(package)), using \(SyncLog.package(existing))")
            package = existing
        }
        // The package folders this open makes: removed again when it fails, wherever the conversion put them, so the next
        // open starts again; a folder that was there before (attachments without a jsonl, say) stays.
        var made = MadeFolders(root: root)
        do {
            switch packageStatus(of: package) {
            case .notDownloaded:
                // The opened conversation's package comes first (Ato 6193): asked for now, and again while it is waited for.
                ConversationDownloadRequester.forPackage(package)?.requestOpened(package, conversationId: id)
                throw DataAreaError.notDownloaded(path: relativePath(ofPackage: package, root: root) ?? package.lastPathComponent)
            case .downloaded:
                break
            case .missing:
                // A conversation deleted in a data area (its marker in `Deleted/`, step 3) is not made again, from its rows
                // or empty: the marker says it is gone on every device.
                if DataAreaRegistry.area(containing: root) != nil,
                   ConversationDeletion.isValidMarkerConversationId(id),
                   DataAreaItems.status(of: ConversationDeletion.markerURL(root: root, conversationId: id)) != .missing
                {
                    throw StoreError.conversationDeleted(id)
                }
                guard createIfMissing else { throw StoreError.missingPackage(id) }
                if let storage, let snapshot = try storage.legacyConversationSnapshot(identifier: conversationId) {
                    let converted = try LegacyConversationConverter.convert(snapshot, models: storage.legacyModelLookup(localModels: localModels))
                    if converted.isDeleted { throw StoreError.conversationDeleted(id) }
                    let target = root.appendingPathComponent(converted.relativePath, isDirectory: true)
                    made.making(target)
                    try DataAreaFiles.writing(target) { _ in try converted.write(toRoot: root) }
                    package = target
                } else {
                    made.making(package)
                    let header = PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: creationMs))
                    let file = try ConversationFileWriter.newFile(header: header)
                    try DataAreaFiles.writing(package) { try ConversationPackage.write(jsonl: file, attachments: [:], to: $0) }
                }
            }
            // Parsed once: the header check and the store read the same contents.
            var contents = try ConversationFileContents.parse(DataAreaFiles.read(ConversationPackage.jsonlURL(package: package)))
            if let header = contents.header?.id, header.lowercased() != id,
               let existing = findExistingPackage(excluding: package)
            {
                // Another conversation's package is there now: this one's is elsewhere.
                switch packageStatus(of: existing) {
                case .downloaded:
                    package = existing
                    contents = try ConversationFileContents.parse(DataAreaFiles.read(ConversationPackage.jsonlURL(package: package)))
                case .notDownloaded:
                    ConversationDownloadRequester.forPackage(existing)?.requestOpened(existing, conversationId: id)
                    throw DataAreaError.notDownloaded(path: relativePath(ofPackage: existing, root: root) ?? existing.lastPathComponent)
                case .missing:
                    break
                }
            }
            let resolvedId = contents.header?.id?.lowercased() ?? id
            if let header = contents.header?.id, header.lowercased() != id {
                throw StoreError.sessionMismatch(existing: header, expected: id)
            }
            let store = FDConvStore(conversationId: resolvedId, root: root, packageURL: package, contents: contents, now: now)
            if applyPendingEdits {
                let pendingFile = PendingConversationEdits.fileURL(root: root)
                let relPath = relativePath(ofPackage: package, root: root)
                if let pending = PendingConversationEdits.matching(conversationId: resolvedId, packagePath: relPath, in: pendingFile) {
                    switch PendingConversationEdits.flushDecision(for: resolvedId, contents: contents, root: root) {
                    case .flush:
                        do {
                            try PendingConversationEdits.applyPending(pending, to: store, file: pendingFile)
                        } catch {
                            Logger.database.errorFile("[KWWK] cannot flush pending local edits on open for conversation \(resolvedId): \(error.logCode)")
                        }
                    case .discardDeleted:
                        try? PendingConversationEdits.removeWritten(pending, conversationId: resolvedId, in: pendingFile)
                        Logger.database.infoFile("[KWWK] discarded pending local edits on open for deleted conversation \(resolvedId)")
                    case .deferUndownloadedMarker, .deferUnreadableMarker, .deferPendingDeletion, .deferUnknownId:
                        break
                    }
                }
            }
            return store
        } catch {
            made.remove()
            throw error
        }
    }

    /// The folders an open makes for a package under the root, to remove again when it fails: the package folder, and
    /// the month and day folders made for it (`yyyy-MM/yyyy-MM-dd`), which go when nothing else is in them, so a failed
    /// first open leaves no empty folder behind (review of commit 8, L6). The root stays, and a folder that was there.
    struct MadeFolders {
        let root: URL
        private(set) var packages: [URL] = []
        /// Deepest first.
        private(set) var parents: [URL] = []

        /// `folder` is about to be made (with the folders above it), unless it is there already.
        mutating func making(_ folder: URL) {
            let manager = FileManager.default
            guard !manager.fileExists(atPath: folder.path) else { return }
            packages.append(folder)
            let top = root.standardizedFileURL.path + "/"
            var parent = folder.standardizedFileURL.deletingLastPathComponent()
            while parent.path.hasPrefix(top), !manager.fileExists(atPath: parent.path) {
                parents.append(parent)
                parent = parent.deletingLastPathComponent()
            }
        }

        /// Removes the package folders with what is in them, then the month and day folders.
        func remove() {
            for folder in packages { try? DataAreaFiles.remove(folder) }
            removeParents()
        }

        /// Removes the month and day folders when they are empty (`rmdir`): another package made there meanwhile stays.
        func removeParents() {
            for folder in parents { _ = try? DataAreaFiles.writing(folder, options: .forDeleting) { rmdir($0.path) } }
        }
    }

    // MARK: Writing

    /// Appends records in order (a record may hang on one written before it in the same call), then keeps the last
    /// line on the active branch unless told not to (a turn in progress, see the type's notes; it calls
    /// `keepLastLineOnActiveBranch()` when it ends). Returns the entries as written.
    @discardableResult
    public func append(_ records: [Record], keepingLastLineOnActiveBranch: Bool = true) throws -> [ConversationEntry] {
        let written = try write(records)
        if keepingLastLineOnActiveBranch { try keepLastLineOnActiveBranch() }
        return written
    }

    @discardableResult
    public func append(_ record: Record, keepingLastLineOnActiveBranch: Bool = true) throws -> ConversationEntry {
        try append([record], keepingLastLineOnActiveBranch: keepingLastLineOnActiveBranch)[0]
    }

    /// The step 1 rule for writers: when pi would open the file somewhere else (its last line, without erased and side
    /// entries, is not on FlowDown's active branch), a select record under the active leaf. Every write here applies it;
    /// a turn that deferred it calls this when it ends.
    /// The file is then flushed to the disk (`synchronize`): this ends every write outside a turn, and every turn.
    public func keepLastLineOnActiveBranch() throws {
        if let leaf = tree.activeLeafId {
            func shown(_ path: [ConversationEntry]) -> [String] {
                path.filter { !$0.isErased && !ConversationTree.isSideEntry($0) }.map(\.id)
            }
            if shown(tree.path(to: contents.lines.last?.id)) != shown(tree.activePath) { try write([Self.select(under: leaf)]) }
        }
        try synchronize()
    }

    /// Flushes the jsonl to the disk (`fsync`, not `F_FULLFSYNC`; mapping section 四): what a turn appended survives a
    /// crash or a power loss once it ends, a torn last line at most before. Nothing when the store is closed.
    public func synchronize() throws {
        guard !isClosed else { return }
        let location = location
        let storeRef = StoreBox(self)
        try fileWork("flush the file of conversation \(conversationId)") {
            try location.withPackage {
                try DataAreaFiles.synchronize(ConversationPackage.jsonlURL(package: $0), filePresenter: storeRef.store?.ownFilePresenter)
            }
        }
    }

    /// Opens the branch that ends at `leafId` (a leaf from `ConversationTree.branches(at:)` or `leafId(below:)`): a
    /// `flowdown.select` record under it, unless it is the active leaf already.
    public func select(leaf leafId: String) throws {
        guard tree.entry(id: leafId) != nil else { throw StoreError.unknownEntry(leafId) }
        if tree.activeLeafId != leafId { try write([Self.select(under: leafId)]) }
        try keepLastLineOnActiveBranch()
    }

    /// Erases entries in place (`ConversationErasure`): the file is rewritten with their content gone. An assistant
    /// that called tools keeps its calls (and so its results stay answered) unless `dropToolCalls` holds its id. The
    /// selects and context edits they leave pointing at nothing go too (`pointersLeft(erasing:)`).
    public func erase(_ ids: Set<String>, dropToolCalls: Set<String> = []) throws {
        try eraseInFile(ids.union(pointersLeft(erasing: ids)), dropToolCalls: dropToolCalls)
        try keepLastLineOnActiveBranch()
    }

    /// The selects and context edits erasing `ids` leaves pointing at nothing, not erased yet. Both are written under the
    /// active leaf and show nothing themselves (a select opens a branch, an edit changes how a message above it shows), and
    /// the active leaf can be either, so they hang in chains under a reply: "Use This Version" on another reply, an Edit,
    /// Edit Thinking or Rewrite, and a delete elsewhere each write one under the one before. Left behind when the reply
    /// is erased, the last of the chain is the newest entry of a branch that shows nothing: the turn opens there with no
    /// reply and no switcher, and the next message goes there, beside the replies left (review of commit 8, S1; of
    /// commit 9, H-1). Taken:
    /// - every edit of an erased record (wherever it hangs, below its target): it edits nothing any more, and an erased
    ///   reply that keeps its tool calls would show the edited text again;
    /// - every select below an erased record, found walking down through selects and edits only: it opens a branch that
    ///   is gone;
    /// - every edit found that way whose target was erased before.
    /// An edit of a message that stays is kept: that message still shows it on the branch (an earlier message edited,
    /// then the last reply deleted, still shows the edit, as on today's path). Where such an edit is all that is left
    /// below the erased records, it shows nothing of its own, so it opens no branch (`ConversationTree.branches(at:)`),
    /// and the turn opens on a reply left.
    ///
    /// The walk starts at the erased records that are neither a select nor an edit (review of commit 10, M-A): an edit
    /// of an erased message hangs where the active leaf was when it was made, often on a branch that stays (an earlier
    /// reply edited while a later reply showed), and a select below it opens that branch, which is not gone. The edit
    /// goes; the select stays, and its branch stays the one shown. A select or an edit erased with a record is reached
    /// from that record.
    func pointersLeft(erasing ids: Set<String>) -> Set<String> {
        var gone = ids
        for entry in tree.entries {
            guard let current = tree.entry(id: entry.id), !current.isErased, !gone.contains(current.id),
                  case let .contextEdit(targetId, _) = current.body, ids.contains(targetId)
            else { continue }
            gone.insert(current.id)
        }
        var seen = ids
        var frontier = Array(ids).filter { id in tree.entry(id: id).map { !Self.isSelect($0) && !Self.isContextEdit($0) } ?? false }
        while let id = frontier.popLast() {
            for child in tree.children(of: id) where seen.insert(child.id).inserted {
                if Self.isSelect(child) {
                    gone.insert(child.id)
                } else if case let .contextEdit(targetId, _) = child.body {
                    if tree.entry(id: targetId)?.isErased == true { gone.insert(child.id) }
                } else {
                    continue
                }
                frontier.append(child.id)
            }
        }
        return gone.subtracting(ids).filter { tree.entry(id: $0)?.isErased == false }
    }

    /// The records erasing `ids` would leave with nothing below them to show: the selects and context edits left pointing
    /// at nothing (`pointersLeft(erasing:)`), the rest of a retried version whose last reply row `ids` delete, or whose
    /// stop hint when the rest then shows nothing, beside another version (`versionLeftBehind(erasing:)`: its tool steps
    /// and hints), and, up from each erased record (through records erased before), the system records a turn wrote for
    /// itself (the sections or tools that changed before its reply, `isTurnSystemRecord`) that keep no live entry below.
    /// A retry writes one when the sections changed, under the message beside the other replies: left behind, it would
    /// be the newest branch there and the turn would open on it, showing no reply and no switcher (commit 7 retest, A1).
    /// A system record with a message or a reply live below it stays, as do the records above it; a select or an edit
    /// below it keeps nothing (an Edit or a Rewrite of the reply, then its delete, left the turn empty: review of commit
    /// 9, H-1), nor does a hint taken with the reply. The walk goes on up past a record erased before (by an earlier
    /// delete; "delete this and after" erased the hints shown right before the record first, in a write of its own,
    /// until commit 18: review of commit 10, H-A). A system prompt (a system record with text: the conversation's base
    /// prompt, written once as it is made, or one converted from the database) is never taken: no later turn writes it
    /// again, so every later request would go out without it (review of commit 8, H1). A tool step taken is erased with
    /// its calls (`erase`'s `dropToolCalls`), as its results go with it.
    public func recordsLeftBehind(erasing ids: Set<String>) -> Set<String> { leftBehind(erasing: ids).records }

    /// Delete, as the message menu does it (`FDConvSession.delete`): erases `ids` with the records they leave behind
    /// (`recordsLeftBehind`). The records taken with a version lose their calls, and so do the replies `ids` delete whose
    /// version goes with them (review of commit 12, M-b: a reply with text or thinking before its calls, deleted after the
    /// final text), as all their results go: no call is left unanswered. A reply that calls tools, deleted while its
    /// version stays, keeps its calls, so its results stay answered. The conversation then ends where `settle` puts it,
    /// as after Delete This And After: below the deepest record of the branch shown that still shows (`deepestShown`;
    /// review of commit 15, Medium A: the select that kept an older version of a turn above open hangs below the reply
    /// deleted and goes with it, and the tree opened the newest version there), on through the leaf its branches open
    /// at, or on a version of the turn with a reply row (`newestVersionLeaf`: the one shown before when it still is one,
    /// else the newest; review of commit 15, Low B), with the edits the messages above showed (review of commit 14,
    /// Medium 2: an edit made while the version deleted showed hangs on its branch, which no longer opens). A version
    /// deleted ends at its turn's message, then the version rule; when nothing of the branch shown is left, where the
    /// tree opens. `fileSteps` (`fileSteps(inTurnOf:)`) go with a turn's last reply, their calls included. Returns the
    /// records erased besides `ids`.
    @discardableResult
    public func erase(deleting ids: Set<String>, fileSteps: FileSteps = FileSteps()) throws -> Set<String> {
        let ids = ids.union(fileSteps.records)
        let left = leftBehind(erasing: ids)
        let erased = ids.union(left.records)
        let shown = tree.activePath
        let edits = editsShown(on: shown, erasing: erased, without: fileSteps.calls)
        try eraseInFile(
            erased.union(pointersLeft(erasing: erased)), dropToolCalls: left.records.union(left.replies).union(fileSteps.records), calls: fileSteps.calls,
        )
        let leaf = deepestShown(on: shown).map { tree.leafId(below: $0) ?? $0 } ?? tree.activeLeafId
        try settle(at: leaf, leaving: shown, edits: edits)
        return left.records.union(fileSteps.records)
    }

    /// What the files the model wrote in a turn leave behind them (`fileSteps(inTurnOf:)`): the records to erase, and the
    /// calls to take out of the replies that stay, by the reply's id.
    public struct FileSteps: Sendable {
        public var records: Set<String> = []
        public var calls: [String: Set<String>] = [:]

        public init() {}
    }

    /// What is behind the file cards of the turn `replyId` is in, on the branch shown through it: the tool results that hold
    /// a file the model wrote for the user, and the calls they answer, whose arguments hold the file's text again. A reply
    /// that only made those calls goes whole, thinking before them included; one that says something or made other calls
    /// loses only those. The cards show below the turn's last reply, so deleting that one takes these too.
    public func fileSteps(inTurnOf replyId: String) -> FileSteps {
        var steps = FileSteps()
        // The reply whose results follow.
        var caller: String?
        var staysCaller = false
        var files: [(result: String, call: String)] = []
        func endCaller() {
            guard !files.isEmpty else { return }
            steps.records.formUnion(files.map(\.result))
            guard let caller else { return }
            if staysCaller { steps.calls[caller] = Set(files.map(\.call)) } else { steps.records.insert(caller) }
        }
        for entry in FDConvDisplayRows.turn(of: replyId, on: shownPath(through: replyId)) where ConversationTree.isInContext(entry) {
            switch entry.body {
            case let .message(.assistant(reply)):
                endCaller()
                let saysMore = reply.content.contains { block in
                    switch block {
                    case .toolCall, .thinking: false
                    case let .text(text): !text.text.isEmpty || text.fd?.kind != nil
                    default: true
                    }
                }
                (caller, staysCaller, files) = (entry.id, saysMore && entry.id != replyId, [])
            case let .message(.toolResult(result)):
                if FDConvDisplayRows.holdsWrittenFile(result) { files.append((entry.id, result.toolCallId)) } else { staysCaller = true }
            default:
                break
            }
        }
        endCaller()
        return steps
    }

    /// The deepest record of `path` the conversation can end at now (`endsConversation`): after an erase, the record of
    /// the branch shown before where the conversation ends, as `shownAncestor` is for Delete This And After.
    func deepestShown(on path: [ConversationEntry]) -> String? {
        path.last { entry in tree.entry(id: entry.id).map(endsConversation) ?? false }?.id
    }

    /// Whether a delete can end the conversation at `entry` (`deepestShown` for Delete, `shownAncestor` for Delete This
    /// And After: one rule): it shows something of its own (`shows`; a side entry, which describes the conversation, left
    /// out), and the branch from it leads somewhere (`ConversationTree.branches(at:)`: the view at the leaf it opens at
    /// shows it or a record below it). A reply with tool calls and no results, or an erased reply that keeps its calls,
    /// with nothing below it that shows, is hidden: the leaf below it is none (or an edit), and ending there wrote a
    /// select under the hidden reply, which opened a branch that shows nothing, and the next message went below it, its
    /// calls on pi's path with no result (review of commit 16, Low 1). The record above it is where the conversation ends.
    func endsConversation(_ entry: ConversationEntry) -> Bool {
        guard Self.shows(entry), !ConversationTree.isSideEntry(entry) else { return false }
        let branches = entry.parentId.flatMap { $0 == entry.id ? nil : tree.branches(at: $0) } ?? tree.rootBranches()
        return branches.contains { $0.entryId == entry.id }
    }

    /// `recordsLeftBehind`, with the replies `ids` delete whose version goes with them (`versionLeftBehind`).
    func leftBehind(erasing ids: Set<String>) -> (records: Set<String>, replies: Set<String>) {
        let version = versionLeftBehind(erasing: ids)
        var gone = ids.union(version.records)
        /// Whether something live hangs below `id` once `gone` is erased (a side entry, a select or a context edit shows
        /// nothing; what hangs below an erased record still counts). Iterative: the erased records below can be a whole
        /// long conversation (Delete This And After on the first reply of a turn; review of commit 13, L-4).
        func keepsSomething(_ id: String) -> Bool {
            var seen: Set<String> = []
            var below = [id]
            while let next = below.popLast() {
                for child in tree.children(of: next) where seen.insert(child.id).inserted {
                    let shows = !gone.contains(child.id) && !ConversationTree.isSideEntry(child) && !Self.isSelect(child) && !Self.isContextEdit(child)
                        && ConversationTree.isInContext(child)
                    if shows { return true }
                    below.append(child.id)
                }
            }
            return false
        }
        var frontier = Array(gone)
        var walked: Set<String> = []
        while let id = frontier.popLast() {
            guard let parentId = tree.entry(id: id)?.parentId, !gone.contains(parentId), walked.insert(parentId).inserted,
                  let parent = tree.entry(id: parentId)
            else { continue }
            if parent.isErased {
                frontier.append(parentId)
                continue
            }
            guard Self.isTurnSystemRecord(parent), !keepsSomething(parentId) else { continue }
            gone.insert(parentId)
            frontier.append(parentId)
        }
        return (gone.union(pointersLeft(erasing: gone)).subtracting(ids), version.replies)
    }

    /// What deleting replies leaves of their version (the PM's rule, review of commit 12). A retry writes its version
    /// below the turn's message: a system record (the sections or tools that changed), the prompt cache's hint (tools
    /// switched on, say: "the available tools changed"), the steps of a reply that uses tools (its calls, in a reply of
    /// their own or after the reply's text or thinking, and their results, one round or more), the reply's text, and a
    /// hint of how it ended (a stop, the tool round limit). A version is a version as long as it has a reply row (text or
    /// thinking) in its turn. Deleting its last one left the rest as all its branch showed: the turn opened on the hints
    /// or the tool rows with no reply and no switcher, the other version could not be reached, and the next message went
    /// on below, the model still seeing the calls (review of commit 10, L-1: the stop hint; of commit 11, M-1: the steps
    /// and the prompt cache's hint; of commit 12, M-b: a reply with text or thinking before its calls, deleted after the
    /// final text). So when the replies `ids` erase (`ids` holds a reply) leave their version no reply row in its turn,
    /// the rest of it goes with them: its tool steps (`isToolStep`) and hints (`versionRest`); the system record its turn
    /// wrote goes in `recordsLeftBehind`, and the replies erased lose their calls (`replies`, for `erase(deleting:)`).
    /// A hint `ids` erase starts the rule too (PM msgs 5466 and 5468, on commit 17's open point), but only when the rest
    /// of its version then shows nothing at all (`showsNothing`). A retry stopped after its call, before any result, has
    /// no reply row: a reply with only the call (hidden), the stop hint below it, and a system record above it when the
    /// sections changed (as with Dynamic System Info on). The hint deleted, the rest stayed: the lone system record was
    /// the newest branch that leads, so the turn opened on it and showed only the message, with no switcher (with no
    /// system record, the hidden reply stayed and the other version opened). Now the rest goes with the hint, the system
    /// record in `recordsLeftBehind`, and the other version opens, the same either way; so too when the hint goes as the
    /// row right before a message deleted below it (`eraseSubtree(from:with:)`; a single Delete of a message with no
    /// reply). A retry stopped after a result (its tool rows still show), or that shows another hint (the prompt
    /// cache's), keeps everything, as today. A hint has no calls: `replies` holds only replies.
    /// Only when:
    /// - nothing else of the version shows (`versionRest`): no reply row left, no message the user wrote below it (the
    ///   conversation went on), no error row. Otherwise its tool rows and hints stay, as today;
    /// - its fork, the turn's message, has another version: a branch with a reply row in that turn
    ///   (`FDConvDisplayRows.turnReply`, what the switcher lists). A branch that shows only a hint (a send stopped before
    ///   any reply) is no version (review of commit 12, L-1), and a turn with one version keeps everything, as today.
    /// The walk up from a reply or a hint stays in its turn (`turnFork`): it stops at the turn's message, erased or not,
    /// and a record whose turn's message `ids` erase too (Delete This And After on a later message) has no version left:
    /// its whole turn goes, and nothing of the turn above is taken (review of commit 12, M-a): the rule covers the
    /// version this delete leaves with no reply row, and Delete This And After on a later message never changes the turn
    /// above (PM msg 5419), but for a retry there that showed only the hint deleted with the message (msg 5468, 3).
    /// Which branch the turn then opens on is `settle`'s.
    func versionLeftBehind(erasing ids: Set<String>) -> (records: Set<String>, replies: Set<String>) {
        // Per branch of a turn (its first record below the turn's message): the fork, and the replies `ids` erase there.
        var turns: [String: (fork: String?, replies: [String])] = [:]
        for id in ids {
            guard let entry = tree.entry(id: id), !entry.isErased else { continue }
            let reply = if case .message(.assistant) = entry.body { true } else { false }
            guard reply || Self.isHint(entry), let turn = turnFork(of: id, erasing: ids) else { continue }
            var branch = turns[turn.top] ?? (fork: turn.fork, replies: [])
            if reply { branch.replies.append(id) }
            turns[turn.top] = branch
        }
        var taken: Set<String> = []
        var replies: Set<String> = []
        for (top, branch) in turns {
            guard let rest = versionRest(from: top, erasing: ids), !branch.replies.isEmpty || showsNothing(rest),
                  hasAnotherVersion(at: branch.fork, beside: top)
            else { continue }
            taken.formUnion(rest)
            replies.formUnion(branch.replies)
        }
        return (taken, replies)
    }

    /// Whether the rest of a version (`versionRest`) shows nothing in the view: replies holding only calls (an erased
    /// one keeping its calls included) and none of their results, which hang below them in the rest, so no call there is
    /// answered and the view hides them all (`ConversationTree`: a reply holding only calls, none of them answered, is
    /// hollow). Anything else shows: a tool's result (its tool row), a hint, a legacy step, a message holding a tool's
    /// files.
    func showsNothing(_ rest: Set<String>) -> Bool {
        rest.allSatisfy { id in
            guard let entry = tree.entry(id: id), case .message(.assistant) = entry.body else { return false }
            return true
        }
    }

    /// The fork above the reply or hint `id`, the message of the user its turn starts with (erased or not; the roots
    /// when there is none), and the first record of its branch below it. Nil when `ids` erase that message too:
    /// the whole turn goes. The walk never goes above the message.
    func turnFork(of id: String, erasing ids: Set<String>) -> (fork: String?, top: String)? {
        var top = id
        var seen: Set<String> = [id]
        var current = tree.entry(id: id)?.parentId
        while let parentId = current, let parent = tree.entry(id: parentId) {
            guard seen.insert(parentId).inserted else { return nil }
            if FDConvDisplayRows.isUserMessage(parent) {
                guard !ids.contains(parentId) else { return nil }
                return (fork: parentId, top: top)
            }
            top = parentId
            current = parent.parentId
        }
        return (fork: nil, top: top)
    }

    /// The tool steps (`isToolStep`) and hints of the branch from `top` down, every branch below it included, that
    /// erasing `ids` leaves as all it shows; nil when anything else there shows once `ids` are erased (a reply row, a
    /// message the user wrote, an error row), or anything at all of a later turn (below a message of the user, erased or
    /// not: what shows there is the conversation gone on). Records that show nothing (selects, edits, a turn's system
    /// record), side entries and records erased are passed.
    func versionRest(from top: String, erasing ids: Set<String>) -> Set<String>? {
        var rest: Set<String> = []
        var seen: Set<String> = [top]
        var frontier = [(id: top, laterTurn: false)]
        while let next = frontier.popLast() {
            guard let entry = tree.entry(id: next.id) else { continue }
            let laterTurn = next.laterTurn || FDConvDisplayRows.isUserMessage(entry)
            for child in tree.children(of: next.id) where seen.insert(child.id).inserted {
                frontier.append((child.id, laterTurn))
            }
            guard !ids.contains(entry.id), Self.shows(entry), !ConversationTree.isSideEntry(entry) else { continue }
            guard !laterTurn, Self.isToolStep(entry) || Self.isHint(entry) || Self.isFlowDownCompaction(entry) else { return nil }
            rest.insert(entry.id)
        }
        return rest
    }

    /// Whether the fork (the roots when nil) has a branch besides the one from `top` with a reply row in the turn below
    /// the fork (`FDConvDisplayRows.turnReply`): another version, which the switcher lists and the turn can open on.
    func hasAnotherVersion(at fork: String?, beside top: String) -> Bool {
        let branches = fork.map { tree.branches(at: $0) } ?? tree.rootBranches()
        return branches.contains { $0.entryId != top && isVersion($0) }
    }

    /// Whether a branch at a fork shows a reply row in the turn below the fork (`FDConvDisplayRows.turnReply`): a version
    /// of the turn, as the switcher lists it.
    func isVersion(_ branch: ConversationTree.Branch) -> Bool {
        guard let segment = tree.segment(from: branch.entryId, to: branch.leafId) else { return false }
        let edits = ConversationTree.latestEdits(tree.path(to: branch.leafId))
        return FDConvDisplayRows.turnReply(segment[...], tree: tree, edits: edits, emptyMessage: "") != nil
    }

    /// The rule for where a delete leaves a turn (the PM's, review of commit 14, Low 1; it was L-2 of the review of commit
    /// 13): the leaf of a version of the turn with a reply row (a branch at the fork with a reply row in the turn,
    /// `isVersion`), to open instead of `leaf`, the leaf the tree opens after the delete, when the delete left the
    /// branch shown before (`shown`, its path) and the branch the tree opens instead, at the record where the two part
    /// (the turn's message; the roots when they part there), shows only tool steps or hints with nothing below them
    /// (`versionRest`). The version is the one shown before when it still is one (review of commit 15, Low B: a merged
    /// file can hold an older version that showed), else the newest. Nil otherwise: the conversation ends on the branch
    /// shown before (Delete This And After on a later message: the turn above keeps its tool rows, review of commit 12,
    /// M-a), or on a branch that shows a reply, or a message of the user below (the conversation went on there: review
    /// of commit 14, Medium 1), or no version is left.
    /// The tree opens the newest branch that leads somewhere, which can be a newer retry with no reply row (stopped after
    /// its calls, at the tool round limit, or only a failure's hint): the turn opened on its tool rows or hint, with no
    /// switcher, and the version beside it could not be reached, whether a version went with the delete (L-2) or the
    /// branch shown before had nothing left (B showing nothing, then Delete This And After on the next question: Low 1).
    func newestVersionLeaf(leaving shown: [ConversationEntry], opening leaf: String) -> String? {
        let path = tree.path(to: leaf)
        var index = 0
        while index < path.count, index < shown.count, path[index].id == shown[index].id { index += 1 }
        guard index < path.count, index < shown.count else { return nil }
        let fork = index > 0 ? path[index - 1].id : nil
        let branches = fork.map { tree.branches(at: $0) } ?? tree.rootBranches()
        guard let opened = branches.first(where: { $0.entryId == path[index].id }), !isVersion(opened),
              versionRest(from: opened.entryId, erasing: []) != nil,
              let version = branches.first(where: { $0.entryId == shown[index].id && isVersion($0) }) ?? branches.last(where: isVersion),
              version.leafId != leaf
        else { return nil }
        return version.leafId
    }

    /// A record that is one step of a reply's use of tools, with no row of its own the user can delete: a reply (in the
    /// conversation, an erased one keeping its calls included) that calls tools with no text, thinking or placeholder, a
    /// tool's result, a message holding a tool's files, or a legacy step.
    static func isToolStep(_ entry: ConversationEntry) -> Bool {
        guard ConversationTree.isInContext(entry) else { return false }
        switch entry.body {
        case let .message(.assistant(reply)):
            let calls = reply.content.contains { if case .toolCall = $0 { true } else { false } }
            return calls && !FDConvDisplayRows.makesRow(reply)
        case .message(.toolResult):
            return true
        case let .message(.user(user)):
            return user.fd?.attachmentHolder == true
        case let .custom(customType, _):
            return customType == ConversationFileFormat.CustomType.legacyStep
        default:
            return false
        }
    }

    /// The closest record above `id` the conversation can end at (`endsConversation`, as for Delete), past those that show
    /// nothing, or that are hidden with nothing below them that shows (review of commit 16, Low 1); nil when there is none.
    func shownAncestor(of id: String) -> String? {
        var seen: Set<String> = [id]
        var current = tree.entry(id: id)?.parentId
        while let parentId = current, seen.insert(parentId).inserted, let parent = tree.entry(id: parentId) {
            if endsConversation(parent) { return parentId }
            current = parent.parentId
        }
        return nil
    }

    /// Whether a record shows something of its own in the conversation: not erased (or an erased reply that keeps its
    /// tool calls), and neither a select, a context edit nor a turn's system record.
    static func shows(_ entry: ConversationEntry) -> Bool {
        ConversationTree.isInContext(entry) && !isSelect(entry) && !isContextEdit(entry) && !isTurnSystemRecord(entry)
    }

    /// "Delete this and after" (Ato 5291): erases the record and every entry below it on every branch, tool calls
    /// included, so no branch is left hanging under an erased record. The conversation's own side entries below it
    /// (title `session_info`, `flowdown.meta`) are kept: they describe the conversation, not the branch, and never make
    /// a branch. The records the erase leaves with nothing below them go too (`recordsLeftBehind`): the system record a
    /// retry wrote for the reply erased (review of commit 10, H-A: it stayed, and the turn opened on it, with no reply and
    /// no switcher), and the rest of a retried reply's version (its prompt cache hint, its tool steps with their calls:
    /// review of commit 11, M-1). Only the record's own turn can lose a version: from a message of the user, the turn
    /// above keeps its tool steps, hints and version (`turnFork`; review of commit 12, M-a).
    /// Afterwards the active branch ends at the closest record above that shows something (`shownAncestor`: past the
    /// records erased, the selects, edits and system records a retry writes before its reply, such as the edits of
    /// earlier messages carried to its branch, and a reply hidden with nothing below it that shows, as for Delete), on
    /// through the leaf its remaining branches open at (`leafId(below:)`): a
    /// select record there when another branch would open otherwise. A select under that record itself would make a
    /// branch beside the replies it keeps; one under a record that shows nothing would make a branch of it (the edit a
    /// retry carried to its branch, H-A), so a select goes under a record that shows nothing only when no branch below
    /// the record shows anything (the edits hanging there stay on the branch). The select goes under the leaf below the
    /// anchor, never beside existing children. Where the conversation then ends is `settle`'s, as for Delete: the turn
    /// opens on its newest version with a reply row when the branch it opens on instead of the one shown shows only tool
    /// steps or hints (`newestVersionLeaf`; review of commit 13, L-2; of commit 14, Medium 1 and Low 1).
    ///
    /// The messages above keep the edits they showed (`editsShown`, `keepEdits`): an Edit, Edit Thinking or Rewrite of an
    /// earlier message is written under the active leaf, so one made while a later turn showed hangs in that turn and was
    /// erased with it, and the earlier message showed and sent its old text again (review of commit 13, M-1; today's
    /// path edits the row itself, which this delete never touches). The latest edit each of them showed is written again
    /// where the conversation ends up, as `carryEdits(toBranchAt:)` carries edits to a new branch.
    ///
    /// `before`: the rows the session erases with the record, the supplement rows shown right before it (today deletes
    /// them with a message), erased in the same write and by the same rules (review of commit 17, msg 5468): a retry in
    /// the turn above that showed only hints, and then shows nothing, goes (`versionLeftBehind`); one whose tool rows
    /// still show stays. They were erased in a write of their own first, which never reached `recordsLeftBehind`: the
    /// retry stayed, showing nothing (a lone system record opened, with no switcher), and that write could leave a
    /// select of its own. Only those rows are taken (`supplementRows(before:)`: on the branch shown, right before the
    /// record's row, one run; review of commit 18, Low 2). Any other id is left alone (`ignoresBefore`: an error in the
    /// log in every build, Release included, and a DEBUG assert besides): a message, a record of another branch or a hint
    /// further up would be erased without what hangs below it.
    ///
    /// `fileSteps` (`fileSteps(inTurnOf:)`) go too, as with Delete, when the turn's last reply is among the records erased.
    public func eraseSubtree(from recordId: String, with before: Set<String> = [], fileSteps: FileSteps = FileSteps()) throws {
        guard tree.entry(id: recordId) != nil else { throw StoreError.unknownEntry(recordId) }
        let below = subtree(of: recordId).filter { $0.id == recordId || !Self.describesConversation($0) }.map(\.id)
        let rows = before.isEmpty ? [] : before.intersection(supplementRows(before: recordId))
        if rows.count < before.count { ignoresBefore(before.subtracting(rows)) }
        let ids = Set(below).union(rows).union(fileSteps.records)
        let left = leftBehind(erasing: ids)
        let erased = ids.union(left.records)
        let shown = shownPath(through: recordId)
        let edits = editsShown(on: shown, erasing: erased, without: fileSteps.calls)
        try eraseInFile(erased, dropToolCalls: erased, calls: fileSteps.calls)
        try settle(at: shownAncestor(of: recordId).map { tree.leafId(below: $0) ?? $0 }, leaving: shown, edits: edits)
    }

    /// Where a delete leaves the conversation, for Delete and Delete This And After alike (review of commit 14, Low 1: one
    /// place): at `leaf`, the leaf below the record of the branch shown where the delete stops (Delete: the deepest that
    /// still shows; Delete This And After: the closest above the record; nil: nothing above is left), or at a version of
    /// the turn with a reply row instead (`newestVersionLeaf`), with the edits the messages above showed written again
    /// below it (`keepEdits`), and a select under it when the tree would open elsewhere. Then pi's last line is kept on
    /// the active branch, once: the erase itself writes no select (review of commit 14, Low 3: one went under the branch
    /// the tree opened, then another under the version chosen).
    private func settle(at leaf: String?, leaving shown: [ConversationEntry], edits: [ConversationEntry]) throws {
        if var leaf {
            leaf = newestVersionLeaf(leaving: shown, opening: leaf) ?? leaf
            leaf = try keepEdits(edits, below: leaf)
            if tree.activeLeafId != leaf { try write([Self.select(under: leaf)]) }
        }
        try keepLastLineOnActiveBranch()
    }

    /// The branch shown through `recordId`: the active branch, or the one `recordId` opens at when the active branch does
    /// not go through it.
    func shownPath(through recordId: String) -> [ConversationEntry] {
        let active = tree.activePath
        return active.contains { $0.id == recordId } ? active : tree.path(to: tree.leafId(below: recordId) ?? recordId)
    }

    /// The supplement rows (`Message.Role.isSupplementKind`: hints, a converted attachment's hint, web searches) shown
    /// right before the row of `recordId` on the branch shown through it (`shownPath(through:)`), one run up to the first
    /// row of another kind: what today deletes with a message (`deleteSupplementMessage(nextTo:)`), and what the session
    /// collects from the rows it shows (`FDConvSession.delete`, `deleteCurrentAndAfter`). The rows are the view's, by the
    /// role of the row each item shown makes (`FDConvDisplayRows.rowRole(of:)`, `rows(of:)`'s rules, with no row built:
    /// review of commit 19, Low 2), so records that make no row (a turn's system record, a reply with only calls, a
    /// select, an edit) are passed as the view passes them. Empty when `recordId` makes no row there.
    func supplementRows(before recordId: String) -> Set<String> {
        let items = tree.displayItems(leafId: shownPath(through: recordId).last?.id)
        guard let index = items.firstIndex(where: { $0.entry.id == recordId }), FDConvDisplayRows.rowRole(of: items[index]) != nil
        else { return [] }
        var result: Set<String> = []
        for item in items[..<index].reversed() {
            guard let role = FDConvDisplayRows.rowRole(of: item) else { continue }
            guard role.isSupplementKind else { break }
            result.insert(item.entry.id)
        }
        return result
    }

    /// The latest context edit, on `path`, of each message on it that erasing `ids` leaves, in the order of the path: what
    /// those messages show there, before the erase takes the edits in `ids` or below them, or the branch opens elsewhere.
    /// An edit of a message `ids` erase is left out, as is one erased before. They hold what the messages keep: not the
    /// `calls` taken out of them, or writing an edit again (`keepEdits`) would bring those back.
    func editsShown(on path: [ConversationEntry], erasing ids: Set<String>, without calls: [String: Set<String>] = [:]) -> [ConversationEntry] {
        let targets = Set(path.lazy.map(\.id).filter { !ids.contains($0) })
        var latest: [String: (index: Int, edit: ConversationEntry)] = [:]
        for (index, entry) in path.enumerated() where !entry.isErased {
            guard case let .contextEdit(targetId, _) = entry.body, targets.contains(targetId) else { continue }
            latest[targetId] = (index, entry)
        }
        return latest.values.sorted { $0.index < $1.index }.map(\.edit).map { edit in
            guard case let .contextEdit(targetId, _) = edit.body, let calls = calls[targetId], let line = try? ConversationLine(encoding: edit) else { return edit }
            return (try? ConversationErasure.line(line, without: calls, rev: 0).entry()) ?? edit
        }
    }

    /// Writes `edits` (`editsShown`) again under `leaf`, one below the other, each whose message is still there, on the
    /// branch to `leaf`, and shows otherwise there (the edit was erased, or is on another branch, and that branch's latest
    /// edit of the message, if any, replaces it differently): those messages show and send as they did. Returns the last
    /// record written, the new leaf; `leaf` when none was needed.
    func keepEdits(_ edits: [ConversationEntry], below leaf: String) throws -> String {
        let path = tree.path(to: leaf)
        let onPath = Set(path.map(\.id))
        let latest = ConversationTree.latestEdits(path)
        var records: [Record] = []
        var parent = leaf
        for edit in edits {
            guard case let .contextEdit(targetId, replacement) = edit.body, onPath.contains(targetId),
                  tree.entry(id: targetId)?.isErased == false
            else { continue }
            if let shown = latest[targetId], case let .contextEdit(_, current) = shown.body, current == replacement { continue }
            let record = Record(parentId: parent, body: .contextEdit(targetId: targetId, replacement: replacement))
            records.append(record)
            parent = record.id
        }
        guard !records.isEmpty else { return leaf }
        try write(records)
        return parent
    }

    /// Writes the reply received so far when it stops early (background, stop, error): one assistant record with
    /// `stopReason` "aborted" and its content exactly as given.
    @discardableResult
    public func appendInterruptedReply(_ reply: PIAssistantMessage, parentId: String?, id: String = FDConvStore.newId()) throws -> ConversationEntry {
        var message = reply
        message.stopReason = Self.interruptedStopReason
        return try append(Record(id: id, parentId: parentId, body: .message(.assistant(message))))
    }

    /// The same reply, completed after all: the interrupted record is erased in place (with any select under it) and
    /// the complete reply written at the same parent, so there is one reply and no extra branch.
    @discardableResult
    public func replaceInterruptedReply(_ interruptedId: String, with reply: PIAssistantMessage, id: String = FDConvStore.newId()) throws -> ConversationEntry {
        guard let interrupted = tree.entry(id: interruptedId), !interrupted.isErased,
              case let .message(.assistant(message)) = interrupted.body, message.stopReason == Self.interruptedStopReason
        else { throw StoreError.notAnInterruptedReply(interruptedId) }
        let below = subtree(of: interruptedId).dropFirst()
        guard below.allSatisfy({ ConversationTree.isSideEntry($0) || Self.isSelect($0) }) else {
            throw StoreError.interruptedReplyContinued(interruptedId)
        }
        let ids = Set([interruptedId] + below.filter { !Self.describesConversation($0) }.map(\.id))
        try eraseInFile(ids, dropToolCalls: [interruptedId], keepingDraft: true)
        let written = try write([Record(id: id, parentId: interrupted.parentId, body: .message(.assistant(reply)))])
        try keepLastLineOnActiveBranch()
        return written[0]
    }

    // MARK: Reply Draft

    /// The reply being received, kept beside the file while it streams so that a crash keeps what arrived (commit 7
    /// retest, A2). The session writes it at most every couple of seconds and as the app goes to the background, and
    /// removes it once the reply is in the file (finished, stopped, failed or dropped). A draft a process that is gone
    /// left behind becomes, on the next open, the record a stopped reply gets (`appendInterruptedReply`), written once
    /// (`recoverReplyDraft`).
    public struct ReplyDraft: Codable, Hashable, Sendable {
        /// The record the reply goes under.
        public var parentId: String?
        /// The id its record gets.
        public var id: String
        /// The interrupted record written for the reply as the app went to the background: the draft replaces it.
        public var interruptedId: String?
        /// The interrupted record `interruptedId` replaces as it is written (the app went to the background again). The
        /// draft names both before that write: a crash in between leaves this one in the file, which the draft then
        /// replaces, so the reply is kept once (review of commit 8, L2).
        public var previousInterruptedId: String?
        /// What arrived so far, as its interrupted record holds it.
        public var reply: PIAssistantMessage
        /// The images the model generated so far, each the holder record it gets after the reply (its files already in
        /// the package): written after the reply's record, or where it would go when nothing else arrived, so a crash
        /// keeps them as today's database keeps the holder rows it saved as each image came. Nil in drafts without one.
        public var holders: [Holder]?
        /// The process that wrote it (`FDConvStore.launchId`): a draft of the running process belongs to a reply that is
        /// still streaming, and is never recovered.
        public var launchId: String

        public init(
            parentId: String?, id: String, interruptedId: String?, previousInterruptedId: String? = nil, reply: PIAssistantMessage,
            holders: [Holder]? = nil, launchId: String = FDConvStore.launchId,
        ) {
            self.parentId = parentId
            self.id = id
            self.interruptedId = interruptedId
            self.previousInterruptedId = previousInterruptedId
            self.reply = reply
            self.holders = holders
            self.launchId = launchId
        }

        /// A holder record still to be written: the id it gets and its message.
        public struct Holder: Codable, Hashable, Sendable {
            public var id: String
            public var message: PIUserMessage

            public init(id: String, message: PIUserMessage) {
                self.id = id
                self.message = message
            }
        }
    }

    /// This process, in the drafts it writes.
    public static let launchId = UUID().uuidString.lowercased()
    /// `Local/ReplyDrafts/`: a draft is this device's (another device would take a reply still streaming here for one a
    /// process that is gone left behind), so it is never in the package, nor anywhere in the data area (step 3).
    public static let replyDraftsFolderName = "ReplyDrafts"
    /// `<local state>/ReplyDrafts/<conversation id>.json` (`localStateFolder(forRoot:)`).
    public var replyDraftURL: URL { Self.replyDraftURL(conversationId: conversationId, root: root) }

    private static func replyDraftURL(conversationId: String, root: URL) -> URL {
        localStateFolder(forRoot: root).appendingPathComponent(replyDraftsFolderName, isDirectory: true)
            .appendingPathComponent("\(conversationId).json", isDirectory: false)
    }

    /// Where a draft goes that has to make room for another one (`UnwrittenRecords`): `<conversation id>.<new id>.json`
    /// beside it. An older version of the app leaves these files alone.
    static func earlierReplyDraftURL(besides draft: URL) -> URL {
        draft.deletingPathExtension().appendingPathExtension(newId()).appendingPathExtension(draft.pathExtension)
    }

    /// The drafts that made room for another one, the one kept first in front.
    static func earlierReplyDraftURLs(besides draft: URL) -> [URL] {
        let prefix = draft.deletingPathExtension().lastPathComponent + "."
        let files = (try? FileManager.default.contentsOfDirectory(at: draft.deletingLastPathComponent(), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func kept(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        return files.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.lastPathComponent != draft.lastPathComponent }.sorted { kept($0) < kept($1) }
    }

    /// Every draft of a conversation; throws when they cannot be told.
    static func replyDraftURLs(conversationId: String, root: URL) throws -> [URL] {
        let folder = replyDraftURL(conversationId: conversationId, root: root).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(conversationId + ".") }
    }

    /// Removes everything kept beside the file of a conversation that is deleted.
    static func removeReplyDrafts(conversationId: String, root: URL) {
        let draft = replyDraftURL(conversationId: conversationId, root: root)
        for url in earlierReplyDraftURLs(besides: draft) + [draft] { try? FileManager.default.removeItem(at: url) }
    }

    /// Writes the draft over the one before it, whole (atomically), on the conversation's queue, unless that one holds a
    /// finished reply that is not in the file. One from before the conversation was opened is moved aside.
    public func writeReplyDraft(_ draft: ReplyDraft) throws {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        let unwritten = unwritten
        try fileWork("write the reply draft of conversation \(conversationId)") { try unwritten.writeDraft(draft) }
    }

    /// The draft, nil when there is none or it cannot be read.
    public func readReplyDraft() -> ReplyDraft? { try? readReplyDraft(at: replyDraftURL) }

    /// Nil when what was read is no draft; throws when it cannot be read.
    private func readReplyDraft(at url: URL) throws -> ReplyDraft? {
        let data = try queue.run("read the reply draft of conversation \(conversationId)") { try Data(contentsOf: url) }
        return try? JSONDecoder().decode(ReplyDraft.self, from: data)
    }

    /// Nothing while the package is gone, and not before every record shown is in the file: the reply the draft holds may
    /// be nowhere else (`UnwrittenRecords`).
    public func removeReplyDraft() {
        let location = location
        let unwritten = unwritten
        try? fileWork("remove the reply draft of conversation \(conversationId)") {
            guard !location.isMissing else { return }
            try unwritten.removeDraftWhenWritten()
        }
    }

    /// The process id of a draft that belongs to no reply still streaming: the reply it holds could not be written into its
    /// package, or that went away under it. Any later open recovers it, in this process too.
    public static let orphanedLaunchId = "package-gone"

    /// Whether anything arrived of a reply: text, thinking or an image.
    static func hasReceived(_ reply: PIAssistantMessage) -> Bool {
        reply.content.contains {
            switch $0 {
            case let .text(text): !text.text.isEmpty
            case let .thinking(thinking): !thinking.thinking.isEmpty
            case let .image(image): image.fd != nil || !image.data.isEmpty
            default: false
            }
        }
    }

    private func hasReplyDraft(at url: URL) -> Bool {
        (try? queue.run("look for the reply draft of conversation \(conversationId)") { FileManager.default.fileExists(atPath: url.path) }) ?? false
    }

    /// A draft left behind by a process that is gone (a crash mid-reply) written as the reply's interrupted record, then
    /// removed. The record written as the app went to the background (`interruptedId`, or the one it was about to replace
    /// when the app stopped before it was written, `previousInterruptedId`) gets the whole reply instead
    /// (`completeInterruptedReply`). Nothing is written when the reply is in the file already, when nothing had arrived, or
    /// when the record it goes under is gone; the draft is removed then too. The draft's holders (generated images) are
    /// written after the reply's record, or, when there is none (only images arrived), where it would have gone; those in
    /// the file already are not written again. A file that is no draft is removed. A draft that cannot be read stays for the
    /// next open, and so does one that cannot be written, its reply shown and written before the next record. Returns the
    /// reply record written, or the last holder written when only holders were. The drafts that made room for another one
    /// are written first.
    ///
    /// Another device may have gone on meanwhile, and what it wrote may come before or after this. So nothing here is newer
    /// than when the reply was received, not even a select to keep pi's last line on the active branch: the conversation
    /// stays where the person went on. On the conversation's queue.
    @discardableResult
    public func recoverReplyDraft() throws -> ConversationEntry? {
        guard !isClosed else { return nil }
        var written: ConversationEntry?
        var failure: Error?
        for url in Self.earlierReplyDraftURLs(besides: replyDraftURL) + [replyDraftURL] {
            do { written = try recoverReplyDraft(at: url) ?? written } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
        return written
    }

    private func recoverReplyDraft(at url: URL) throws -> ConversationEntry? {
        guard hasReplyDraft(at: url) else { return nil }
        guard let draft = try readReplyDraft(at: url) else {
            removeRecoveredDraft(at: url)
            return nil
        }
        // Shown already, and nowhere but here.
        guard draft.launchId != Self.launchId, !unwritten.lines.contains(where: { $0.id == draft.id }) else { return nil }
        func live(_ id: String?) -> ConversationEntry? { id.flatMap { tree.entry(id: $0) }.flatMap { $0.isErased ? nil : $0 } }
        func interrupted(_ id: String?) -> ConversationEntry? {
            guard let entry = live(id), case let .message(.assistant(message)) = entry.body, message.stopReason == Self.interruptedStopReason else { return nil }
            return entry
        }
        /// The time of what goes under `parentId`: when the reply was received.
        func received(under parentId: String?) -> Int64 {
            max(draft.reply.timestamp, parentId.flatMap { tree.line(id: $0)?.timestampMilliseconds }.map { $0 + 1 } ?? .min)
        }
        var written: ConversationEntry?
        // The app may have been stopped after this was written and before the draft was removed.
        let isWritten = [draft.id, draft.interruptedId, draft.previousInterruptedId].contains { id in
            guard let entry = live(id), case let .message(.assistant(message)) = entry.body else { return false }
            return message == draft.reply
        }
        if !isWritten, tree.entry(id: draft.id) == nil, Self.hasReceived(draft.reply) {
            let half = interrupted(draft.interruptedId) ?? interrupted(draft.previousInterruptedId)
            if let half, let completed = try completeInterruptedReply(half, with: draft.reply) {
                written = completed
            } else if draft.parentId == nil || live(draft.parentId) != nil {
                var reply = draft.reply
                reply.stopReason = Self.interruptedStopReason
                var record = Record(id: draft.id, parentId: draft.parentId, body: .message(.assistant(reply)))
                record.milliseconds = received(under: draft.parentId)
                do { written = try append(record, keepingLastLineOnActiveBranch: false) } catch {
                    if (draft.holders ?? []).isEmpty { showRecovered(record, from: url, error: error) }
                    throw error
                }
            } else if half != nil, let parentId = draft.parentId {
                // The file was replaced just now: the draft stays for the next open.
                throw StoreError.unknownEntry(parentId)
            }
        }
        if let holders = draft.holders, !holders.isEmpty {
            // Under the reply's record when it is in the file; otherwise where it would have gone, when that is there.
            let reply = live(draft.id) ?? live(draft.interruptedId) ?? live(draft.previousInterruptedId)
            let anchor: String?? = reply != nil ? .some(reply?.id) : (draft.parentId == nil || live(draft.parentId) != nil ? .some(draft.parentId) : nil)
            if var parent = anchor {
                var records: [Record] = []
                var milliseconds = received(under: parent)
                for holder in holders {
                    if tree.entry(id: holder.id) != nil {
                        parent = holder.id
                        continue
                    }
                    var record = Record(id: holder.id, parentId: parent, body: .message(.user(holder.message)))
                    record.milliseconds = milliseconds
                    milliseconds += 1
                    records.append(record)
                    parent = record.id
                }
                if !records.isEmpty {
                    let holders = try append(records, keepingLastLineOnActiveBranch: false)
                    if written == nil { written = holders.last }
                }
            }
        }
        try synchronize()
        removeRecoveredDraft(at: url)
        return written
    }

    private func removeRecoveredDraft(at url: URL) {
        let location = location
        let unwritten = unwritten
        try? fileWork("remove the recovered reply draft of conversation \(conversationId)") {
            guard !location.isMissing else { return }
            try unwritten.removeRecoveredDraft(at: url)
        }
    }

    /// A recovered reply the file refused: in memory, and written before the next record, as one that just ended.
    private func showRecovered(_ record: Record, from url: URL, error: Error) {
        if error is StoreError { return }
        if case .readOnly? = error as? DataAreaError { return }
        let entry = ConversationEntry(id: record.id, parentId: record.parentId, timestamp: timestamp(of: record), fd: record.fd, body: record.body)
        guard let line = try? ConversationLine(encoding: entry) else { return }
        unwritten.addRecovered(line, from: url, error: error)
        remember(line)
        rebuildTree()
        tellUnwrittenChange()
    }

    /// The whole reply into the record of its half, which keeps its id, place and time and gets a newer `fd.rev`: every
    /// device takes it over the half (`ConversationMerge`), and what another device wrote below the half stays below the
    /// reply. An erase of the half wins over it. Nil, with nothing written and the tree as the file is now, when the half
    /// is not in the file any more: iCloud may have replaced the file since it was read.
    private func completeInterruptedReply(_ interrupted: ConversationEntry, with reply: PIAssistantMessage) throws -> ConversationEntry? {
        var entry = interrupted
        let rev = max(ConversationTimestamp.milliseconds(of: now()), (interrupted.fd?.rev).map(ConversationTimestamp.after) ?? .min)
        entry.fd = EntryFD(rev: rev, pts: interrupted.fd?.pts)
        entry.body = .message(.assistant(reply))
        let line = try ConversationLine(encoding: entry)
        let location = location
        let unwritten = unwritten
        let presenter = ownFilePresenter
        let (current, isCompleted): (ConversationFileContents, Bool) = try queue.run("complete a reply in the file of conversation \(conversationId)") {
            try location.withPackage { package in
                let jsonl = ConversationPackage.jsonlURL(package: package)
                try unwritten.write(to: jsonl, filePresenter: presenter)
                return try DataAreaFiles.writing(jsonl, options: .forReplacing, filePresenter: presenter) { actual in
                    var contents = try ConversationFileContents.parse(Data(contentsOf: actual))
                    guard contents.lines.contains(where: { $0.id == line.id && !$0.isErased }) else { return (contents, false) }
                    contents.lines = contents.lines.map { $0.id == line.id && !$0.isErased ? line : $0 }
                    try DataAreaFiles.replaceItem(at: actual, with: contents.serialized())
                    return (contents, true)
                }
            }
        }
        load(current)
        return isCompleted ? entry : nil
    }

    // MARK: Attachments

    /// Puts bytes into the package's `attachments/` under their content name (`ConversationAttachmentFile.fileName`),
    /// unless a file of that name is there already, and returns the name for a block's `fd.file`. Empty bytes store
    /// nothing and give nil, as the converter leaves out an empty file.
    /// From the main thread the file is written on the conversation's queue, before every record handed to it after this
    /// (`handsFileWorkOver`), and the name comes back at once.
    @discardableResult
    public func storeAttachment(_ data: Data, type: ConversationAttachmentFile.FileType) throws -> String? {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        guard !data.isEmpty else { return nil }
        let name = ConversationAttachmentFile.fileName(for: data, type: type)
        let location = location
        try DataAreaRegistry.checkWritable(location.url)
        AttachmentCleanup.noteStored([name], of: conversationId, at: nextMilliseconds(after: latestMilliseconds))
        let storeRef = StoreBox(self)
        try fileWork("store an attachment of conversation \(conversationId)") {
            try location.withPackage { try Self.writeAttachment(data, named: name, in: $0, filePresenter: storeRef.store?.ownFilePresenter) }
        }
        return name
    }

    /// `storeAttachment` for a caller that awaits the file (the files of the user's message, step 3, commit 3.5): written
    /// on the conversation's queue while the caller awaits, so a file that cannot be stored throws before the record that
    /// names it is written. On the main actor, where the app's stores are used: only the file work leaves it.
    @MainActor
    public func storeAttachmentWaitingForFile(_ data: Data, type: ConversationAttachmentFile.FileType) async throws -> String? {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        guard !data.isEmpty else { return nil }
        let name = ConversationAttachmentFile.fileName(for: data, type: type)
        let location = location
        try DataAreaRegistry.checkWritable(location.url)
        AttachmentCleanup.noteStored([name], of: conversationId, at: nextMilliseconds(after: latestMilliseconds))
        let storeRef = StoreBox(self)
        try await queue.perform {
            try location.withPackage { try Self.writeAttachment(data, named: name, in: $0, filePresenter: storeRef.store?.ownFilePresenter) }
        }
        guard !isClosed else { throw StoreError.closed(conversationId) }
        return name
    }

    /// Stores a file from `sourceURL` into `<package>/files/` on the conversation's serial queue without loading it into
    /// memory. Sanitizes `preferredName` (avoiding `conversation.jsonl` case-insensitively), computes streaming SHA-256
    /// to reuse an existing identical file when present, or auto-numbers `<stem> 2.<ext>`, `<stem> 3.<ext>` on content
    /// collision. Returns the relative filename inside `files/`.
    @MainActor
    public func storeConversationFileWaitingForFile(from sourceURL: URL, preferredName: String) async throws -> String {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        let location = location
        try DataAreaRegistry.checkWritable(location.url)
        let sanitized = ConversationPackage.sanitizedConversationFileName(preferredName)
        let storeRef = StoreBox(self)
        let storedName: String = try await queue.perform {
            let sourceHash = try ConversationAttachmentFile.sha256Hex(fileAt: sourceURL)
            return try location.withPackage { package in
                try Self.writeConversationFile(
                    sanitizedName: sanitized,
                    contentHash: sourceHash,
                    in: package,
                    filePresenter: storeRef.store?.ownFilePresenter,
                    writeTo: { destination in
                        try ConversationPackage.writeFileAtomically(from: sourceURL, to: destination)
                    },
                )
            }
        }
        guard !isClosed else { throw StoreError.closed(conversationId) }
        return storedName
    }

    /// Stores `data` into `<package>/files/` on the conversation's serial queue. Sanitizes `preferredName` (avoiding
    /// `conversation.jsonl` case-insensitively), reuses an existing identical file when present, or auto-numbers
    /// `<stem> 2.<ext>`, `<stem> 3.<ext>` on content collision. Returns the relative filename inside `files/`.
    @MainActor
    public func storeConversationFileWaitingForFile(data: Data, preferredName: String) async throws -> String {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        let location = location
        try DataAreaRegistry.checkWritable(location.url)
        let sanitized = ConversationPackage.sanitizedConversationFileName(preferredName)
        let sourceHash = ConversationAttachmentFile.sha256Hex(data)
        let storeRef = StoreBox(self)
        let storedName: String = try await queue.perform {
            try location.withPackage { package in
                try Self.writeConversationFile(
                    sanitizedName: sanitized,
                    contentHash: sourceHash,
                    in: package,
                    filePresenter: storeRef.store?.ownFilePresenter,
                    writeTo: { destination in
                        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try DataAreaFiles.replaceItem(at: destination, with: data)
                    },
                )
            }
        }
        guard !isClosed else { throw StoreError.closed(conversationId) }
        return storedName
    }

    /// Resolves `<package>/files/<relativePath>` when valid and currently present (downloaded or iCloud placeholder).
    public func conversationFileURLIfPresent(relativePath: String) -> URL? {
        guard let url = ConversationPackage.conversationFileURL(package: packageURL, relativePath: relativePath) else { return nil }
        return DataAreaItems.withoutMaterializing {
            DataAreaItems.status(of: url) != .missing ? url : nil
        }
    }

    private static func writeConversationFile(
        sanitizedName: String,
        contentHash: String,
        in package: URL,
        filePresenter: (any NSFilePresenter)?,
        writeTo: (URL) throws -> Void,
    ) throws -> String {
        let filesDir = ConversationPackage.filesURL(package: package)
        return try DataAreaFiles.writing(filesDir, filePresenter: filePresenter) { actualFilesDir in
            let manager = FileManager.default
            let packageDir = actualFilesDir.deletingLastPathComponent()
            guard manager.fileExists(atPath: packageDir.path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: packageDir.path])
            }
            try manager.createDirectory(at: actualFilesDir, withIntermediateDirectories: true)

            let existingItems = DataAreaItems.withoutMaterializing { DataAreaItems.list(in: actualFilesDir) }
            var byLower: [String: DataAreaItem] = [:]
            for item in existingItems {
                byLower[item.name.lowercased()] = item
            }

            let ns = sanitizedName as NSString
            let ext = ns.pathExtension
            let stem = ns.deletingPathExtension
            let hasExt = !ext.isEmpty && ext.utf8.count <= 20 && !stem.isEmpty

            func candidateName(index: Int) -> String {
                guard index > 1 else { return sanitizedName }
                let suffix = " \(index)"
                let extPart = hasExt ? ".\(ext)" : ""
                let baseStem = hasExt ? stem : sanitizedName
                let budget = max(1, 200 - suffix.utf8.count - extPart.utf8.count)
                var trimmed = ""
                var used = 0
                for ch in baseStem {
                    let count = ch.utf8.count
                    if used + count > budget { break }
                    trimmed.append(ch)
                    used += count
                }
                while let last = trimmed.last, last == "." || last.isWhitespace {
                    trimmed.removeLast()
                }
                if trimmed.isEmpty { trimmed = "attachment" }
                return trimmed + suffix + extPart
            }

            var index = 1
            while true {
                let candidate = candidateName(index: index)
                if candidate.caseInsensitiveCompare(ConversationFileFormat.jsonlFileName) == .orderedSame {
                    index += 1
                    continue
                }
                if let existing = byLower[candidate.lowercased()] {
                    if existing.status == .downloaded, !existing.isDirectory,
                       (try? ConversationAttachmentFile.sha256Hex(fileAt: existing.url)) == contentHash
                    {
                        return existing.name
                    }
                    index += 1
                    continue
                }
                let destination = actualFilesDir.appendingPathComponent(candidate, isDirectory: false)
                try writeTo(destination)
                return candidate
            }
        }
    }

    /// An attachment file, in a coordinated write, unless a file of its name is there (names are content hashes). Never makes
    /// the package: one deleted or moved meanwhile throws.
    static func writeAttachment(_ data: Data, named name: String, in package: URL, filePresenter: (any NSFilePresenter)? = nil) throws {
        try DataAreaFiles.writing(ConversationPackage.attachmentURL(package: package, fileName: name), filePresenter: filePresenter) { actual in
            let manager = FileManager.default
            guard !manager.fileExists(atPath: actual.path) else { return }
            let folder = actual.deletingLastPathComponent().deletingLastPathComponent()
            guard manager.fileExists(atPath: folder.path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: folder.path])
            }
            try manager.createDirectory(at: actual.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DataAreaFiles.replaceItem(at: actual, with: data)
        }
    }

    /// Writes again those of `files`, by name, that a deleted message had, another one still has, and that are gone: the
    /// device that removed them did not know that this one, offline until now, had sent them again.
    public func restoreAttachments(_ files: [String: Data]) {
        let (location, id, marker) = (location, conversationId, ConversationDeletion.markerURL(root: root, conversationId: conversationId))
        let storeRef = StoreBox(self)
        queue.enqueue {
            guard let package = try? location.resolve(), Self.packageStatus(of: package) == .downloaded, ConversationDeletion.marker(at: marker) == nil else { return }
            let gone = files.keys.filter {
                AttachmentCleanup.isContentName($0) && DataAreaItems.status(of: ConversationPackage.attachmentURL(package: package, fileName: $0)) == .missing
            }
            guard !gone.isEmpty else { return }
            do {
                try DataAreaRegistry.checkWritable(package)
                let presenter = storeRef.store?.ownFilePresenter
                let contents = try ConversationFileContents.parse(DataAreaFiles.read(ConversationPackage.jsonlURL(package: package), filePresenter: presenter))
                let used = AttachmentCleanup.used(Set(gone).intersection(AttachmentCleanup.erased(in: contents).keys), in: contents)
                for name in used { if let data = files[name] { try Self.writeAttachment(data, named: name, in: package, filePresenter: presenter) } }
                if !used.isEmpty { SyncLog.info("\(id) attachments restored=\(used.count)") }
            } catch {
                Logger.database.errorFile("[KWWK] cannot store attachments of conversation \(id) again: \(error.logCode)")
            }
        }
    }

    /// The bytes of an attachment file of the package; nil when there is none. Waits for the conversation's queue: off the
    /// main thread only (a request's projection); the main thread reads them with `loadAttachmentData`.
    public func attachmentData(_ fileName: String) -> Data? {
        guard !fileName.isEmpty, !fileName.contains("/") else { return nil }
        let location = location
        let storeRef = StoreBox(self)
        return try? queue.run("read an attachment of conversation \(conversationId)") {
            let url = try ConversationPackage.attachmentURL(package: location.resolve(), fileName: fileName)
            return try DataAreaFiles.readIfPresent(url, filePresenter: storeRef.store?.ownFilePresenter)
        }
    }

    /// The bytes of attachment files of the package (step 3, commit 3.5): read on the conversation's queue, after every
    /// write handed to it before, without the caller waiting; `completion` gets them there, by name (a name with no file
    /// left out).
    public func loadAttachmentData(_ fileNames: Set<String>, completion: @escaping @Sendable ([String: Data]) -> Void) {
        let location = location
        let names = fileNames.filter { !$0.isEmpty && !$0.contains("/") }
        let storeRef = StoreBox(self)
        queue.enqueue {
            guard let package = try? location.resolve() else { return completion([:]) }
            let presenter = storeRef.store?.ownFilePresenter
            var found: [String: Data] = [:]
            for name in names.sorted() {
                if let data = try? DataAreaFiles.readIfPresent(ConversationPackage.attachmentURL(package: package, fileName: name), filePresenter: presenter) { found[name] = data }
            }
            completion(found)
        }
    }

    // MARK: Content Edits

    /// "Edit" without sending again (mapping v2 section 6): a `context_edit` record under the active leaf whose
    /// replacement is the message as the branch shows it (its latest edit applied), with its text (the text blocks that
    /// are not attachments or context, as one block where the first was) and/or its thinking replaced. Its other blocks
    /// (attachments, the context it was sent with, tool calls) stay as they are. The view and the model then see the
    /// edited message on this branch and on branches started below it.
    @discardableResult
    public func editMessage(_ entryId: String, text: String? = nil, thinking: String? = nil) throws -> ConversationEntry {
        guard let entry = tree.entry(id: entryId), !entry.isErased, let shown = tree.shownMessage(of: entryId),
              let role = shown["role"]?.stringValue, role == "user" || role == "assistant"
        else { throw StoreError.notEditable(entryId) }
        let raw: [ConversationJSON] = switch shown["content"] {
        case let .string(value)?: [.object(["type": .string("text"), "text": .string(value)])]
        case let .array(blocks)?: blocks
        default: []
        }
        let hasAttachments = raw.contains { block in
            let type = block["type"]?.stringValue
            if type == "image" { return true }
            return type == "text" && (block["fd"]?["kind"]?.stringValue == "audio" || block["fd"]?["kind"]?.stringValue == "document")
        }
        var blocks: [PIContentBlock] = []
        var placedText = false
        var placedThinking = false
        for block in raw {
            let type = block["type"]?.stringValue
            if let text, type == "text", block["fd"]?["kind"] == nil {
                if !placedText {
                    if !text.isEmpty || role != "assistant" || !hasAttachments {
                        blocks.append(.text(PITextContent(text: text)))
                    }
                }
                placedText = true
            } else if let thinking, type == "thinking" {
                if !placedThinking, !thinking.isEmpty { blocks.append(.thinking(PIThinkingContent(thinking: thinking))) }
                placedThinking = true
            } else {
                blocks.append(.unknown(block))
            }
        }
        if let thinking, !placedThinking, !thinking.isEmpty { blocks.insert(.thinking(PIThinkingContent(thinking: thinking)), at: 0) }
        if let text, !placedText, (!text.isEmpty || role != "assistant" || !hasAttachments) {
            let firstNonText = blocks.firstIndex {
                guard case let .unknown(block) = $0 else { return false }
                let type = block["type"]?.stringValue
                return type == "toolCall" || type == "image" || (type == "text" && (block["fd"]?["kind"]?.stringValue == "audio" || block["fd"]?["kind"]?.stringValue == "document"))
            }
            blocks.insert(.text(PITextContent(text: text)), at: role == "assistant" ? (firstNonText ?? blocks.count) : blocks.count)
        }
        let edit = Record(parentId: tree.activeLeafId, body: .contextEdit(targetId: entryId, replacement: ConversationContextReplacement(content: .blocks(blocks))))
        return try append(edit)
    }

    /// Starts a branch below `parentId` (an entry on the active branch: retry from a message, a message written again
    /// beside another): the latest context edit of each entry at or above it that the active branch makes below it is
    /// written again under it, so the new branch shows and sends those entries as edited. Returns the record the branch
    /// goes on under: the last edit written, or `parentId` when none was needed.
    @discardableResult
    public func carryEdits(toBranchAt parentId: String?) throws -> String? {
        let path = tree.activePath
        let start = parentId.flatMap { id in path.firstIndex { $0.id == id } } ?? -1
        let above = Set(path.prefix(start + 1).map(\.id))
        var latest: [(targetId: String, replacement: ConversationContextReplacement?)] = []
        for entry in path.dropFirst(start + 1) where !entry.isErased {
            guard case let .contextEdit(targetId, replacement) = entry.body, above.contains(targetId) else { continue }
            latest.removeAll { $0.targetId == targetId }
            latest.append((targetId, replacement))
        }
        guard !latest.isEmpty else { return parentId }
        var records: [Record] = []
        var parent = parentId
        for edit in latest {
            let record = Record(parentId: parent, body: .contextEdit(targetId: edit.targetId, replacement: edit.replacement))
            records.append(record)
            parent = record.id
        }
        // Not kept on the active branch yet: the turn that follows makes the branch.
        try append(records, keepingLastLineOnActiveBranch: false)
        return parent
    }

    // MARK: The Package

    /// Writes a copy of the conversation as the package of another one (Duplicate): the same lines under a header with
    /// the copy's id and creation time, and the attachment files they name. Returns the copy's package. Waits for the
    /// conversation's queue: off the main thread only; the app's Duplicate uses `duplicate(conversationId:…)`.
    @discardableResult
    public func duplicate(as copyId: String, creation: Date, root: URL) throws -> URL {
        let id = copyId.lowercased()
        let package = Self.packageURL(conversationId: id, creation: creation, root: root)
        guard Self.packageStatus(of: package) == .missing else {
            let existing = try? DataAreaFiles.read(ConversationPackage.jsonlURL(package: package))
            throw StoreError.sessionMismatch(existing: ConversationFileContents.parse(existing ?? Data()).header?.id, expected: id)
        }
        let data = Self.copiedContents(contents, as: id, creation: creation).serialized()
        let location = location
        try queue.run("copy the file of conversation \(conversationId)") {
            let source = try location.resolve()
            let missingFiles = try ConversationPackage.undownloadedFiles(in: source)
            if let first = missingFiles.first {
                for missing in missingFiles {
                    try? DataAreaRegistry.area(containing: missing)?.startDownloading(missing)
                }
                throw DataAreaError.notDownloaded(path: first.path)
            }
            try Self.copyPackage(source, to: package, jsonl: data)
        }
        return package
    }

    /// Duplicate without the caller waiting (step 3, commit 3.5; the conversation list's Duplicate): on the copy's queue,
    /// which first waits for the original's (`run`, off the main thread), so the copy is of the file with every write
    /// handed over before, and a session of the copy opened next opens the copy. The original's package is read there:
    /// the same lines under a header with the copy's id and creation time, and the attachment files they name
    /// (`duplicate(as:creation:root:)`). Then `wanted` (what the copy says about itself, its title "… Copy") is written
    /// to it as records, where its lines say otherwise. `completion` runs on the copy's queue with the copy's package, nil
    /// when the original has no package, or the error. `root` is resolved there too: while the data area is being opened
    /// the copy's queue waits for its folder, not the main thread.
    public static func duplicate(
        conversationId: String, creation: Date, packagePath: String? = nil, root: @autoclosure @escaping @Sendable () throws -> URL, as copyId: String, copyCreation: Date,
        wanted: ConversationInfo? = nil, iconPicture: Data? = nil, completion: @escaping @Sendable (Result<URL?, Error>) -> Void,
    ) {
        let id = conversationId.lowercased()
        let copy = copyId.lowercased()
        DataAreaQueue.conversation(copy).enqueue {
            completion(Result {
                let root = try root()
                let package = packageURL(conversationId: copy, creation: copyCreation, root: root)
                var made = MadeFolders(root: root)
                do {
                    let read: ConversationFileContents? = try DataAreaQueue.conversation(id).run("copy the file of conversation \(id)") {
                        let source = locatePackage(conversationId: id, creation: creation, indexedPath: packagePath, root: root)
                        switch packageStatus(of: source) {
                        case .missing:
                            return nil
                        case .notDownloaded:
                            try? DataAreaRegistry.area(containing: source)?.startDownloading(source)
                            throw DataAreaError.notDownloaded(path: relativePath(ofPackage: source, root: root) ?? source.lastPathComponent)
                        case .downloaded:
                            break
                        }
                        let missingFiles = try ConversationPackage.undownloadedFiles(in: source)
                        if let first = missingFiles.first {
                            for missing in missingFiles {
                                try? DataAreaRegistry.area(containing: missing)?.startDownloading(missing)
                            }
                            throw DataAreaError.notDownloaded(path: relativePath(ofPackage: source, root: root) ?? first.lastPathComponent)
                        }
                        guard packageStatus(of: package) == .missing else {
                            let existing = try? DataAreaFiles.read(ConversationPackage.jsonlURL(package: package))
                            throw StoreError.sessionMismatch(existing: ConversationFileContents.parse(existing ?? Data()).header?.id, expected: copy)
                        }
                        let contents = try ConversationFileContents.parse(DataAreaFiles.read(ConversationPackage.jsonlURL(package: source)))
                        if let header = contents.header?.id, header.lowercased() != id {
                            throw StoreError.sessionMismatch(existing: header, expected: id)
                        }
                        made.making(package)
                        try copyPackage(source, to: package, jsonl: copiedContents(contents, as: copy, creation: copyCreation).serialized())
                        return contents
                    }
                    guard let read else { return nil }
                    if let wanted {
                        let change = ConversationInfo(contents: read).changes(to: wanted)
                        if !change.isEmpty {
                            let store = try openOnQueue(
                                id: copy, conversationId: copy, creation: copyCreation, root: root,
                                packageOverride: package, storage: nil, localModels: [:], createIfMissing: false, now: { Date() },
                            )
                            // Not the time of now: the copy may have been renamed while it was made.
                            let copiedAt = max(ConversationTimestamp.milliseconds(of: copyCreation), (read.lines.compactMap(\.timestampMilliseconds).max() ?? .min) + 1)
                            try store.describe([(change, copiedAt)], iconPicture: iconPicture)
                        }
                    }
                    return package
                } catch {
                    made.remove()
                    throw error
                }
            })
        }
    }

    /// The lines of `contents` under a header with `copyId` and the creation time (Duplicate).
    static func copiedContents(_ contents: ConversationFileContents, as copyId: String, creation: Date) -> ConversationFileContents {
        var header: [String: ConversationJSON] = contents.header?.json.objectValue ?? (try? ConversationJSONCoding.encode(PISessionHeader(id: copyId, timestamp: "")))?.objectValue ?? [:]
        header["id"] = .string(copyId)
        header["timestamp"] = .string(ConversationTimestamp.string(milliseconds: ConversationTimestamp.milliseconds(of: creation)))
        var copy = contents
        copy.header = ConversationLine(json: .object(header))
        return copy
    }

    private static func wholeLines(of jsonl: Data) throws -> Data {
        let contents = ConversationFileContents.parse(jsonl)
        guard contents.header != nil else { throw FilesChangeError.invalidDocument("conversation.jsonl has no header") }
        return contents.skippedLineNumbers.isEmpty ? jsonl : contents.serialized()
    }

    /// The package `source` copied to `package` with `jsonl` as its file (nil: its own, without lines a crash left torn, which
    /// nobody could open it with), in one coordinated access (the
    /// package read, the copy written), without the files of deleted messages. A copy that fails leaves nothing behind (review item 7 of
    /// commit 7): the folder is removed when this made it.
    static func copyPackage(_ source: URL, to package: URL, jsonl: Data? = nil) throws {
        try DataAreaFiles.reading(source, writing: package) { source, package in
            let manager = FileManager.default
            let existed = manager.fileExists(atPath: package.path)
            do {
                let own = ConversationPackage.jsonlURL(package: source)
                let data = try jsonl ?? wholeLines(of: Data(contentsOf: own))
                try manager.createDirectory(at: package, withIntermediateDirectories: true)
                let folder = source.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
                if manager.fileExists(atPath: folder.path) {
                    let copy = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
                    try manager.createDirectory(at: copy, withIntermediateDirectories: false)
                    let files = try manager.contentsOfDirectory(atPath: folder.path)
                    var unused = AttachmentCleanup.unused(files.map { DataAreaItems.placeholderTarget($0) ?? $0 }, in: .parse(data))
                    let whole = ConversationFileContents.parse((try? Data(contentsOf: own)) ?? Data())
                    if !whole.skippedLineNumbers.isEmpty {
                        // A line that cannot be read may name any of them: only those of deleted messages stay behind.
                        unused.formIntersection(AttachmentCleanup.erased(in: whole).keys)
                    }
                    for file in files where !unused.contains(DataAreaItems.placeholderTarget(file) ?? file) {
                        try manager.copyItem(at: folder.appendingPathComponent(file), to: copy.appendingPathComponent(file))
                    }
                }
                try ConversationPackage.copyFilesDirectory(from: source, to: package)
                try DataAreaFiles.replaceItem(at: ConversationPackage.jsonlURL(package: package), with: data)
            } catch {
                if !existed { try? manager.removeItem(at: package) }
                throw error
            }
        }
    }

    /// Every package under `root` (`yyyy-MM/yyyy-MM-dd/<name>.fdconv`) that is downloaded (`packageItems` lists those
    /// that are not too).
    public static func packages(root: URL) -> [URL] {
        packageItems(root: root).filter { $0.status == .downloaded }.map(\.url)
    }

    /// The package already holding conversation `conversationId` under `root`, whatever its path: its name can come from
    /// another creation time, or from the user, who renamed it. A downloaded package counts only when its header names the
    /// conversation; one that is not downloaded yet only when its name ends in the id's first 8 characters and no other such
    /// package waits, since its header cannot be read. Nil when there is none. Lists the folders of `root`, and reads the
    /// headers of the packages with that ending and of those not named as the app names them: for callers off the main
    /// thread, when the expected path is missing.
    public static func existingPackage(conversationId: String, root: URL) -> URL? {
        PackageListing(root: root).package(of: conversationId)
    }

    /// Those of `ids` without a package under `root`. One the app named counts by its name, downloaded or not. Nil when that
    /// cannot be told: a folder cannot be looked into, or a package that is not downloaded has a name the user gave it, and
    /// `idOfRenamed` does not know whose it is. For callers off the main thread.
    public static func idsWithoutPackage(
        _ ids: Set<String>, root: URL, idOfRenamed: (URL) -> String? = { _ in nil },
    ) -> Set<String>? {
        func folders(in parents: [URL]) -> [URL]? {
            guard let items = try? parents.flatMap(DataAreaItems.contents(of:)), items.allSatisfy({ $0.status == .downloaded }) else { return nil }
            return items.filter(\.isDirectory).map(\.url)
        }
        guard !ids.isEmpty else { return [] }
        // Deleted with everything in it, unless its container is not there either.
        let container = root.deletingLastPathComponent().deletingLastPathComponent()
        if DataAreaItems.status(of: root) == .missing, (try? ConversationListingCheck.isPresent(root)) == false,
           (try? ConversationListingCheck.isPresent(container)) == true
        {
            return ids
        }
        guard let days = folders(in: [root]).flatMap(folders(in:)), let items = try? days.flatMap(DataAreaItems.contents(of:)) else { return nil }
        var shortIds: Set<String> = []
        var renamedIds: Set<String> = []
        for item in items where item.url.pathExtension == ConversationFileFormat.packageExtension {
            let name = item.url.deletingPathExtension().lastPathComponent
            if ConversationPackage.isAppGivenName(name) {
                shortIds.insert(String(name.suffix(8)))
            } else {
                guard let id = item.status == .downloaded ? conversationId(ofPackage: item.url) : idOfRenamed(item.url) else { return nil }
                renamedIds.insert(id)
            }
        }
        return ids.filter { !renamedIds.contains($0) && !shortIds.contains(ConversationPackage.shortId($0)) }
    }

    /// The packages of a folder of conversations, listed once and asked for many conversations (`existingPackage` for one,
    /// a migration run for all of its own). Listed when first asked.
    public final class PackageListing: @unchecked Sendable {
        private let lock = NSLock()
        private let root: URL
        /// By the 8 characters a name the app gives ends in, and those the user named.
        private var listed: (byShortId: [String: [URL]], renamed: [URL])?
        /// The ids of the packages the user named, read when one is first needed.
        private var renamedIds: [String: URL]?

        public init(root: URL) { self.root = root }

        public func package(of conversationId: String) -> URL? {
            let lower = conversationId.lowercased()
            return lock.withLock {
                let listed = listing()
                var notDownloaded: [URL] = []
                for package in listed.byShortId[ConversationPackage.shortId(lower)] ?? [] {
                    switch packageStatus(of: package) {
                    case .notDownloaded: notDownloaded.append(package)
                    case .downloaded: if FDConvStore.conversationId(ofPackage: package) == lower { return package }
                    case .missing: break
                    }
                }
                if let renamed = idsOfRenamed(listed.renamed)[lower], packageStatus(of: renamed) != .missing { return renamed }
                return notDownloaded.count == 1 ? notDownloaded[0] : nil
            }
        }

        /// Whether the conversation has a package under a name the app gave it that begins as it should. Read without
        /// coordination, which would be most of the time for thousands of them: one that seems damaged is looked at again.
        func hasReadablePackage(of conversationId: String) -> Bool {
            let lower = conversationId.lowercased()
            return lock.withLock {
                (listing().byShortId[ConversationPackage.shortId(lower)] ?? []).contains { package in
                    guard packageStatus(of: package) == .downloaded else { return false }
                    return (try? headerId(ofFile: ConversationPackage.jsonlURL(package: package))) == lower
                }
            }
        }

        /// A package that is this conversation's by its name and cannot be read (`isDamaged`).
        func damagedPackage(of conversationId: String) -> URL? {
            lock.withLock { listing().byShortId[ConversationPackage.shortId(conversationId.lowercased())]?.first(where: isDamaged) }
        }

        /// Packages with a name the user gave that cannot be read (`isDamaged`): nothing in them says whose they are.
        func damagedRenamed() -> [URL] { lock.withLock { listing().renamed.filter(isDamaged) } }

        /// Packages that are not downloaded and may be this conversation's: only their contents say whose they are.
        func notDownloadedCandidates(for conversationId: String) -> [URL] {
            lock.withLock {
                let listed = listing()
                return ((listed.byShortId[ConversationPackage.shortId(conversationId.lowercased())] ?? []) + listed.renamed)
                    .filter { packageStatus(of: $0) == .notDownloaded }
            }
        }

        private func listing() -> (byShortId: [String: [URL]], renamed: [URL]) {
            if let listed { return listed }
            var byShortId: [String: [URL]] = [:]
            var renamed: [URL] = []
            for package in packageURLs(root: root) {
                let name = package.deletingPathExtension().lastPathComponent
                if let short = name.split(separator: "-").last { byShortId[String(short), default: []].append(package) }
                if !ConversationPackage.isAppGivenName(name) { renamed.append(package) }
            }
            listed = (byShortId, renamed)
            return (byShortId, renamed)
        }

        private func idsOfRenamed(_ packages: [URL]) -> [String: URL] {
            if let renamedIds { return renamedIds }
            var ids: [String: URL] = [:]
            for package in packages where packageStatus(of: package) == .downloaded {
                if let id = FDConvStore.conversationId(ofPackage: package), ids[id] == nil { ids[id] = package }
            }
            renamedIds = ids
            return ids
        }
    }

    /// Whether a package is downloaded and does not say whose it is: it has no jsonl, or one that does not begin with a header.
    static func isDamaged(_ package: URL) -> Bool {
        guard DataAreaItems.status(of: package) == .downloaded, packageStatus(of: package) != .notDownloaded else { return false }
        return conversationId(ofPackage: package) == nil
    }

    /// Where the package of a conversation is: where the index says (`indexedPath`), else where its creation time puts it,
    /// else wherever its id is found (`existingPackage`). A package there that names another conversation is passed over.
    /// When there is none, the path it would have. Reads headers: for callers off the main thread.
    public static func locatePackage(conversationId: String, creation: Date, indexedPath: String?, root: URL) -> URL {
        packageAtItsPlaces(conversationId: conversationId, creation: creation, indexedPath: indexedPath, root: root)
            ?? existingPackage(conversationId: conversationId, root: root)
            ?? indexedPath.flatMap { $0.isEmpty ? nil : root.appendingPathComponent($0, isDirectory: true) }
            ?? packageURL(conversationId: conversationId.lowercased(), creation: creation, root: root)
    }

    /// `locatePackage` without the search through the whole folder: nil when neither place has it.
    public static func packageAtItsPlaces(conversationId: String, creation: Date, indexedPath: String?, root: URL) -> URL? {
        let id = conversationId.lowercased()
        let computed = packageURL(conversationId: id, creation: creation, root: root)
        let indexed = indexedPath.flatMap { $0.isEmpty ? nil : root.appendingPathComponent($0, isDirectory: true) }
        var candidates: [URL] = []
        if let indexed { candidates.append(indexed) }
        if computed.standardizedFileURL != indexed?.standardizedFileURL { candidates.append(computed) }
        for package in candidates {
            switch packageStatus(of: package) {
            case .missing: continue
            case .notDownloaded: return package
            case .downloaded:
                if self.conversationId(ofPackage: package).map({ $0 == id }) ?? true { return package }
            }
        }
        return nil
    }

    /// The places of the packages under `root`, by their folders' listings alone.
    private static func packageURLs(root: URL) -> [URL] {
        func folders(_ url: URL) -> [URL] { DataAreaItems.list(in: url).filter { $0.isDirectory && $0.status == .downloaded }.map(\.url) }
        return folders(root).flatMap(folders).flatMap(DataAreaItems.list(in:)).map(\.url)
            .filter { $0.pathExtension == ConversationFileFormat.packageExtension }
            .sorted { $0.path < $1.path }
    }

    /// Every package under `root`, downloaded or not, listed by their resource values (`DataAreaItems.list(in:)`): a
    /// placeholder is a package not downloaded, never a stray file, and so is a package whose jsonl is not downloaded.
    public static func packageItems(root: URL) -> [DataAreaItem] {
        func folders(_ url: URL) -> [URL] { DataAreaItems.list(in: url).filter { $0.isDirectory && $0.status == .downloaded }.map(\.url) }
        return folders(root).flatMap(folders).flatMap(DataAreaItems.list(in:))
            .filter { $0.url.pathExtension == ConversationFileFormat.packageExtension }
            .map { item in
                guard item.status == .downloaded, DataAreaItems.status(of: ConversationPackage.jsonlURL(package: item.url)) == .notDownloaded else { return item }
                return DataAreaItem(url: item.url, isDirectory: item.isDirectory, status: .notDownloaded, isPlaceholder: false)
            }
            .sorted { $0.url.path < $1.url.path }
    }

    /// The conversation id a package's header names (lowercased), read from its first line (coordinated); nil when there
    /// is none.
    public static func conversationId(ofPackage package: URL) -> String? {
        try? DataAreaFiles.reading(ConversationPackage.jsonlURL(package: package), headerId(ofFile:))
    }

    private static func headerId(ofFile url: URL) throws -> String? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var head = Data()
        while head.count < 1 << 20, let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty {
            head.append(chunk)
            if chunk.contains(UInt8(ascii: "\n")) { break }
        }
        let firstLine = head.split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false).first.map { Data($0) } ?? Data()
        return ConversationFileContents.parse(firstLine + Data("\n".utf8)).header?.id?.lowercased()
    }

    /// Nothing more is written (the conversation is being deleted): every write throws `StoreError.closed`.
    public func close() { runtimeState.withLock { $0.isClosed = true } }

    // MARK: Deleting Conversations

    /// A conversation being deleted, as the list of deletions in progress keeps it (`pendingDeletions`): its id and its
    /// package, under the root, and whether its row is known to be deleted.
    public struct PendingDeletion: Codable, Hashable, Sendable {
        /// Lowercased, as the package's header holds it.
        public var conversationId: String
        /// The package's path under the root (`yyyy-MM/yyyy-MM-dd/<name>.fdconv`).
        public var package: String
        /// The row was marked deleted, or the database removed it, before the entry was written (review of commit 9,
        /// L-b): a delete here once the mark went through, and a conversation the database removes for good (a delete
        /// from another device, rows purged; M-1). A delete here lists the conversation before it marks the row, without
        /// this; such an entry alone never has the package removed (the delete may have stopped before the mark), only
        /// with the row marked deleted. In the file only when true, so a list without it reads as before.
        ///
        /// In a data area (step 3) the conversation's deletion marker decides (`ConversationDeletion`): a delete there
        /// lists its conversation as marked, since nothing can stop it once it is listed (no row is marked), and the launch
        /// finishes it (`ConversationDeletion.cleanUp`).
        public var marked: Bool
        /// Original deletion timestamp in milliseconds (UTC), kept so a pending deletion finished later (for example,
        /// after a not-downloaded placeholder package arrives) writes its marker with the original deletion time.
        public var deletedAt: Int64?

        /// True when this entry tracks a not-downloaded placeholder package whose real UUID is not known yet.
        public var isPlaceholder: Bool {
            conversationId.hasPrefix(ConversationIndex.placeholderIdPrefix) || conversationId.isEmpty
        }

        /// Creates a marked pending-deletion entry for an undownloaded `.icloud` conversation package whose real UUID
        /// will be read and marked once the package downloads.
        public static func placeholder(package: String, deletedAt: Int64) -> PendingDeletion {
            PendingDeletion(
                conversationId: ConversationIndex.placeholderId(forPackagePath: package),
                package: package,
                marked: true,
                deletedAt: deletedAt,
            )
        }

        public init(conversationId: String, package: String, marked: Bool = false, deletedAt: Int64? = nil) {
            self.conversationId = conversationId.lowercased()
            self.package = package
            self.marked = marked
            self.deletedAt = deletedAt
        }

        private enum CodingKeys: String, CodingKey {
            case conversationId, package, marked, deletedAt
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            conversationId = try container.decode(String.self, forKey: .conversationId)
            package = try container.decode(String.self, forKey: .package)
            marked = try container.decodeIfPresent(Bool.self, forKey: .marked) ?? false
            deletedAt = try container.decodeIfPresent(Int64.self, forKey: .deletedAt)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(conversationId, forKey: .conversationId)
            try container.encode(package, forKey: .package)
            if marked { try container.encode(true, forKey: .marked) }
            if let deletedAt { try container.encode(deletedAt, forKey: .deletedAt) }
        }
    }

    /// The list of the conversations being deleted, in a file of its own (review of commit 8, H2): a conversation goes on
    /// it before its row is marked deleted and its package removed, and comes off once the package is gone; the database
    /// lists the conversations whose rows it removes for good (`Storage.listFilesOfDeletedConversations`, review of commit
    /// 9, M-1). A package is removed at launch only when its conversation was deleted on purpose
    /// (`FDConvSession.removeDeletedPackages`): this list says so even after the database lost the row
    /// (`clearDeletedRecords` purges removed rows, a sign-out or an account switch empties the synced tables, a delete
    /// from another device removes the row), where "no row" alone says nothing. Local, like the reply draft: in
    /// `Local/`, never in the data area (step 3), and so are the lists moved aside as damaged.
    public static let pendingDeletionsFileName = "pending-deletions.json"

    /// The list of the conversations being deleted under `root`: `<local state>/pending-deletions.json`
    /// (`localStateFolder(forRoot:)`).
    public static func pendingDeletionsURL(root: URL) -> URL {
        localStateFolder(forRoot: root).appendingPathComponent(pendingDeletionsFileName, isDirectory: false)
    }

    /// Where the local state of the conversations under `root` is kept (the reply drafts, the list of deletions): the
    /// app's `Application Support/FlowDown/Local/` for the folders of conversations it registers (`DataAreaSetup`), and
    /// for any other folder (a test's) `<root>.local` beside it. Never inside `root`, nor inside a data area.
    public static func localStateFolder(forRoot root: URL) -> URL {
        if let folder = DataAreaRegistry.localFolder(forConversationsRoot: root) { return folder }
        let root = root.standardizedFileURL
        return root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + ".local", isDirectory: true)
    }

    /// One change of the list at a time in this process (a delete on the main thread, the launch clean-up on a queue, the
    /// database removing rows).
    private static let pendingDeletionsLock = NSLock()

    /// The list in `file`; empty when there is none or it cannot be read now. A list that cannot be decoded is moved
    /// aside first (`readPendingDeletions`).
    public static func pendingDeletions(in file: URL) -> [PendingDeletion] {
        pendingDeletionsLock.withLock {
            do { return try readPendingDeletions(file) } catch {
                Logger.database.errorFile("[KWWK] cannot read the list of conversation files being deleted: \(error.logCode)")
                return []
            }
        }
    }

    /// Adds a conversation to the list (written whole, atomically), in place of the entries it had.
    public static func addPendingDeletion(_ deletion: PendingDeletion, in file: URL) throws {
        try addPendingDeletions([deletion], in: file)
    }

    /// Runs right before `addPendingDeletions` writes the local pending-deletions file (step 3, commit 3.5): tests slow
    /// this remaining main-thread write with it to verify the slow-wait log.
    public static var beforePendingDeletionWrite: (@Sendable () -> Void)? {
        get { beforePendingDeletionWriteLock.withLock { $0 } }
        set { beforePendingDeletionWriteLock.withLock { $0 = newValue } }
    }

    private static let beforePendingDeletionWriteLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    /// Adds conversations to the list in one write, in place of the entries they had. A conversation can come with more
    /// than one package (`Storage.filesOfDeletedConversations`): each is an entry of its own.
    public static func addPendingDeletions(_ deletions: [PendingDeletion], in file: URL) throws {
        guard !deletions.isEmpty else { return }
        beforePendingDeletionWrite?()
        try pendingDeletionsLock.withLock {
            var list = try readPendingDeletions(file)
            let ids = Set(deletions.map(\.conversationId))
            list.removeAll { ids.contains($0.conversationId) }
            for deletion in deletions where !list.contains(deletion) {
                list.append(deletion)
            }
            try writePendingDeletions(list, to: file)
        }
    }

    /// Takes a conversation off the list; the file goes once the list is empty.
    public static func removePendingDeletion(conversationId: String, in file: URL) throws {
        try removePendingDeletions(in: file) { $0.conversationId == conversationId.lowercased() }
    }

    /// The same, but a delete made after `deletedAt` stays on the list.
    static func removePendingDeletion(conversationId: String, notAfter deletedAt: Int64, in file: URL) throws {
        try removePendingDeletions(in: file) { $0.conversationId == conversationId.lowercased() && ($0.deletedAt ?? .min) <= deletedAt }
    }

    /// Takes an entry off the list if the list still holds it as it is (the launch clean-up: a delete may have listed the
    /// conversation again meanwhile).
    public static func removePendingDeletion(_ deletion: PendingDeletion, in file: URL) throws {
        try removePendingDeletions(in: file) { $0 == deletion }
    }

    private static func removePendingDeletions(in file: URL, where matches: (PendingDeletion) -> Bool) throws {
        try pendingDeletionsLock.withLock {
            let list = try readPendingDeletions(file)
            let kept = list.filter { !matches($0) }
            guard kept.count != list.count else { return }
            try writePendingDeletions(kept, to: file)
        }
    }

    /// The list in `file`, empty when there is none. A file that cannot be read now (locked before the first unlock, an
    /// I/O error) throws, so nothing is written over it. One that reads but does not decode is moved aside as
    /// `<name>.corrupt-<milliseconds>-<random>` (review of commit 9, L-b), with an error logged, and the list starts
    /// again empty: its entries are no longer acted on, but they are kept, not written over by the next change. When it
    /// cannot be moved aside, this throws.
    private static func readPendingDeletions(_ file: URL) throws -> [PendingDeletion] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        do { return try JSONDecoder().decode([PendingDeletion].self, from: data) } catch {
            let aside = LocalStateFiles.asideURL(for: file)
            try manager.moveItem(at: file, to: aside)
            Logger.database.errorFile("[KWWK] the list of conversation files being deleted cannot be decoded (\(error.logCode)), moved aside as \(aside.lastPathComponent)")
            return []
        }
    }

    private static func writePendingDeletions(_ list: [PendingDeletion], to file: URL) throws {
        let manager = FileManager.default
        guard !list.isEmpty else {
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
            return
        }
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(list).write(to: file, options: .atomic)
    }

    /// The package's path under `root`, as the list keeps it; nil when it is not under `root`.
    public static func relativePath(ofPackage package: URL, root: URL) -> String? {
        let top = root.standardizedFileURL.path + "/"
        let path = package.standardizedFileURL.path
        return path.hasPrefix(top) ? String(path.dropFirst(top.count)) : nil
    }

    /// Closes the store and removes its package (after every write handed to its queue before; from the main thread
    /// without waiting, `handsFileWorkOver`). The app's delete of a conversation in a data area writes its deletion marker
    /// first (`ConversationDeletion.delete`, step 3).
    public func deletePackage() throws {
        close()
        let location = location
        let storeRef = StoreBox(self)
        try fileWork("remove the file of conversation \(conversationId)") {
            guard let package = try? location.resolve() else { return }
            try DataAreaFiles.remove(package, filePresenter: storeRef.store?.ownFilePresenter)
        }
    }

    // MARK: Internals

    static func select(under leafId: String) -> Record {
        Record(parentId: leafId, body: .custom(customType: ConversationFileFormat.CustomType.select, data: nil))
    }

    static func isSelect(_ entry: ConversationEntry) -> Bool {
        if case let .custom(customType, _) = entry.body { return customType == ConversationFileFormat.CustomType.select }
        return false
    }

    static func isContextEdit(_ entry: ConversationEntry) -> Bool {
        if case .contextEdit = entry.body { return true }
        return false
    }

    /// A hint (`flowdown.hint`): a note today's path shows as a hint row (a stop, a limit reached, a model that cannot
    /// run).
    static func isHint(_ entry: ConversationEntry) -> Bool {
        if case let .custom(customType, _) = entry.body { return customType == ConversationFileFormat.CustomType.hint }
        return false
    }

    /// A FlowDown compaction marker (`flowdown.compaction`): unlike native pi `compaction`, it can be erased cleanly on
    /// an orphaned retry branch.
    static func isFlowDownCompaction(_ entry: ConversationEntry) -> Bool {
        entry.isFlowDownCompaction
    }

    /// A system record a turn wrote for itself (mapping v6): no text, only the sections or the tools that changed before
    /// its request (`sections`, `toolsAdded`, `toolsRemoved`). A system record with text is a system prompt (the
    /// conversation's base prompt, or one converted from the database), and one with neither is not a turn's either.
    public static func isTurnSystemRecord(_ entry: ConversationEntry) -> Bool {
        guard case let .message(.system(system)) = entry.body else { return false }
        let hasText = system.content.blocks.contains { block in
            if case let .text(text) = block { return !text.text.isEmpty }
            return true
        }
        guard !hasText else { return false }
        return !(system.sections ?? [:]).isEmpty || !(system.toolsAdded ?? []).isEmpty || !(system.toolsRemoved ?? []).isEmpty
    }

    /// Side entries about the whole conversation: its title and `flowdown.meta`.
    static func describesConversation(_ entry: ConversationEntry) -> Bool {
        switch entry.body {
        case .sessionInfo: true
        case let .custom(customType, _): customType == ConversationFileFormat.CustomType.meta
        default: false
        }
    }

    /// The entry and every entry below it, the entry first.
    func subtree(of id: String) -> [ConversationEntry] {
        guard let root = tree.entry(id: id) else { return [] }
        var result: [ConversationEntry] = []
        var seen: Set<String> = []
        var stack = [root]
        while let entry = stack.popLast() {
            guard seen.insert(entry.id).inserted else { continue }
            result.append(entry)
            stack.append(contentsOf: tree.children(of: entry.id).reversed())
        }
        return result
    }

    /// `max(now, latest in the file + 1 ms, parent + 1 ms)`.
    func nextTimestamp(parentId: String?) -> String {
        nextTimestamp(parentId: parentId, after: latestMilliseconds)
    }

    /// `nextTimestamp(parentId:)` with `latest` as the latest time in the file.
    func nextTimestamp(parentId: String?, after latest: Int64?) -> String {
        var ms = nextMilliseconds(after: latest)
        if let parentId, let parentMs = tree.line(id: parentId)?.timestampMilliseconds { ms = max(ms, parentMs + 1) }
        return ConversationTimestamp.string(milliseconds: ms)
    }

    private func nextMilliseconds(after latest: Int64?) -> Int64 {
        max(ConversationTimestamp.milliseconds(of: now()), latest.map { $0 + 1 } ?? .min)
    }

    private func timestamp(of record: Record) -> String {
        record.milliseconds.map(ConversationTimestamp.string(milliseconds:)) ?? nextTimestamp(parentId: record.parentId)
    }

    // MARK: Where The File Work Runs

    /// Whether a write hands its file work to the conversation's queue and goes on (step 3, commit 3.5; Ato 5711 item
    /// 1): from the main thread, which never waits for a file. Memory changes at once; the queue runs the file work after
    /// every write handed to it before. On the queue already (a store opened there), and off the main thread, the file is
    /// written before memory, as before, and a failure throws.
    var handsFileWorkOver: Bool { Thread.isMainThread && !queue.isCurrent }

    /// Rewrites of the whole file (erases) handed to the queue from the main thread and not done yet: a file read before
    /// one of them is done does not say what another device changed (`isChanged(by:)`).
    public var rewritesInFlight: Int { runtimeState.withLock { $0.rewritesInFlight } }

    /// Runs a write's file work: at once on the conversation's queue, handed to it from the main thread
    /// (`handsFileWorkOver`; a failure is logged), and on it, waiting, from any other thread.
    private func fileWork(_ operation: String, _ work: @escaping @Sendable () throws -> Void) throws {
        if queue.isCurrent { return try work() }
        guard Thread.isMainThread else { return try queue.run(operation, work) }
        queue.enqueue {
            do { try work() } catch {
                Logger.database.errorFile("[KWWK] cannot \(operation): \(error.logCode)")
            }
        }
    }

    /// Appends each record to the file, then to memory, and rebuilds the tree once. A parent written earlier in the
    /// same call is older than the latest time, so the time rule holds without the tree. From the main thread the records
    /// go into memory and the file is written on the queue (`handsFileWorkOver`, `appendWithoutWaiting`).
    @discardableResult
    private func write(_ records: [Record]) throws -> [ConversationEntry] {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        if handsFileWorkOver { return try appendWithoutWaiting(records) }
        var written: [ConversationEntry] = []
        var writtenIds: Set<String> = []
        defer { if !written.isEmpty { rebuildTree() } }
        for record in records {
            if let parent = record.parentId, tree.entry(id: parent) == nil, !writtenIds.contains(parent) {
                throw StoreError.unknownEntry(parent)
            }
            let entry = ConversationEntry(id: record.id, parentId: record.parentId, timestamp: timestamp(of: record), fd: record.fd, body: record.body)
            let line = try ConversationLine(encoding: entry)
            let location = location
            let storeRef = StoreBox(self)
            let unwritten = unwritten
            try queue.run("append to the file of conversation \(conversationId)") {
                defer { storeRef.store?.tellUnwrittenChange() }
                try location.withPackage {
                    let presenter = storeRef.store?.ownFilePresenter
                    try unwritten.write(to: ConversationPackage.jsonlURL(package: $0), filePresenter: presenter)
                    try DataAreaFiles.append(entry, to: ConversationPackage.jsonlURL(package: $0), filePresenter: presenter)
                }
            }
            remember(line)
            written.append(entry)
            writtenIds.insert(entry.id)
        }
        return written
    }

    /// A line just appended to the file, into memory (the tree is rebuilt by the caller).
    private func remember(_ line: ConversationLine) {
        contents.lines.append(line)
        if let decoded = try? line.entry() {
            treeLines.append(line)
            treeEntries.append(decoded)
        }
        if let ms = line.timestampMilliseconds { latestMilliseconds = max(latestMilliseconds ?? ms, ms) }
    }

    /// `write` for records the caller does not wait for (step 3, commit 3: the conversation's info, changed from the
    /// main thread, which must not wait for the file, Ato 5711): into memory at once, as `write` puts them, and into the
    /// file on the conversation's queue, after `prepare` (an icon's picture into the package). The queue is serial, so
    /// the lines reach the file in this order, after every write asked for before and before every write asked for
    /// later. On the queue already (a store opened there), the file is written before this returns, and a failure
    /// throws. Otherwise a failure is logged: the records then stay in memory, and are written before the next ones
    /// (`UnwrittenRecords`), except the conversation's info, which goes back to what the file says. A read-only data area
    /// throws before anything changes.
    @discardableResult
    func appendWithoutWaiting(_ records: [Record], prepare: (@Sendable (URL) throws -> Void)? = nil) throws -> [ConversationEntry] {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        let location = location
        try DataAreaRegistry.checkWritable(location.url)
        var written: [ConversationEntry] = []
        var lines: [ConversationLine] = []
        var writtenIds: Set<String> = []
        for record in records {
            if let parent = record.parentId, tree.entry(id: parent) == nil, !writtenIds.contains(parent) {
                throw StoreError.unknownEntry(parent)
            }
            let entry = ConversationEntry(id: record.id, parentId: record.parentId, timestamp: timestamp(of: record), fd: record.fd, body: record.body)
            lines.append(try ConversationLine(encoding: entry))
            written.append(entry)
            writtenIds.insert(entry.id)
            if let ms = lines.last?.timestampMilliseconds { latestMilliseconds = max(latestMilliseconds ?? ms, ms) }
        }
        guard !written.isEmpty else { return [] }
        let entries = written
        let entryLines = lines
        let id = conversationId
        let unwritten = unwritten
        if queue.isCurrent {
            defer { tellUnwrittenChange() }
            let presenter = ownFilePresenter
            var prepared = false
            var appended = 0
            try location.withPackage { package in
                if !prepared {
                    try prepare?(package)
                    prepared = true
                }
                try unwritten.write(to: ConversationPackage.jsonlURL(package: package), filePresenter: presenter)
                while appended < entries.count {
                    try DataAreaFiles.append(entries[appended], to: ConversationPackage.jsonlURL(package: package), filePresenter: presenter)
                    appended += 1
                }
            }
        } else {
            let wasOnMain = Thread.isMainThread
            let writeGen: UInt64 = runtimeState.withLock { state in
                state.asyncWritesInFlight += 1
                state.asyncWriteGeneration += 1
                return state.asyncWriteGeneration
            }
            let storeRef = StoreBox(self)
            queue.enqueue {
                let rules = Self.asyncWriteRules.withLock { $0 }
                let totalAttempts = max(2, 1 + rules.retryCount)
                var prepared = false
                var appended = 0
                var lastError: Error?
                for attempt in 1 ... totalAttempts {
                    do {
                        if let hook = rules.beforeWrite { try hook(id, attempt) }
                        try location.withPackage { package in
                            if !prepared {
                                try prepare?(package)
                                prepared = true
                            }
                            let presenter = storeRef.store?.ownFilePresenter
                            try unwritten.write(to: ConversationPackage.jsonlURL(package: package), filePresenter: presenter)
                            while appended < entries.count {
                                try DataAreaFiles.append(entries[appended], to: ConversationPackage.jsonlURL(package: package), filePresenter: presenter)
                                appended += 1
                            }
                        }
                        lastError = nil
                        break
                    } catch {
                        lastError = error
                        if attempt < totalAttempts {
                            Logger.database.errorFile("[KWWK] cannot write \(entries.count) records to the file of conversation \(id) (attempt \(attempt)/\(totalAttempts)), retrying: \(error.logCode)")
                            if rules.retryDelay > 0 { Thread.sleep(forTimeInterval: rules.retryDelay) }
                        }
                    }
                }
                defer { storeRef.store?.tellUnwrittenChange() }
                if let error = lastError {
                    let kept = zip(entries, entryLines).dropFirst(appended).filter { !Self.describesConversation($0.0) }.map(\.1)
                    unwritten.add(kept, error: error)
                    unwritten.keepReply(always: location.isMissing)
                    Logger.database.errorFile("[KWWK] cannot write \(entries.count) records to the file of conversation \(id) after \(totalAttempts) attempts, reloading from file: \(error.logCode)")
                    let stateAfter: (closed: Bool, hasLaterWrites: Bool, shouldNotify: Bool)? = storeRef.store?.runtimeState.withLock { state in
                        state.asyncWritesInFlight = max(0, state.asyncWritesInFlight - 1)
                        let later = state.asyncWriteGeneration > writeGen
                            || state.asyncWritesInFlight > 0
                            || state.rewritesInFlight > 0
                        let notify = wasOnMain || state.onReloadedFromFile != nil || state.onReloadFailed != nil
                        return (state.isClosed, later, notify)
                    }
                    guard let stateAfter, !stateAfter.closed, stateAfter.shouldNotify else { return }
                    if stateAfter.hasLaterWrites {
                        storeRef.store?.enqueueTailReloadFromFile()
                        return
                    }
                    let diskContents: ConversationFileContents?
                    do {
                        diskContents = try Self.contents(at: location, with: unwritten, filePresenter: storeRef.store?.ownFilePresenter)
                    } catch {
                        Logger.database.errorFile("[KWWK] reload from disk failed for conversation \(id) after write failure: \(error.logCode)")
                        diskContents = nil
                    }
                    DispatchQueue.main.async {
                        guard let store = storeRef.store, !store.isClosed else { return }
                        let isStale = store.runtimeState.withLock { state in
                            state.asyncWriteGeneration > writeGen
                                || state.asyncWritesInFlight > 0
                                || state.rewritesInFlight > 0
                        }
                        if isStale {
                            store.enqueueTailReloadFromFile()
                            return
                        }
                        if let diskContents {
                            store.replaceContentsFromFile(diskContents)
                            store.onReloadedFromFile?()
                        } else {
                            Logger.database.errorFile("[KWWK] skipping memory reload for conversation \(id): disk read returned no contents")
                            store.onReloadFailed?()
                        }
                    }
                } else {
                    let outcome: (closed: Bool, callback: (@Sendable () -> Void)?)? = storeRef.store?.runtimeState.withLock { state in
                        state.asyncWritesInFlight = max(0, state.asyncWritesInFlight - 1)
                        return (state.isClosed, state.onAsyncWriteSucceeded)
                    }
                    if let outcome, !outcome.closed, outcome.callback != nil {
                        DispatchQueue.main.async {
                            guard let store = storeRef.store, !store.isClosed else { return }
                            store.onAsyncWriteSucceeded?()
                        }
                    }
                }
            }
        }
        for line in lines {
            remember(line)
        }
        rebuildTree()
        return written
    }

    /// `append` for a caller that awaits the file (the user's message, step 3, commit 3.5): the records are written on
    /// the conversation's queue while the caller awaits, after every write handed to it before, then put into memory, so a
    /// file that refuses them throws and changes nothing, as before; the main thread is free meanwhile. Then the last line
    /// is kept on the active branch unless told not to (`append`). On the main actor, where the app's stores are used:
    /// only the file work leaves it.
    @MainActor
    @discardableResult
    public func appendWaitingForFile(_ records: [Record], keepingLastLineOnActiveBranch: Bool = true) async throws -> [ConversationEntry] {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        let location = location
        try DataAreaRegistry.checkWritable(location.url)
        var written: [ConversationEntry] = []
        var lines: [ConversationLine] = []
        var writtenIds: Set<String> = []
        var latest = latestMilliseconds
        for record in records {
            if let parent = record.parentId, tree.entry(id: parent) == nil, !writtenIds.contains(parent) {
                throw StoreError.unknownEntry(parent)
            }
            let entry = ConversationEntry(id: record.id, parentId: record.parentId, timestamp: nextTimestamp(parentId: record.parentId, after: latest), fd: record.fd, body: record.body)
            let line = try ConversationLine(encoding: entry)
            lines.append(line)
            written.append(entry)
            writtenIds.insert(entry.id)
            if let ms = line.timestampMilliseconds { latest = max(latest ?? ms, ms) }
        }
        guard !written.isEmpty else { return [] }
        // Later records are later than these, whatever is written while the file is.
        latestMilliseconds = latest
        let entries = written
        let storeRef = StoreBox(self)
        let unwritten = unwritten
        try await queue.perform {
            defer { storeRef.store?.tellUnwrittenChange() }
            var appended = 0
            try location.withPackage { package in
                let presenter = storeRef.store?.ownFilePresenter
                try unwritten.write(to: ConversationPackage.jsonlURL(package: package), filePresenter: presenter)
                while appended < entries.count {
                    try DataAreaFiles.append(entries[appended], to: ConversationPackage.jsonlURL(package: package), filePresenter: presenter)
                    appended += 1
                }
            }
        }
        guard !isClosed else { throw StoreError.closed(conversationId) }
        // The package watcher may have read them from the file meanwhile (`adopt`): each line once.
        let known = Set(contents.lines.compactMap(\.id))
        for line in lines where !(line.id.map(known.contains) ?? false) {
            remember(line)
        }
        rebuildTree()
        if keepingLastLineOnActiveBranch { try keepLastLineOnActiveBranch() }
        return written
    }

    // MARK: Another Device's Changes

    /// Whether `file` (the package's jsonl as read now) holds a line this store does not have: written by another device
    /// (iCloud brought it, or a conflict merge put it there), or erased there (the same id, other bytes). The store's own
    /// writes come back to the package watcher too (`ConversationPackageWatcher`); they are lines it has, and a file that
    /// lacks some of its lines (appends still on their way, `appendWithoutWaiting`) is not changed by that. A file of
    /// another conversation changes nothing.
    ///
    /// While a rewrite handed to the queue is not done (`rewritesInFlight`, step 3, commit 3.5), nothing is changed: the
    /// file may have been read before it, and would bring back what this store erased. The rewrite's own write comes back
    /// to the watcher, which reads the file again after it.
    public func isChanged(by file: ConversationFileContents) -> Bool {
        guard rewritesInFlight == 0 else { return false }
        guard file.header?.id.map({ $0.lowercased() == conversationId }) ?? true else { return false }
        let known = Set(contents.lines.map(\.raw))
        return file.lines.contains { !known.contains($0.raw) }
    }

    /// Takes the file as it is now (`isChanged(by:)`): its lines in its order, then the lines of this store whose ids it
    /// does not have yet, in their order (appends handed to the queue after the file was read, which land at its end).
    /// A line the file has with other bytes (erased on another device) is the file's. Returns false, changing nothing, for
    /// a file of another conversation.
    @discardableResult
    public func adopt(_ file: ConversationFileContents) -> Bool {
        guard file.header?.id.map({ $0.lowercased() == conversationId }) ?? true else { return false }
        let ids = Set(file.lines.compactMap(\.id))
        var adopted = file
        if adopted.header == nil { adopted.header = contents.header }
        adopted.lines += contents.lines.filter { line in line.id.map { !ids.contains($0) } ?? false }
        load(adopted)
        return true
    }

    /// How many records there are now and which is the last, for the log (`SyncLog`). What it returns is called on the
    /// conversation's queue, once the writes handed to it before are done, and adds the size of the file.
    public func logMark() -> @Sendable () -> String {
        let mark = "records=\(contents.lines.count) last=\(SyncLog.record(contents.lines.last))"
        return { [unwritten, location] in
            let missing = unwritten.lines.count
            let size = LocalDirectoryPackageScanner.jsonlStat(of: ConversationPackage.jsonlURL(package: location.url)).size
            return "\(mark) bytes=\(size)\(missing > 0 ? " unwritten=\(missing)" : "")"
        }
    }

    /// Replaces in-memory contents with what was read from disk after an async write failed (`contents(at:with:)`; Ato
    /// 5738 item 1).
    public func replaceContentsFromFile(_ file: ConversationFileContents) {
        load(file)
    }

    /// The file as it is now, then the records it still lacks. On the conversation's queue.
    private static func contents(
        at location: ConversationPackageLocation, with unwritten: UnwrittenRecords, filePresenter: (any NSFilePresenter)?,
    ) throws -> ConversationFileContents {
        var contents = try ConversationFileContents.parse(DataAreaFiles.read(ConversationPackage.jsonlURL(package: location.resolve()), filePresenter: filePresenter))
        let ids = Set(contents.lines.compactMap(\.id))
        contents.lines += unwritten.lines.filter { line in line.id.map { !ids.contains($0) } ?? false }
        return contents
    }

    private func tellUnwrittenChange() {
        guard unwritten.takeErrorChange() else { return }
        let storeRef = StoreBox(self)
        DispatchQueue.main.async {
            guard let store = storeRef.store, !store.isClosed else { return }
            store.onUnwrittenChanged?()
        }
    }

    private func eraseInFile(_ ids: Set<String>, dropToolCalls: Set<String>, calls: [String: Set<String>] = [:], keepingDraft: Bool = false) throws {
        guard !isClosed else { throw StoreError.closed(conversationId) }
        guard !ids.isEmpty else { return }
        let rev = ConversationTimestamp.milliseconds(of: now())
        let location = location
        if handsFileWorkOver {
            // From the main thread (step 3, commit 3.5): the same erase in memory at once (the lines are erased one by one,
            // `ConversationErasure`, so memory and the file end the same), and in the file on the queue, after every write
            // handed to it before. Lines the file has that memory does not (another device's) are kept there. On failure
            // we retry at least once and otherwise reload from disk (Ato 5738 item 1).
            try DataAreaRegistry.checkWritable(location.url)
            var contents = contents
            contents.lines = contents.lines.map { ConversationErasure.erased($0, ids: ids, rev: rev, dropToolCalls: dropToolCalls, calls: calls) }
            let id = conversationId
            let writeGen: UInt64 = runtimeState.withLock { state in
                state.rewritesInFlight += 1
                state.asyncWriteGeneration += 1
                return state.asyncWriteGeneration
            }
            let done = StoreBox(self)
            let unwritten = unwritten
            queue.enqueue {
                defer { done.store?.tellUnwrittenChange() }
                let rules = Self.asyncWriteRules.withLock { $0 }
                let totalAttempts = max(2, 1 + rules.retryCount)
                var lastError: Error?
                for attempt in 1 ... totalAttempts {
                    do {
                        if let hook = rules.beforeWrite { try hook(id, attempt) }
                        try location.withPackage { package in
                            try unwritten.write(to: ConversationPackage.jsonlURL(package: package), filePresenter: done.store?.ownFilePresenter)
                            try DataAreaFiles.writing(ConversationPackage.jsonlURL(package: package), options: .forReplacing, filePresenter: done.store?.ownFilePresenter) { actual in
                                let erased = ConversationErasure.erase(ids: ids, rev: rev, in: try Data(contentsOf: actual), dropToolCalls: dropToolCalls, calls: calls)
                                try DataAreaFiles.replaceItem(at: actual, with: erased)
                            }
                        }
                        if !keepingDraft { unwritten.removeEarlierDrafts(ofErased: ids) }
                        lastError = nil
                        break
                    } catch {
                        lastError = error
                        if attempt < totalAttempts {
                            Logger.database.errorFile("[KWWK] cannot erase \(ids.count) records in the file of conversation \(id) (attempt \(attempt)/\(totalAttempts)), retrying: \(error.logCode)")
                            if rules.retryDelay > 0 { Thread.sleep(forTimeInterval: rules.retryDelay) }
                        }
                    }
                }
                if lastError != nil, unwritten.erase(ids, rev: rev, dropToolCalls: dropToolCalls, calls: calls, keepingDraft: keepingDraft) { lastError = nil }
                if let error = lastError {
                    Logger.database.errorFile("[KWWK] cannot erase \(ids.count) records in the file of conversation \(id) after \(totalAttempts) attempts, reloading from file: \(error.logCode)")
                    let hasLaterWrites = done.store?.runtimeState.withLock { state in
                        state.asyncWriteGeneration > writeGen
                            || state.asyncWritesInFlight > 0
                            || state.rewritesInFlight > 1
                    } ?? false
                    let diskContents: ConversationFileContents?
                    if hasLaterWrites {
                        diskContents = nil
                    } else {
                        do {
                            diskContents = try Self.contents(at: location, with: unwritten, filePresenter: done.store?.ownFilePresenter)
                        } catch {
                            Logger.database.errorFile("[KWWK] reload from disk failed for conversation \(id) after erase failure: \(error.logCode)")
                            diskContents = nil
                        }
                    }
                    DispatchQueue.main.async {
                        guard let store = done.store else { return }
                        let isStale: Bool = store.runtimeState.withLock { state in
                            state.rewritesInFlight = max(0, state.rewritesInFlight - 1)
                            return state.asyncWriteGeneration > writeGen
                                || state.asyncWritesInFlight > 0
                                || state.rewritesInFlight > 0
                        }
                        guard !store.isClosed else { return }
                        if isStale || hasLaterWrites {
                            store.enqueueTailReloadFromFile()
                            return
                        }
                        if let diskContents {
                            store.replaceContentsFromFile(diskContents)
                            store.onReloadedFromFile?()
                        } else {
                            Logger.database.errorFile("[KWWK] skipping memory reload for conversation \(id): disk read returned no contents")
                            store.onReloadFailed?()
                        }
                    }
                } else {
                    DispatchQueue.main.async {
                        guard let store = done.store else { return }
                        store.runtimeState.withLock { $0.rewritesInFlight = max(0, $0.rewritesInFlight - 1) }
                        if !store.isClosed { store.onAsyncWriteSucceeded?() }
                    }
                }
            }
            load(contents)
            return
        }
        // Read, erased and written again in one coordinated write: a temporary file renamed over the jsonl.
        let storeRef = StoreBox(self)
        let unwritten = unwritten
        let erased: Data = try queue.run("erase records in the file of conversation \(conversationId)") {
            defer { storeRef.store?.tellUnwrittenChange() }
            let erased = try location.withPackage { package in
                try unwritten.write(to: ConversationPackage.jsonlURL(package: package), filePresenter: storeRef.store?.ownFilePresenter)
                return try DataAreaFiles.writing(ConversationPackage.jsonlURL(package: package), options: .forReplacing, filePresenter: storeRef.store?.ownFilePresenter) { actual in
                    let erased = ConversationErasure.erase(ids: ids, rev: rev, in: try Data(contentsOf: actual), dropToolCalls: dropToolCalls, calls: calls)
                    try DataAreaFiles.replaceItem(at: actual, with: erased)
                    return erased
                }
            }
            if !keepingDraft { unwritten.removeEarlierDrafts(ofErased: ids) }
            return erased
        }
        load(erased)
    }

    /// Enqueues a fresh read from disk at the tail of `queue` so a failed async write never clobbers newer writes that
    /// were already queued or succeeded after it (Ato 5768 M1).
    private func enqueueTailReloadFromFile() {
        let reloadGen: UInt64? = runtimeState.withLock { state in
            guard !state.isClosed else { return nil }
            let gen = state.asyncWriteGeneration
            guard state.pendingTailReloadGeneration < gen else { return nil }
            state.pendingTailReloadGeneration = gen
            return gen
        }
        guard let reloadGen else { return }
        let location = location
        let id = conversationId
        let storeRef = StoreBox(self)
        queue.enqueue {
            guard let store = storeRef.store, !store.isClosed else { return }
            let supersededOnQueue = store.runtimeState.withLock { $0.asyncWriteGeneration > reloadGen }
            if supersededOnQueue {
                store.enqueueTailReloadFromFile()
                return
            }
            let diskContents: ConversationFileContents?
            do {
                diskContents = try Self.contents(at: location, with: store.unwritten, filePresenter: store.ownFilePresenter)
            } catch {
                Logger.database.errorFile("[KWWK] tail reload from disk failed for conversation \(id): \(error.logCode)")
                diskContents = nil
            }
            DispatchQueue.main.async {
                guard let store = storeRef.store, !store.isClosed else { return }
                let isStale = store.runtimeState.withLock { state in
                    state.asyncWriteGeneration > reloadGen
                        || state.asyncWritesInFlight > 0
                        || state.rewritesInFlight > 0
                }
                if isStale {
                    store.runtimeState.withLock { state in
                        if state.pendingTailReloadGeneration == reloadGen { state.pendingTailReloadGeneration = 0 }
                    }
                    store.enqueueTailReloadFromFile()
                    return
                }
                if let diskContents {
                    store.replaceContentsFromFile(diskContents)
                    store.onReloadedFromFile?()
                } else {
                    Logger.database.errorFile("[KWWK] skipping tail memory reload for conversation \(id): disk read returned no contents")
                    store.onReloadFailed?()
                }
            }
        }
    }

    private func load(_ data: Data) { load(ConversationFileContents.parse(data)) }

    private func load(_ parsed: ConversationFileContents) {
        contents = parsed
        treeLines = []
        treeEntries = []
        var latest = contents.header?.timestampMilliseconds
        for line in contents.lines {
            if let ms = line.timestampMilliseconds { latest = max(latest ?? ms, ms) }
            guard let entry = try? line.entry() else { continue }
            treeLines.append(line)
            treeEntries.append(entry)
        }
        latestMilliseconds = latest
        rebuildTree()
    }

    private func rebuildTree() {
        tree = ConversationTree(header: contents.header, lines: treeLines, entries: treeEntries)
    }
}

/// Weak reference to an `FDConvStore` handed to its background queue for main-thread completion callbacks.
private final class StoreBox: @unchecked Sendable {
    weak var store: FDConvStore?
    init(_ store: FDConvStore) { self.store = store }
}
