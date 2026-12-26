import Foundation
import os

/// A serial background queue for file work: one per conversation (`conversation(_:)`), so the reads and writes of a
/// conversation's package happen in order and never on the main thread (Ato's review of step 2, §三; mapping section
/// 四). A caller hands work over and goes on (`enqueue`), awaits it (`perform`), or, off the main thread, waits for it
/// (`run`). `offMain` runs other file work off the main thread.
///
/// The main thread never waits for this queue on the 6.0 path (step 3, commit 3.5; Ato 5711 item 1): a coordinated
/// access can wait for iCloud for as long as it likes, and the main thread waiting for it froze the app. Its callers
/// hand their work over or await it; `run` is for callers that are provably off the main thread, and asserts it in
/// DEBUG once the app says the main thread must not wait (`forbidsMainThreadWaits`). A wait that is left on the main
/// thread is timed (`timingMainThreadWait`): one longer than `slowMainThreadWait` logs its operation and how long it
/// took. File presenters (commit 3) must use an operation queue of their own, never the main queue: a coordinated write
/// here waits for every presenter of the item, and a presenter on the main queue would wait for the main thread.
public final class DataAreaQueue: @unchecked Sendable {
    private let queue: DispatchQueue
    private let pendingOperations = OSAllocatedUnfairLock<Int>(initialState: 0)
    private static let key = DispatchSpecificKey<ObjectIdentifier>()
    private static let queues = OSAllocatedUnfairLock<[String: DataAreaQueue]>(initialState: [:])

    /// For file work that belongs to no conversation (listing a folder, reading a package's header, the data area's own
    /// files).
    public static let shared = DataAreaQueue(label: "wiki.qaq.flowdown.data-area")

    public init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        queue.setSpecific(key: Self.key, value: ObjectIdentifier(self))
    }

    /// The queue of a conversation (its id lowercased): every store of the conversation uses it.
    public static func conversation(_ conversationId: String) -> DataAreaQueue {
        let id = conversationId.lowercased()
        return queues.withLock { queues in
            if let queue = queues[id] { return queue }
            let queue = DataAreaQueue(label: "wiki.qaq.flowdown.conversation.\(id)")
            queues[id] = queue
            return queue
        }
    }

    /// Serial background queue for one small-file kind (`Models/`, `MCP/`, `Templates/`, `ManagedModels/`).
    public static func smallFiles(_ kind: SmallFileKind) -> DataAreaQueue {
        let key = "small-files.\(kind.rawValue)"
        return queues.withLock { queues in
            if let queue = queues[key] { return queue }
            let queue = DataAreaQueue(label: "wiki.qaq.flowdown.\(key)")
            queues[key] = queue
            return queue
        }
    }

    /// Whether the current code runs on this queue.
    public var isCurrent: Bool { DispatchQueue.getSpecific(key: Self.key) == ObjectIdentifier(self) }

    /// Whether this queue currently has queued or executing work.
    public var hasPendingWork: Bool { pendingOperations.withLock { $0 > 0 } }

    /// Whether `shared` or any conversation/small-file queue currently has queued or executing work.
    public static var hasPendingWork: Bool {
        if shared.hasPendingWork { return true }
        let snapshot = queues.withLock { Array($0.values) }
        return snapshot.contains(where: \.hasPendingWork)
    }

    // MARK: The Main Thread

    private static let mainThreadRules = OSAllocatedUnfairLock(initialState: MainThreadRules())

    private struct MainThreadRules {
        var forbidsWaits = false
        var slowWait: TimeInterval = 0.1
        var slowWaitLog: (@Sendable (String, TimeInterval) -> Void)?
    }

    /// The main thread must not wait for file work (the 6.0 path: the app sets it at launch with the development switch
    /// on; tests set it). `run` on the main thread then asserts in DEBUG, naming its operation.
    public static var forbidsMainThreadWaits: Bool {
        get { mainThreadRules.withLock { $0.forbidsWaits } }
        set { mainThreadRules.withLock { $0.forbidsWaits = newValue } }
    }

    /// A wait of the main thread longer than this is logged (`timingMainThreadWait`): 100 ms.
    public static var slowMainThreadWait: TimeInterval {
        get { mainThreadRules.withLock { $0.slowWait } }
        set { mainThreadRules.withLock { $0.slowWait = newValue } }
    }

    /// Where a slow wait of the main thread is reported besides the log, with its operation and its duration in seconds
    /// (tests).
    public static var slowMainThreadWaitObserver: (@Sendable (String, TimeInterval) -> Void)? {
        get { mainThreadRules.withLock { $0.slowWaitLog } }
        set { mainThreadRules.withLock { $0.slowWaitLog = newValue } }
    }

    /// Runs `work`, timed when on the main thread: a wait longer than `slowMainThreadWait` logs `operation` and how long
    /// the main thread waited (`[DataArea] the main thread waited <ms> ms for <operation>`). Every wait of the main thread
    /// for file work that is left goes through here.
    public static func timingMainThreadWait<T>(_ operation: @autoclosure () -> String, _ work: () throws -> T) rethrows -> T {
        guard Thread.isMainThread else { return try work() }
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let seconds = TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            let rules = mainThreadRules.withLock { ($0.slowWait, $0.slowWaitLog) }
            if seconds > rules.0 {
                let name = operation()
                Logger.database.errorFile("[DataArea] the main thread waited \(Int((seconds * 1000).rounded())) ms for \(name)")
                rules.1?(name, seconds)
            }
        }
        return try work()
    }

    // MARK: Running Work

    /// Runs `work` on the queue and waits for it; at once when already on it. For callers off the main thread: on the
    /// main thread it asserts in DEBUG once `forbidsMainThreadWaits` is set, and the wait is timed
    /// (`timingMainThreadWait`), its work run at the main thread's priority (no priority inversion while it waits).
    /// - Parameter operation: what the work is, for the assert and the log of a slow wait.
    public func run<T>(_ operation: @autoclosure () -> String = "file work", _ work: () throws -> T) throws -> T {
        if isCurrent { return try work() }
        guard Thread.isMainThread else { return try wait(for: work, qos: .unspecified) }
        #if DEBUG
            if Self.forbidsMainThreadWaits { assertionFailure("the main thread waits for file work: \(operation())") }
        #endif
        return try Self.timingMainThreadWait(operation()) { try wait(for: work, qos: .userInteractive) }
    }

    private func wait<T>(for work: () throws -> T, qos: DispatchQoS) throws -> T {
        try withoutActuallyEscaping(work) { work in
            let box = WorkBox(work)
            let done = DispatchSemaphore(value: 0)
            pendingOperations.withLock { $0 += 1 }
            queue.async(qos: qos, flags: qos == .unspecified ? [] : .enforceQoS) {
                box.run()
                // Before the caller wakes: it must not find its own work still pending.
                self.pendingOperations.withLock { $0 = max(0, $0 - 1) }
                done.signal()
            }
            done.wait()
            return try box.result()
        }
    }

    /// `run` for code that awaits: the caller's thread is not held while the work runs.
    public func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        pendingOperations.withLock { $0 += 1 }
        let times = MigrationTimes.current
        let waited = MigrationTimes.wait(for: .queue)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                waited?()
                let result = MigrationTimes.$current.withValue(times) { Result { try work() } }
                // Before the caller wakes, as in `wait`.
                self.pendingOperations.withLock { $0 = max(0, $0 - 1) }
                continuation.resume(with: result)
            }
        }
    }

    /// Hands `work` to the queue and returns at once (step 3, commit 3: the main thread asks for a write and goes on,
    /// Ato 5711). The queue is serial, so the work runs after everything handed to it before (by `run`, `perform` or
    /// this) and before everything handed to it later.
    public func enqueue(_ work: @escaping @Sendable () -> Void) {
        pendingOperations.withLock { $0 += 1 }
        queue.async {
            defer { self.pendingOperations.withLock { $0 = max(0, $0 - 1) } }
            work()
        }
    }

    /// Runs `work` where it is when that is not the main thread, otherwise on `shared`, waiting for it (`run`: asserted
    /// in DEBUG once the main thread must not wait, and timed).
    public static func offMain<T>(_ operation: @autoclosure () -> String = "file work", _ work: () throws -> T) throws -> T {
        Thread.isMainThread ? try shared.run(operation(), work) : try work()
    }

    /// Awaits all work currently enqueued on `shared` and every active conversation/small-file queue without blocking
    /// the caller's thread (used before switching data areas, erasing data, or resetting).
    public static func drainAllQueues() async {
        _ = try? await shared.perform {}
        let snapshot = queues.withLock { Array($0.values) }
        for queue in snapshot {
            _ = try? await queue.perform {}
        }
    }
}

/// The work `DataAreaQueue.run` hands to its queue, and its result. The work is let go of as soon as it ran, before the
/// caller is woken: the caller's `withoutActuallyEscaping` checks that nothing holds the closure any more, and the
/// queue's block (which holds this box) may be released only later.
private final class WorkBox<T>: @unchecked Sendable {
    private var work: (() throws -> T)?
    private var outcome: Result<T, Error>?
    /// The queue's thread knows nothing of the caller's, and what the caller can cancel most often waits there.
    private let scope = CoordinationCanceller.scope

    init(_ work: @escaping () throws -> T) { self.work = work }

    func run() {
        guard let work else { return }
        self.work = nil
        outcome = CoordinationCanceller.$scope.withValue(scope) { Result { try work() } }
    }

    func result() throws -> T {
        guard let outcome else { throw CancellationError() }
        return try outcome.get()
    }
}

/// The file coordination layer (step 3, commit 2): every read and write of a data area's files goes through
/// `NSFileCoordinator`, off the main thread (a coordinated access asserts it in DEBUG; `threadProbe` lets tests see it).
/// The public calls hop off the main thread themselves (`DataAreaQueue.offMain`); a conversation's store runs them on
/// its own queue.
///
/// - `append`: a line added at the end of a jsonl (it stays append-only, mapping section 四). A file whose last line was
///   torn by a crash gets the missing newline first (`ConversationFileWriter.append`), and the reader skips the torn line.
///   `synchronize` (`fsync`, not `F_FULLFSYNC`) ends a turn.
/// - `replace`: a whole file written again (an erase, a merge): a temporary file beside the volume's (the item
///   replacement folder, never inside the data area), flushed, then renamed over the file, in one coordinated write.
/// - `writeSmallFile`: the same for a small file of its own (`format.json`; the small files of commit 5).
/// - `remove`, `move`: coordinated deletes and moves.
///
/// A write into a read-only data area throws `DataAreaError.readOnly` before anything changes (`DataAreaRegistry`).
/// Coordinated accesses never nest: `NSFileCoordinator` can deadlock when a thread asks again for an item it holds, so
/// `reading` and `writing` throw `DataAreaError.nestedCoordination` inside another one (and assert in DEBUG).
public enum DataAreaFiles {
    /// Called with whether each coordinated access runs on the main thread; tests set it.
    public static var threadProbe: (@Sendable (Bool) -> Void)? {
        get { probeLock.withLock { $0 } }
        set { probeLock.withLock { $0 = newValue } }
    }

    private static let probeLock = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)

    /// Called with the accessed URL on every coordinated access (read or write); tests use it to assert that launch
    /// serves the first screen from the index without reading packages.
    public static var accessProbe: (@Sendable (URL) -> Void)? {
        get { accessProbeLock.withLock { $0 } }
        set { accessProbeLock.withLock { $0 = newValue } }
    }

    private static let accessProbeLock = OSAllocatedUnfairLock<(@Sendable (URL) -> Void)?>(initialState: nil)

    /// How long every coordinated access takes at least, held inside the coordination as a slow iCloud item would hold
    /// it (step 3, commit 3.5): tests slow every file operation with it to see that the main thread never waits for one.
    public static var coordinationDelay: TimeInterval? {
        get { delayLock.withLock { $0 } }
        set { delayLock.withLock { $0 = newValue } }
    }

    private static let delayLock = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
    private static let coordinatingKey = "wiki.qaq.flowdown.data-area.coordinating"

    /// Whether the current thread is inside a coordinated access (`reading`, `writing`).
    static var isInsideCoordinatedAccess: Bool { Thread.current.threadDictionary[coordinatingKey] != nil }

    // MARK: Coordinated Access

    /// Runs `body` with the item's URL inside a coordinated read, off the main thread.
    public static func reading<T>(_ url: URL, options: NSFileCoordinator.ReadingOptions = [], filePresenter: (any NSFilePresenter)? = nil, _ body: (URL) throws -> T) throws -> T {
        try DataAreaQueue.offMain("a coordinated read of \(SyncLog.file(url.lastPathComponent))") {
            try coordinate(.read(url, options), filePresenter: filePresenter) { actual, _, _ in try body(actual) }
        }
    }

    /// Runs `body` with the item's URL inside a coordinated write, off the main thread. Throws `DataAreaError.readOnly`
    /// for an item of a read-only data area.
    public static func writing<T>(_ url: URL, options: NSFileCoordinator.WritingOptions = [], filePresenter: (any NSFilePresenter)? = nil, _ body: (URL) throws -> T) throws -> T {
        try DataAreaQueue.offMain("a coordinated write of \(SyncLog.file(url.lastPathComponent))") {
            try DataAreaRegistry.checkWritable(url)
            return try coordinate(.write(url, options), filePresenter: filePresenter) { actual, _, _ in try body(actual) }
        }
    }

    /// Runs `body` with both URLs inside one coordinated read of `source` and write of `destination` (a copy into a
    /// data area): one coordination, so the two never nest.
    public static func reading<T>(_ source: URL, writing destination: URL, filePresenter: (any NSFilePresenter)? = nil, _ body: (URL, URL) throws -> T) throws -> T {
        try DataAreaQueue.offMain("a coordinated copy of \(SyncLog.file(source.lastPathComponent)) to \(SyncLog.file(destination.lastPathComponent))") {
            try DataAreaRegistry.checkWritable(destination)
            return try coordinate(.readWrite(source, destination), filePresenter: filePresenter) { read, write, _ in try body(read, write) }
        }
    }

    /// What one coordinated access asks `NSFileCoordinator` for.
    private enum Coordination {
        case read(URL, NSFileCoordinator.ReadingOptions)
        case write(URL, NSFileCoordinator.WritingOptions)
        /// A read of the first item and a write (replacing) of the second, together.
        case readWrite(URL, URL)
        /// A move of the first item to the second.
        case move(URL, URL)

        var path: String {
            switch self {
            case let .read(url, _), let .write(url, _), let .readWrite(_, url), let .move(_, url): url.path
            }
        }

        var writeDestination: URL? {
            switch self {
            case .read: nil
            case let .write(url, _), let .readWrite(_, url), let .move(_, url): url
            }
        }
    }

    /// Runs `body` inside the coordinated access, with the URLs to use (the first and second item; the same URL twice for
    /// one item) and the coordinator. The accessor runs on this thread before `NSFileCoordinator` returns.
    private static func coordinate<T>(_ request: Coordination, filePresenter: (any NSFilePresenter)? = nil, body: (URL, URL, NSFileCoordinator) throws -> T) throws -> T {
        let thread = Thread.current
        guard thread.threadDictionary[coordinatingKey] == nil else {
            assertionFailure("a coordinated file access inside another one: \(request.path)")
            throw DataAreaError.nestedCoordination(path: request.path)
        }
        let coordinator = NSFileCoordinator(filePresenter: filePresenter)
        let scope = CoordinationCanceller.scope
        try scope?.canceller.begin(coordinator)
        defer { scope?.canceller.end(coordinator) }
        var result: Result<T, Error>?
        var coordinationError: NSError?
        let waited = MigrationTimes.wait(for: .files)
        func access(_ first: URL, _ second: URL) {
            let onMain = Thread.isMainThread
            threadProbe?(onMain)
            accessProbe?(first)
            assert(!onMain, "a coordinated file access on the main thread: \(request.path)")
            thread.threadDictionary[coordinatingKey] = true
            defer { thread.threadDictionary[coordinatingKey] = nil }
            if let delay = coordinationDelay { Thread.sleep(forTimeInterval: delay) }
            waited?()
            result = Result {
                if request.writeDestination != nil { try scope?.mayWrite() }
                return try body(first, second, coordinator)
            }
        }
        switch request {
        case let .read(url, options):
            coordinator.coordinate(readingItemAt: url, options: options, error: &coordinationError) { access($0, $0) }
        case let .write(url, options):
            coordinator.coordinate(writingItemAt: url, options: options, error: &coordinationError) { access($0, $0) }
        case let .readWrite(source, destination):
            coordinator.coordinate(readingItemAt: source, options: [], writingItemAt: destination, options: .forReplacing, error: &coordinationError) { access($0, $1) }
        case let .move(source, destination):
            coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: destination, options: .forReplacing, error: &coordinationError) { access($0, $1) }
        }
        if let coordinationError {
            if let scope, scope.canceller.isCancelled, result == nil { throw CancellationError() }
            if let destination = request.writeDestination {
                DataAreaStorageQuotaTracker.shared.recordWriteError(coordinationError, for: destination)
            }
            throw coordinationError
        }
        guard let result else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: request.path]) }
        do {
            let value = try result.get()
            if let destination = request.writeDestination {
                DataAreaStorageQuotaTracker.shared.recordWriteSuccess(for: destination)
            }
            return value
        } catch {
            if let destination = request.writeDestination {
                DataAreaStorageQuotaTracker.shared.recordWriteError(error, for: destination)
            }
            throw error
        }
    }

    // MARK: Files

    /// The bytes of a file.
    public static func read(_ url: URL, filePresenter: (any NSFilePresenter)? = nil) throws -> Data {
        try reading(url, filePresenter: filePresenter) { try Data(contentsOf: $0) }
    }

    /// The bytes of a file; nil when there is none.
    public static func readIfPresent(_ url: URL, filePresenter: (any NSFilePresenter)? = nil) throws -> Data? {
        try reading(url, filePresenter: filePresenter) { actual in
            FileManager.default.fileExists(atPath: actual.path) ? try Data(contentsOf: actual) : nil
        }
    }

    /// Appends one entry to a jsonl, as `ConversationFileWriter.append` does (a missing newline first), in a coordinated
    /// write. Not flushed: `synchronize` ends a turn.
    public static func append(_ entry: ConversationEntry, to url: URL, filePresenter: (any NSFilePresenter)? = nil) throws {
        try writing(url, filePresenter: filePresenter) { try ConversationFileWriter.append(entry, toFileAt: $0) }
    }

    static func append(_ line: ConversationLine, to url: URL, filePresenter: (any NSFilePresenter)? = nil) throws {
        try writing(url, filePresenter: filePresenter) { try ConversationFileWriter.append(line, toFileAt: $0) }
    }

    /// Flushes a file to the disk (`fsync`; not `F_FULLFSYNC`), in a coordinated write. Nothing when it is not there.
    public static func synchronize(_ url: URL, filePresenter: (any NSFilePresenter)? = nil) throws {
        try writing(url, filePresenter: filePresenter) { actual in
            guard FileManager.default.fileExists(atPath: actual.path) else { return }
            let handle = try FileHandle(forUpdating: actual)
            defer { try? handle.close() }
            try handle.synchronize()
        }
    }

    /// Writes a whole file again: temporary file, flushed, renamed over it, in one coordinated write.
    public static func replace(_ url: URL, with data: Data, filePresenter: (any NSFilePresenter)? = nil) throws {
        try writing(url, options: .forReplacing, filePresenter: filePresenter) { try replaceItem(at: $0, with: data) }
    }

    /// A small file of its own (`format.json`, the small files of commit 5), written whole and atomically, its folder
    /// made when it is not there.
    public static func writeSmallFile(_ data: Data, to url: URL, filePresenter: (any NSFilePresenter)? = nil) throws {
        try writing(url, options: .forReplacing, filePresenter: filePresenter) { actual in
            try FileManager.default.createDirectory(at: actual.deletingLastPathComponent(), withIntermediateDirectories: true)
            try replaceItem(at: actual, with: data)
        }
    }

    /// Removes a file or a package; nothing when it is not there.
    public static func remove(_ url: URL, filePresenter: (any NSFilePresenter)? = nil) throws {
        try writing(url, options: .forDeleting, filePresenter: filePresenter) { actual in
            guard FileManager.default.fileExists(atPath: actual.path) else { return }
            try FileManager.default.removeItem(at: actual)
        }
    }

    /// Moves a file or a package to where nothing is yet, its folder made.
    public static func move(_ source: URL, to destination: URL) throws {
        try DataAreaQueue.offMain("a coordinated move of \(source.lastPathComponent)") {
            try DataAreaRegistry.checkWritable(source)
            try DataAreaRegistry.checkWritable(destination)
            try coordinate(.move(source, destination)) { from, to, coordinator in
                try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                coordinator.item(at: from, willMoveTo: to)
                try FileManager.default.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            }
        }
    }

    /// Inside a coordinated write: the bytes into a temporary file in the item replacement folder for `url` (on its
    /// volume, outside the data area, so nothing half written is ever in it or synced), flushed, then renamed over
    /// `url`.
    public static func replaceItem(at url: URL, with data: Data) throws {
        let manager = FileManager.default
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? manager.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        try data.write(to: temporary)
        let handle = try FileHandle(forUpdating: temporary)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
        }
    }
}

/// Registers and unregisters `NSFilePresenter` instances on a dedicated serial background queue so main-thread callers
/// (`ConversationPackageWatcher`, `LocalDirectoryPackageScanner`) never block inside `NSFileCoordinator.addFilePresenter`
/// or `NSFileCoordinator.removeFilePresenter` while slow coordinated I/O is in flight.
///
/// Strict FIFO ordering on the serial queue guarantees `add` precedes any later `remove` for the same presenter, strong
/// references keep each presenter alive until `removeFilePresenter` returns, and calling `remove` before a queued `add`
/// executes cancels registration without touching Foundation.
///
/// On iOS, the app calls `suspendForBackground` on `UIApplication.didEnterBackgroundNotification` (inside a short
/// background task) and `resumeForForeground` on `UIApplication.willEnterForegroundNotification` so `filecoordinationd`
/// never SIGKILLs the suspended app when `FlowDownFileProvider` performs a coordinated write to a presented file.
public enum DataAreaFilePresenterRegistry {
    private static let queue = DispatchQueue(label: "wiki.qaq.flowdown.file-presenters", qos: .userInitiated)

    /// Retains a presenter across async dispatch so it never deallocates while registered with `NSFileCoordinator`.
    private final class Box: @unchecked Sendable {
        let presenter: any NSFilePresenter
        init(_ presenter: any NSFilePresenter) { self.presenter = presenter }
    }

    private struct ActiveEntry: @unchecked Sendable {
        weak var presenter: (any NSFilePresenter)?
        var onRegistered: (@Sendable () -> Void)?
    }

    private struct State {
        var active: [ObjectIdentifier: ActiveEntry] = [:]
        var registered: [ObjectIdentifier: Box] = [:]
        var isSuspendedForBackground = false
        var epoch: UInt64 = 0
        var onRegistration: (@Sendable (_ isAdd: Bool, _ isMainThread: Bool) -> Void)?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// Optional test hook invoked right before `NSFileCoordinator.addFilePresenter` / `removeFilePresenter`.
    public static var onRegistration: (@Sendable (_ isAdd: Bool, _ isMainThread: Bool) -> Void)? {
        get { state.withLock { $0.onRegistration } }
        set { state.withLock { $0.onRegistration = newValue } }
    }

    /// Whether presenters are currently unregistered for iOS background suspension.
    public static var isSuspendedForBackground: Bool {
        state.withLock { $0.isSuspendedForBackground }
    }

    /// Number of `NSFilePresenter`s currently registered with Foundation (for test assertions).
    public static var registeredCount: Int {
        state.withLock { $0.registered.count }
    }

    /// Schedules `NSFileCoordinator.addFilePresenter(presenter)` off the main thread.
    /// `onRegistered` runs on the registry queue right after registration completes (only while still active).
    public static func add(_ presenter: any NSFilePresenter, onRegistered: (@Sendable () -> Void)? = nil) {
        let id = ObjectIdentifier(presenter)
        let enqueueEpoch = state.withLock { s -> UInt64? in
            guard s.active[id] == nil else { return nil }
            s.active[id] = ActiveEntry(presenter: presenter, onRegistered: onRegistered)
            guard !s.isSuspendedForBackground else { return nil }
            return s.epoch
        }
        guard let epoch = enqueueEpoch else { return }
        let box = Box(presenter)
        queue.async {
            let (shouldAdd, hook) = state.withLock { s -> (Bool, (@Sendable (Bool, Bool) -> Void)?) in
                let ok = s.active[id] != nil && !s.isSuspendedForBackground && s.epoch == epoch && s.registered[id] == nil
                return (ok, s.onRegistration)
            }
            guard shouldAdd else { return }
            hook?(true, Thread.isMainThread)
            NSFileCoordinator.addFilePresenter(box.presenter)
            let (stillValid, removeHook) = state.withLock { s -> (Bool, (@Sendable (Bool, Bool) -> Void)?) in
                if s.active[id] != nil && !s.isSuspendedForBackground && s.epoch == epoch {
                    s.registered[id] = box
                    return (true, nil)
                }
                return (false, s.onRegistration)
            }
            if !stillValid {
                removeHook?(false, Thread.isMainThread)
                NSFileCoordinator.removeFilePresenter(box.presenter)
                return
            }
            onRegistered?()
        }
    }

    /// Marks `presenter` inactive synchronously and schedules `NSFileCoordinator.removeFilePresenter(presenter)` off
    /// the main thread, retaining `presenter` until unregistration completes.
    public static func remove(_ presenter: any NSFilePresenter) {
        let id = ObjectIdentifier(presenter)
        let hadState = state.withLock { s -> Bool in
            let removedActive = s.active.removeValue(forKey: id) != nil
            return removedActive || s.registered[id] != nil
        }
        guard hadState else { return }
        let box = Box(presenter)
        queue.async {
            let (removedBox, hook) = state.withLock { s -> (Box?, (@Sendable (Bool, Bool) -> Void)?) in
                (s.registered.removeValue(forKey: id), s.onRegistration)
            }
            if removedBox != nil {
                hook?(false, Thread.isMainThread)
                NSFileCoordinator.removeFilePresenter(box.presenter)
            }
        }
    }

    /// Temporarily unregisters all active `NSFilePresenter`s before iOS suspends the process so cross-process
    /// coordinated writes (such as `FlowDownFileProvider` mutations) never trigger a `filecoordinationd` SIGKILL.
    public static func suspendForBackground(completion: (@Sendable () -> Void)? = nil) {
        let epoch = state.withLock { s -> UInt64 in
            s.isSuspendedForBackground = true
            s.epoch &+= 1
            s.active = s.active.filter { $0.value.presenter != nil }
            return s.epoch
        }
        queue.async {
            let (toRemove, hook) = state.withLock { s -> ([Box], (@Sendable (Bool, Bool) -> Void)?) in
                guard s.isSuspendedForBackground, s.epoch == epoch else { return ([], nil) }
                let boxes = Array(s.registered.values)
                s.registered.removeAll()
                return (boxes, s.onRegistration)
            }
            for box in toRemove {
                hook?(false, Thread.isMainThread)
                NSFileCoordinator.removeFilePresenter(box.presenter)
            }
            completion?()
        }
    }

    /// Re-registers every still-active `NSFilePresenter` when the app returns to the foreground, invoking each
    /// presenter's `onRegistered` catch-up handler so edits made while suspended are observed immediately.
    public static func resumeForForeground(completion: (@Sendable () -> Void)? = nil) {
        let (epoch, pending) = state.withLock { s -> (UInt64, [(ObjectIdentifier, Box, (@Sendable () -> Void)?)]) in
            s.isSuspendedForBackground = false
            s.epoch &+= 1
            var list: [(ObjectIdentifier, Box, (@Sendable () -> Void)?)] = []
            var pruned: [ObjectIdentifier: ActiveEntry] = [:]
            for (id, entry) in s.active {
                guard let presenter = entry.presenter else { continue }
                pruned[id] = entry
                if s.registered[id] == nil {
                    list.append((id, Box(presenter), entry.onRegistered))
                }
            }
            s.active = pruned
            return (s.epoch, list)
        }
        queue.async {
            for (id, box, onRegistered) in pending {
                let (shouldAdd, hook) = state.withLock { s -> (Bool, (@Sendable (Bool, Bool) -> Void)?) in
                    let ok = s.active[id] != nil && !s.isSuspendedForBackground && s.epoch == epoch && s.registered[id] == nil
                    return (ok, s.onRegistration)
                }
                guard shouldAdd else { continue }
                hook?(true, Thread.isMainThread)
                NSFileCoordinator.addFilePresenter(box.presenter)
                let (stillValid, removeHook) = state.withLock { s -> (Bool, (@Sendable (Bool, Bool) -> Void)?) in
                    if s.active[id] != nil && !s.isSuspendedForBackground && s.epoch == epoch {
                        s.registered[id] = box
                        return (true, nil)
                    }
                    return (false, s.onRegistration)
                }
                if !stillValid {
                    removeHook?(false, Thread.isMainThread)
                    NSFileCoordinator.removeFilePresenter(box.presenter)
                    continue
                }
                onRegistered?()
            }
            completion?()
        }
    }

    /// Waits for queued add/remove operations to finish (strictly off the main thread).
    public static func waitForPendingOperations() {
        guard !Thread.isMainThread else { return }
        queue.sync {}
    }

    /// Awaits all queued add/remove operations without blocking the caller's thread.
    public static func waitForPendingOperationsAsync() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}
