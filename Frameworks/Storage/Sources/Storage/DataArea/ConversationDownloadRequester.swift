import Foundation
import Network
import os

/// Where a conversation package in iCloud stands, as far as downloading it goes: whether it is here, whether iCloud is
/// actively downloading it right now, and why iCloud could not download it (`ubiquitousItemDownloadingErrorKey`), if it
/// said so.
public struct UbiquitousDownloadStatus: Equatable, Sendable {
    public var item: DataAreaItemStatus
    /// The reason iCloud gave for not downloading the package or its jsonl, or the error asking for it threw.
    public var failure: String?
    /// Why the state of the package could not be read on this look (`item` is then `notDownloaded`). A few in a row
    /// count as a failure (`ConversationDownloadRequester.Configuration.readFailuresBeforeReport`).
    public var readError: String?
    /// True when iCloud reports `ubiquitousItemIsDownloadingKey == true` on the package or its jsonl: an active transfer
    /// is underway, so any leftover `ubiquitousItemDownloadingErrorKey` or prior metadata error is stale.
    public var isDownloading: Bool

    public init(
        item: DataAreaItemStatus,
        failure: String? = nil,
        readError: String? = nil,
        isDownloading: Bool = false,
    ) {
        self.item = item
        self.failure = failure
        self.readError = readError
        self.isDownloading = isDownloading
    }
}

/// Reading the download state of a package and asking iCloud for it: the system's
/// (`FileManager.startDownloadingUbiquitousItem`, resource values) in the app, a fake in tests.
public protocol UbiquitousDownloading: Sendable {
    func downloadStatus(of package: URL) -> UbiquitousDownloadStatus
    /// Asks for the package and for everything in it that is not here.
    func startDownloading(_ package: URL) throws
    /// The state iCloud reports for the package and its jsonl, for the log line after each request.
    func downloadDetails(of package: URL) -> String
}

public extension UbiquitousDownloading {
    func downloadDetails(of _: URL) -> String { "no details" }
}

/// The system's downloads, through the data area (`DataArea.startDownloading`, which tests record) and the resource
/// values of the package and its jsonl. A `.fdconv` package is declared a package (`LSTypeIsPackage`, conforming to
/// `com.apple.package`), but iCloud may still keep one as a plain folder: the folder is then here while its files are
/// not, and asking for the folder alone may bring nothing. So every file in it that is not here is asked for too.
public struct DataAreaPackageDownloads: UbiquitousDownloading {
    public let area: any DataArea

    public init(area: any DataArea) { self.area = area }

    private struct ItemProbe {
        var status: DataAreaItemStatus
        var isDownloading: Bool
        var error: String?
    }

    /// Reads downloading status, active-transfer flag, and downloading error in ONE uncached `resourceValues` call
    /// (instead of separate status + error probes), preventing redundant VFS stat calls and ignoring sticky stale
    /// `ubiquitousItemDownloadingErrorKey` values while `ubiquitousItemIsDownloadingKey == true`.
    private static func probe(_ url: URL) throws -> ItemProbe {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            let values = try fresh.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemDownloadingErrorKey,
            ])
            guard values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .notDownloaded else {
                return ItemProbe(status: .downloaded, isDownloading: false, error: nil)
            }
            let isDownloading = values.ubiquitousItemIsDownloading == true
            // When iCloud is actively transferring the item right now, any error left in
            // `ubiquitousItemDownloadingErrorKey` is stale from an earlier failed attempt.
            let error = isDownloading ? nil : values.ubiquitousItemDownloadingError?.localizedDescription
            return ItemProbe(status: .notDownloaded, isDownloading: isDownloading, error: error)
        }
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(DataAreaItems.placeholderName(for: url.lastPathComponent), isDirectory: false)
        return ItemProbe(
            status: manager.fileExists(atPath: placeholder.path) ? .notDownloaded : .missing,
            isDownloading: false,
            error: nil,
        )
    }

    public func downloadStatus(of package: URL) -> UbiquitousDownloadStatus {
        let jsonl = ConversationPackage.jsonlURL(package: package)
        do {
            return try Self.withoutMaterializing {
                let pkg = try Self.probe(package)
                switch pkg.status {
                case .missing:
                    return UbiquitousDownloadStatus(item: .missing)
                case .notDownloaded:
                    return UbiquitousDownloadStatus(item: .notDownloaded, failure: pkg.error, isDownloading: pkg.isDownloading)
                case .downloaded:
                    let file = try Self.probe(jsonl)
                    guard file.status == .notDownloaded else {
                        return UbiquitousDownloadStatus(item: file.status)
                    }
                    return UbiquitousDownloadStatus(item: .notDownloaded, failure: file.error, isDownloading: file.isDownloading)
                }
            }
        } catch {
            return UbiquitousDownloadStatus(item: .notDownloaded, readError: ConversationDownloadRequester.describe(error))
        }
    }

    /// Asks for the package, then for each file in it that is not here. Throws when nothing could be asked for, or when
    /// the folder is here and its jsonl, the file it waits for, could not be; any other refusal is logged.
    public func startDownloading(_ package: URL) throws {
        var packageError: Error?
        do { try area.startDownloading(package) } catch { packageError = error }

        let jsonl = ConversationPackage.jsonlURL(package: package)
        var asked: [String] = []
        var jsonlError: Error?
        Self.withoutMaterializing {
            for file in Self.filesNotDownloaded(in: package) {
                do {
                    try area.startDownloading(file)
                    asked.append(file.lastPathComponent)
                } catch {
                    if file.standardizedFileURL == jsonl.standardizedFileURL { jsonlError = error }
                    Logger.database.errorFile("[Downloads] cannot request \(SyncLog.file(file.lastPathComponent)) in \(ConversationDownloadRequester.name(package)): \(error.logCode)")
                }
            }
        }
        if !asked.isEmpty {
            Logger.database.infoFile("[Downloads] also requested \(asked.count) file(s) in \(ConversationDownloadRequester.name(package)): \(asked.prefix(5).map(SyncLog.file).joined(separator: ", "))")
        }
        if let packageError {
            guard !asked.isEmpty else { throw packageError }
            Logger.database.errorFile("[Downloads] cannot request the folder \(ConversationDownloadRequester.name(package)), only files in it: \(packageError.logCode)")
        }
        if let jsonlError, DataAreaItems.status(of: package) == .downloaded { throw jsonlError }
    }

    public func downloadDetails(of package: URL) -> String {
        Self.withoutMaterializing {
            "package \(Self.details(of: package)); \(ConversationFileFormat.jsonlFileName) \(Self.details(of: ConversationPackage.jsonlURL(package: package)))"
        }
    }

    /// The files of a package that are not here, the jsonl first, placeholders under their real names. The jsonl is among
    /// them whenever the folder is here without it, listed or not. Empty while the package has no folder here.
    static func filesNotDownloaded(in package: URL) -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: package.path, isDirectory: &isDirectory), isDirectory.boolValue else { return [] }
        let jsonl = ConversationPackage.jsonlURL(package: package)
        let jsonlStandardized = jsonl.standardizedFileURL
        var files: [URL] = DataAreaItems.status(of: jsonl) == .downloaded ? [] : [jsonl]
        func collect(_ folder: URL) {
            let items: [DataAreaItem]
            do {
                items = try DataAreaItems.contents(of: folder)
            } catch {
                if DataAreaItems.isEvicted(error) {
                    files.append(folder)
                }
                return
            }
            for item in items {
                if item.status == .notDownloaded, item.url.standardizedFileURL != jsonlStandardized { files.append(item.url) }
                if item.isDirectory, item.status == .downloaded { collect(item.url) }
            }
        }
        collect(package)
        return files
    }

    /// `ubiquitousItemDownloadingErrorKey` of an item, read fresh (never from the URL's cached resource values); nil for
    /// one that is only a placeholder or currently downloading.
    static func downloadingError(of url: URL) throws -> String? {
        try probe(url).error
    }

    /// Downloading status, whether it is downloading, and the error of an item, for the log.
    private static func details(of url: URL) -> String {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let placeholder = url.deletingLastPathComponent().appendingPathComponent(DataAreaItems.placeholderName(for: url.lastPathComponent), isDirectory: false)
            return FileManager.default.fileExists(atPath: placeholder.path) ? "[placeholder]" : "[not listed here]"
        }
        var fresh = url
        fresh.removeAllCachedResourceValues()
        do {
            let values = try fresh.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey, .ubiquitousItemDownloadingErrorKey,
            ])
            guard values.isUbiquitousItem == true else { return "[not in iCloud]" }
            let status = values.ubiquitousItemDownloadingStatus?.rawValue.replacingOccurrences(of: "NSURLUbiquitousItemDownloadingStatus", with: "") ?? "unknown"
            let isDownloading = values.ubiquitousItemIsDownloading.map { $0 ? "yes" : "no" } ?? "unknown"
            let errorText = values.ubiquitousItemDownloadingError.map(\.logCode) ?? "none"
            return "[status \(status), downloading \(isDownloading), error \(errorText)]"
        } catch {
            return "[cannot read: \(error.logCode)]"
        }
    }

    /// Runs `body` with this thread kept from downloading a folder by looking into it: listing a folder whose contents
    /// are only in iCloud would otherwise wait for the network, and hold up every request behind it. Such a look fails
    /// at once instead.
    private static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        try DataAreaItems.withoutMaterializing(body)
    }
}

/// Lightweight shared `NWPathMonitor` that notifies active `ConversationDownloadRequester` instances whenever
/// connectivity recovers (offline -> online, or cellular/constrained -> Wi-Fi/wired/unconstrained) so backed-off
/// downloads retry immediately without polling.
final class DownloadNetworkMonitor: @unchecked Sendable {
    static let shared = DownloadNetworkMonitor()

    struct PathSnapshot: Equatable {
        var isSatisfied: Bool
        var isExpensiveOrConstrained: Bool
        var hasUnmeteredInterface: Bool
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let monitorQueue = DispatchQueue(label: "wiki.qaq.flowdown.icloud-downloads.network", qos: .utility)

    private struct State {
        var started = false
        var monitor: NWPathMonitor?
        var previous: PathSnapshot?
        var connection = UUID()
        var waiting: [Waiting] = []
    }

    private struct Waiting {
        var online: @Sendable () -> Void
        /// Nil once it was called.
        var offline: (@Sendable () -> Void)?
    }

    /// `isStarted`: a test says what the network does (`take`).
    init(isStarted: Bool = false) { lock.withLock { $0.started = isStarted } }

    /// False until the system has said so.
    var isOnline: Bool { lock.withLock { $0.previous?.isSatisfied ?? false } }

    /// Another one each time the network was gone, or may have been, and each time the app starts.
    var connection: UUID { lock.withLock { $0.connection } }

    func startNewConnection() { lock.withLock { $0.connection = UUID() } }

    /// Runs `online` once, as soon as there is a network, and `offline` before that if the system says that there is none.
    func whenOnline(_ online: @escaping @Sendable () -> Void, offline: @escaping @Sendable () -> Void) {
        let isOnline = lock.withLock { s -> Bool? in
            guard s.previous?.isSatisfied != true else { return true }
            s.waiting.append(Waiting(online: online, offline: s.previous == nil ? offline : nil))
            return s.previous?.isSatisfied
        }
        if isOnline == true { online() } else if isOnline == false { offline() }
        startIfNeeded()
    }

    func startIfNeeded() {
        let shouldStart = lock.withLock { s -> Bool in
            guard !s.started else { return false }
            s.started = true
            return true
        }
        guard shouldStart else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handle(path)
        }
        lock.withLock { $0.monitor = monitor }
        monitor.start(queue: monitorQueue)
    }

    private func handle(_ path: NWPath) {
        take(PathSnapshot(
            isSatisfied: path.status == .satisfied,
            isExpensiveOrConstrained: path.isExpensive || path.isConstrained,
            hasUnmeteredInterface: path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet),
        ))
    }

    func take(_ current: PathSnapshot) {
        let recovered = lock.withLock { s -> Bool in
            defer { s.previous = current }
            if !current.isSatisfied { s.connection = UUID() }
            guard let previous = s.previous, current.isSatisfied else { return false }
            if !previous.isSatisfied { return true }
            if previous.isExpensiveOrConstrained, !current.isExpensiveOrConstrained { return true }
            if !previous.hasUnmeteredInterface, current.hasUnmeteredInterface { return true }
            return false
        }
        let told = lock.withLock { s -> [@Sendable () -> Void] in
            if current.isSatisfied {
                defer { s.waiting = [] }
                return s.waiting.map(\.online)
            }
            defer { for index in s.waiting.indices { s.waiting[index].offline = nil } }
            return s.waiting.compactMap(\.offline)
        }
        told.forEach { $0() }
        if recovered {
            Logger.database.infoFile("[Downloads] network recovered; resetting download backoff and retrying")
            ConversationDownloadRequester.notifyAllNetworkAvailable()
        }
    }
}

/// Asks iCloud for the conversation packages that are not on this device (Ato 6193), with bounded concurrency,
/// per-item exponential backoff, global circuit-breaker backoff on repeated identical server/network errors,
/// deadline-driven timer scheduling (zero busy-spinning when idle or backed off), and immediate retry on network
/// recovery or explicit user open:
///
/// - **The opened conversation first** (`requestOpened`): asked for at once when explicitly opened (`force: true`), off
///   its conversation's queue (which may be busy with migration writes). While it stays away without arrival, retries
///   back off exponentially (`rerequestInterval` -> `maxRerequestInterval`, or `failureRetryInterval` ->
///   `maxFailureRetryInterval` on failure).
/// - **The rest in the background** (`enqueueBackground`, newest first, from index passes): at most `maxBackground` at
///   a time (`maxBackgroundWhileOpening` while an opened conversation is waited for). Failing items vacate their active
///   slot and sleep until their exponential backoff deadline. When `globalBackoffThreshold` consecutive requests fail
///   with the same error (e.g. `"你的设备未能连接服务器"`), the whole background queue pauses (`globalBackoffBaseInterval`
///   -> `globalBackoffMaxInterval`) and wakes only for a single half-open probe until iCloud recovers.
/// - **Deadline-driven scheduling**: never runs a fixed 2 s busy-loop when idle or backed off; sleeps directly until
///   the earliest due retry/check/rotation/expiry deadline.
///
/// Every request, failure and arrival is logged (`[Downloads]`). Nothing is ever deleted, rewritten or pinned: only
/// `startDownloadingUbiquitousItem` is called.
public final class ConversationDownloadRequester: @unchecked Sendable {
    /// Posted whenever network recovery triggers a retry so waiting sessions can wake immediately.
    public static let networkDidRecoverNotification = Notification.Name("wiki.qaq.flowdown.icloud-downloads.networkRecovered")

    public struct Configuration: Sendable {
        /// Maximum concurrent background downloads when no opened conversation is waiting.
        public var maxBackground = 4
        /// Maximum concurrent background downloads while an opened conversation is waiting.
        public var maxBackgroundWhileOpening = 3
        /// Base interval before re-requesting a still-undownloaded package with no error (doubles per attempt up to `maxRerequestInterval`).
        public var rerequestInterval: TimeInterval = 30
        /// Upper bound for per-item exponential backoff on non-failing stalled packages (5 minutes).
        public var maxRerequestInterval: TimeInterval = 300
        /// Base interval before retrying a package after its first failure (doubles per consecutive failure up to `maxFailureRetryInterval`).
        public var failureRetryInterval: TimeInterval = 15
        /// Upper bound for per-item exponential backoff after repeated failures (5 minutes).
        public var maxFailureRetryInterval: TimeInterval = 300
        /// Consecutive identical errors across requests that trip global queue backoff.
        public var globalBackoffThreshold = 3
        /// Initial global queue pause duration after repeated identical errors (doubles per failed probe up to `globalBackoffMaxInterval`).
        public var globalBackoffBaseInterval: TimeInterval = 30
        /// Upper bound for global queue pause duration (10 minutes).
        public var globalBackoffMaxInterval: TimeInterval = 600
        public var rotateAfter: TimeInterval = 120
        public var rotateAfterWhileOpening: TimeInterval = 45
        /// How long a package iCloud says it is downloading keeps its place while others wait: nothing tells a slow
        /// download from a stuck one.
        public var rotateActiveAfter: TimeInterval = 600
        /// This many looks in a row that could not read a package's state count as a failure of its download.
        public var readFailuresBeforeReport = 3
        /// Active-download check interval while at least one non-failing item is freshly in flight (never used when idle or backed off).
        public var tickInterval: TimeInterval = 5
        /// Slower check interval for non-failing items that have already stalled across multiple attempts.
        public var stalledPollInterval: TimeInterval = 30
        /// An opened conversation's priority lapses when its session stopped asking (closed while waiting).
        public var openedExpiry: TimeInterval = 120

        public init() {}
    }

    private struct Request {
        let url: URL
        var firstRequestedAt: Date
        var lastRequestedAt: Date
        var nextRetryAt: Date
        var attempts: Int
        /// The opened conversation's session asked last at this time (`requestOpened`).
        var lastTouchedAt: Date
        var conversationId: String?
        var isActivelyDownloading = false
    }

    private struct Waiting {
        let key: String
        let url: URL
        var attempts = 0
    }

    private struct ItemBackoff {
        var consecutiveFailures = 0
        var nextRetryAt: Date?
    }

    private struct GlobalBackoff {
        var lastErrorKey: String?
        var consecutiveSameErrorCount = 0
        var backoffLevel = 0
        var pausedUntil: Date?
    }

    private struct ScheduledTick {
        let id: UInt64
        let deadline: Date
        let work: DispatchWorkItem
    }

    private struct State {
        var opened: [String: Request] = [:]
        /// Not asked for yet, newest first (a package's path starts with its creation time).
        var pending: [Waiting] = []
        /// Asked for and rotated or backed off after failure: tried after ready `pending` packages once due.
        var rotated: [Waiting] = []
        var waitingKeys: Set<String> = []
        var inFlight: [String: Request] = [:]
        var failures: [String: String] = [:]
        /// The failures the metadata query reported last (`noteMetadataFailures`).
        var metadataFailures: [String: String] = [:]
        /// Per-item exponential backoff state (preserved across rotations until arrival or reset).
        var itemBackoff: [String: ItemBackoff] = [:]
        /// Queue-wide circuit breaker on repeated identical network/server errors.
        var globalBackoff = GlobalBackoff()
        /// Looks in a row that could not read a package's state.
        var readFailures: [String: Int] = [:]
        var scheduledTick: ScheduledTick?
        var nextScheduledTickId: UInt64 = 0
        var autoTickPaused = false
        var pendingQueueOperations = 0
        var cancelled = false
    }

    public let downloads: any UbiquitousDownloading
    public let configuration: Configuration
    private let now: @Sendable () -> Date
    private let autoTick: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Serializes the work (status reads and requests); never the main thread, never a conversation's queue.
    private let queue: DispatchQueue

    public init(
        downloads: any UbiquitousDownloading,
        configuration: Configuration = Configuration(),
        now: @escaping @Sendable () -> Date = { Date() },
        autoTick: Bool = true,
        label: String = "wiki.qaq.flowdown.icloud-downloads",
    ) {
        self.downloads = downloads
        self.configuration = configuration
        self.now = now
        self.autoTick = autoTick
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    deinit {
        let work = state.withLock { s -> DispatchWorkItem? in
            defer { s.scheduledTick = nil }
            return s.scheduledTick?.work
        }
        work?.cancel()
    }

    // MARK: Per Data Area

    /// The configuration of the requesters `forArea` makes (tests shorten the intervals).
    public nonisolated(unsafe) static var defaultConfiguration = Configuration()

    private static let registry = OSAllocatedUnfairLock<[String: ConversationDownloadRequester]>(initialState: [:])

    /// The requester of a data area: one per area, shared by the sessions that open its conversations and its index.
    public static func forArea(_ area: any DataArea) -> ConversationDownloadRequester {
        DownloadNetworkMonitor.shared.startIfNeeded()
        let key = area.rootURL.standardizedFileURL.path
        return registry.withLock { requesters in
            if let existing = requesters[key], let downloads = existing.downloads as? DataAreaPackageDownloads, downloads.area === area {
                return existing
            }
            requesters[key]?.cancelBackground()
            let made = ConversationDownloadRequester(
                downloads: DataAreaPackageDownloads(area: area),
                configuration: defaultConfiguration,
                label: "wiki.qaq.flowdown.icloud-downloads.\(area.identity)",
            )
            requesters[key] = made
            return made
        }
    }

    /// The requester of the data area a package is in; nil outside every data area.
    public static func forPackage(_ package: URL) -> ConversationDownloadRequester? {
        DataAreaRegistry.area(containing: package).map(forArea)
    }

    /// The already-created requester of `area`, if any (never instantiates one lazily).
    public static func existing(for area: any DataArea) -> ConversationDownloadRequester? {
        let key = area.rootURL.standardizedFileURL.path
        return registry.withLock { requesters in
            guard let existing = requesters[key],
                  let downloads = existing.downloads as? DataAreaPackageDownloads,
                  downloads.area === area
            else { return nil }
            return existing
        }
    }

    /// Pauses or resumes deadline-driven auto-tick scheduling across all registered data-area requesters.
    /// Used while the app is suspended/woken for background tasks so foreground retries never wake in background.
    public static func setAllBackgroundAutoTickPaused(_ paused: Bool) {
        let snapshot = registry.withLock { Array($0.values) }
        for requester in snapshot {
            requester.setBackgroundAutoTickPaused(paused)
        }
    }

    /// Resets backoff and immediately retries downloads across every active data-area requester (called by
    /// `DownloadNetworkMonitor` on connectivity recovery, and available to tests).
    public static func notifyAllNetworkAvailable() {
        let requesters = registry.withLock { Array($0.values) }
        for requester in requesters {
            requester.notifyNetworkAvailable()
        }
        NotificationCenter.default.post(name: networkDidRecoverNotification, object: nil)
    }

    // MARK: The Opened Conversation

    /// The opened conversation's package (priority): asked for now when it is not here and due (`force` clears its
    /// backoff and stale metadata error and asks immediately, used when the user explicitly opens/taps a conversation).
    /// Returns where it stands, with iCloud's failure if any.
    @discardableResult
    public func requestOpened(_ package: URL, conversationId: String? = nil, force: Bool = false) -> UbiquitousDownloadStatus {
        queue.sync { requestOpenedOnQueue(package, conversationId: conversationId, force: force, touch: true) }
    }

    /// `requestOpened` without waiting for it (from the main thread when a conversation is opened).
    /// Pass `force: true` for explicit user opens so backoff resets immediately.
    public func requestOpenedSoon(_ package: URL, conversationId: String? = nil, force: Bool = false) {
        enqueueOnQueue { [self] in _ = requestOpenedOnQueue(package, conversationId: conversationId, force: force, touch: true) }
    }

    /// The opened conversation is open (or its session closed): it no longer holds the background back.
    public func openedDidFinish(_ package: URL) {
        let key = Self.key(package)
        state.withLock { s in
            _ = s.opened.removeValue(forKey: key)
            Self.removeFromWaitingLocked(&s, key: key)
            s.itemBackoff.removeValue(forKey: key)
        }
        enqueueOnQueue { [self] in pumpOnQueue() }
    }

    /// Resets global and per-item backoff on connectivity recovery and immediately triggers due retries when work exists
    /// (unless auto-tick is paused while in background, in which case foreground resume immediately reschedules due work).
    public func notifyNetworkAvailable() {
        let shouldTick = state.withLock { s -> Bool in
            s.globalBackoff = GlobalBackoff()
            s.itemBackoff.removeAll()
            s.metadataFailures.removeAll()
            let at = now()
            for key in s.opened.keys {
                s.opened[key]?.nextRetryAt = at
            }
            for key in s.inFlight.keys {
                s.inFlight[key]?.nextRetryAt = at
            }
            guard !s.autoTickPaused else { return false }
            return !s.opened.isEmpty || !s.inFlight.isEmpty || (!s.waitingKeys.isEmpty && !s.cancelled)
        }
        guard shouldTick else { return }
        enqueueOnQueue { [self] in tickOnQueue() }
    }

    /// Seconds until the next scheduled retry for `package`, or `nil` when none is backed off (used by `FDConvSession`
    /// to avoid polling every 10 s while backed off, and by tests).
    public func nextRetryDelay(for package: URL) -> TimeInterval? {
        let key = Self.key(package)
        let at = now()
        return state.withLock { s -> TimeInterval? in
            var target = s.itemBackoff[key]?.nextRetryAt ?? s.opened[key]?.nextRetryAt
            if let paused = s.globalBackoff.pausedUntil, paused > at, s.failures[key] != nil {
                target = target.map { max($0, paused) } ?? paused
            }
            guard let target else { return nil }
            return max(0, target.timeIntervalSince(at))
        }
    }

    /// Next deadline when the internal timer would wake up, or `nil` when completely idle (zero wakeups).
    public func nextWakeupDate(at date: Date? = nil) -> Date? {
        let at = date ?? now()
        return state.withLock { Self.computeNextWakeupDate(state: $0, configuration: configuration, at: at) }
    }

    /// Current global queue pause deadline, if global backoff is active (diagnostics & tests).
    public var globalPausedUntil: Date? {
        state.withLock { $0.globalBackoff.pausedUntil }
    }

    /// Current global backoff escalation level (0 when healthy; diagnostics & tests).
    public var globalBackoffLevel: Int {
        state.withLock { $0.globalBackoff.backoffLevel }
    }

    /// - Parameter touch: the session asked (it still waits); the requester's own looks do not keep the priority alive.
    private func requestOpenedOnQueue(_ package: URL, conversationId: String?, force: Bool, touch: Bool) -> UbiquitousDownloadStatus {
        let key = Self.key(package)
        let at = now()
        if force {
            state.withLock { s in
                s.itemBackoff.removeValue(forKey: key)
                s.metadataFailures.removeValue(forKey: key)
            }
        }
        var status = look(at: package)
        guard status.item == .notDownloaded else {
            clearFailure(for: key)
            let was = state.withLock { s -> Request? in
                s.itemBackoff.removeValue(forKey: key)
                _ = s.inFlight.removeValue(forKey: key)
                Self.removeFromWaitingLocked(&s, key: key)
                if status.item == .downloaded { s.globalBackoff = GlobalBackoff() }
                return s.opened.removeValue(forKey: key)
            }
            if was != nil, status.item == .downloaded {
                Logger.database.infoFile("[Downloads] opened conversation \(conversationId.map(SyncLog.id) ?? "-") arrived: \(Self.name(package))")
            }
            scheduleTickIfNeeded(at: at)
            return status
        }

        // Active transfer in progress: clear stale errors and do not re-hammer unless explicitly forced.
        if status.isDownloading, !force {
            clearFailure(for: key)
            state.withLock { s in
                s.itemBackoff.removeValue(forKey: key)
                s.globalBackoff = GlobalBackoff()
                _ = s.inFlight.removeValue(forKey: key)
                Self.removeFromWaitingLocked(&s, key: key)
                if var req = s.opened[key] {
                    if touch { req.lastTouchedAt = at }
                    req.isActivelyDownloading = true
                    s.opened[key] = req
                } else {
                    s.opened[key] = Request(
                        url: package,
                        firstRequestedAt: at,
                        lastRequestedAt: at,
                        nextRetryAt: at.addingTimeInterval(configuration.rerequestInterval),
                        attempts: 1,
                        lastTouchedAt: at,
                        conversationId: conversationId,
                        isActivelyDownloading: true,
                    )
                }
            }
            status.failure = nil
            scheduleTickIfNeeded(at: at)
            return status
        }

        let (previous, itemBackoff, lastFailure, globalPausedUntil, globalErrorKey) = state.withLock { s -> (Request?, ItemBackoff?, String?, Date?, String?) in
            if touch { s.opened[key]?.lastTouchedAt = at }
            return (s.opened[key], s.itemBackoff[key], s.failures[key], s.globalBackoff.pausedUntil, s.globalBackoff.lastErrorKey)
        }

        if let failure = status.failure, noteFailure(failure, for: key) {
            Logger.database.errorFile("[Downloads] iCloud could not download opened conversation \(conversationId.map(SyncLog.id) ?? "-") (\(Self.name(package))): \(downloads.downloadDetails(of: package)); backing off")
        }

        // If a brand-new failure appeared on a previously healthy opened request, pull nextRetryAt in to the initial
        // failureRetryInterval (subsequent failures double exponentially).
        var effectiveNextRetryAt = itemBackoff?.nextRetryAt ?? previous?.nextRetryAt
        if let observedFailure = status.failure, let previous, (itemBackoff?.consecutiveFailures ?? 0) == 0 {
            let initialFailureRetry = previous.lastRequestedAt.addingTimeInterval(configuration.failureRetryInterval)
            effectiveNextRetryAt = effectiveNextRetryAt.map { min($0, initialFailureRetry) } ?? initialFailureRetry
            state.withLock { s in
                s.itemBackoff[key] = ItemBackoff(consecutiveFailures: 1, nextRetryAt: effectiveNextRetryAt)
                _ = Self.recordGlobalFailureLocked(&s, error: observedFailure, configuration: configuration, at: at)
            }
        }

        let effectiveFailureForGate = status.failure ?? lastFailure
        if !force, let effectiveFailureForGate, let paused = globalPausedUntil, paused > at,
           globalErrorKey == nil || globalErrorKey == Self.normalizeErrorKey(effectiveFailureForGate)
        {
            effectiveNextRetryAt = effectiveNextRetryAt.map { max($0, paused) } ?? paused
        }

        let due = force || previous == nil || (effectiveNextRetryAt.map { at >= $0 } ?? true)
        var failure = status.failure
        if due {
            let attempt = (previous?.attempts ?? 0) + 1
            Logger.database.infoFile("[Downloads] requesting opened conversation \(conversationId.map(SyncLog.id) ?? "-") (\(Self.name(package))) from iCloud, attempt \(attempt)")
            var threwError = false
            do {
                try downloads.startDownloading(package)
                logRequested(package, attempt: attempt, accepted: true)
            } catch {
                threwError = true
                let reason = Self.describe(error)
                logRequested(package, attempt: attempt, accepted: false)
                Logger.database.errorFile("[Downloads] cannot request opened conversation \(conversationId.map(SyncLog.id) ?? "-") (\(Self.name(package))): \(error.logCode)")
                failure = failure ?? reason
            }

            let nextRetry: Date
            if let activeFailure = failure {
                let (delay, trippedGlobal) = state.withLock { s -> (TimeInterval, TimeInterval?) in
                    var bo = s.itemBackoff[key] ?? ItemBackoff()
                    // Avoid double-counting when the initial failure was already recorded on this exact call.
                    if bo.consecutiveFailures == 0 || threwError || previous != nil {
                        bo.consecutiveFailures += 1
                    }
                    let d = Self.exponentialDelay(
                        base: configuration.failureRetryInterval,
                        cap: configuration.maxFailureRetryInterval,
                        exponent: bo.consecutiveFailures - 1,
                    )
                    bo.nextRetryAt = at.addingTimeInterval(d)
                    s.itemBackoff[key] = bo
                    let tripped = Self.recordGlobalFailureLocked(&s, error: activeFailure, configuration: configuration, at: at)
                    return (d, tripped)
                }
                if let trippedGlobal {
                    Logger.database.errorFile("[Downloads] pausing background downloads for \(Int(trippedGlobal)) s after repeated identical error")
                }
                nextRetry = at.addingTimeInterval(delay)
            } else {
                let delay = Self.exponentialDelay(
                    base: configuration.rerequestInterval,
                    cap: configuration.maxRerequestInterval,
                    exponent: attempt - 1,
                )
                nextRetry = at.addingTimeInterval(delay)
                state.withLock { s in
                    s.itemBackoff[key] = ItemBackoff(consecutiveFailures: 0, nextRetryAt: nextRetry)
                }
            }

            state.withLock { s in
                _ = s.inFlight.removeValue(forKey: key)
                Self.removeFromWaitingLocked(&s, key: key)
                s.opened[key] = Request(
                    url: package,
                    firstRequestedAt: previous?.firstRequestedAt ?? at,
                    lastRequestedAt: at,
                    nextRetryAt: nextRetry,
                    attempts: attempt,
                    lastTouchedAt: touch ? at : (previous?.lastTouchedAt ?? at),
                    conversationId: conversationId ?? previous?.conversationId,
                    isActivelyDownloading: false,
                )
            }
        } else if failure == nil {
            // Not asked again yet: the failure of the last request stands until the next one.
            failure = lastFailure
        }

        if let failure { _ = noteFailure(failure, for: key) } else { clearFailure(for: key) }
        status.failure = failure
        scheduleTickIfNeeded(at: at)
        return status
    }

    // MARK: The Background

    /// Packages not on this device, newest first: asked for in the background, a few at a time. Packages already waiting
    /// or asked for keep their place; new ones go in among those not asked for yet, by date.
    public func enqueueBackground(_ packages: [URL]) {
        guard !packages.isEmpty else { return }
        let added = state.withLock { s -> Int in
            s.cancelled = false
            var added = 0
            let mustMerge = !s.pending.isEmpty
            for url in packages {
                let key = Self.key(url)
                guard s.inFlight[key] == nil, s.opened[key] == nil, s.waitingKeys.insert(key).inserted else { continue }
                s.pending.append(Waiting(key: key, url: url))
                added += 1
            }
            if mustMerge, added > 0 { s.pending.sort { $0.key > $1.key } }
            return added
        }
        guard added > 0 else { return }
        enqueueOnQueue { [self] in pumpOnQueue() }
    }

    /// Stops asking for packages in the background (the index stopped); the opened conversation is still asked for.
    public func cancelBackground() {
        let cancelWork: DispatchWorkItem? = state.withLock { s in
            s.cancelled = true
            s.pending.removeAll()
            s.rotated.removeAll()
            s.waitingKeys.removeAll()
            s.inFlight.removeAll()
            if s.opened.isEmpty {
                defer { s.scheduledTick = nil }
                return s.scheduledTick?.work
            }
            return nil
        }
        cancelWork?.cancel()
    }

    /// Looks at every package asked for: frees the place of those that arrived, asks again for those due, and
    /// asks for the next ones. Driven by deadline-based scheduling in production; tests call it directly.
    public func tick() {
        queue.sync { tickOnQueue() }
    }

    /// Waits for the work handed over so far (tests).
    public func waitUntilIdle() {
        queue.sync {}
    }

    /// Awaits all currently queued download-request operations without blocking the caller's thread.
    public func waitUntilIdleAsync() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// Whether explicit download-request work is currently queued or executing on the requester queue
    /// (excludes delayed future auto-tick timers).
    public var hasQueuedWork: Bool {
        state.withLock { $0.pendingQueueOperations > 0 }
    }

    /// Pauses or resumes deadline-driven auto-tick scheduling. Pausing immediately cancels any scheduled future
    /// timer so backgrounded apps incur zero idle wakeups; resuming reschedules any due work cleanly.
    public func setBackgroundAutoTickPaused(_ paused: Bool) {
        let (cancelWork, shouldReschedule) = state.withLock { s -> (DispatchWorkItem?, Bool) in
            guard s.autoTickPaused != paused else { return (nil, false) }
            s.autoTickPaused = paused
            if paused {
                let old = s.scheduledTick?.work
                s.scheduledTick = nil
                return (old, false)
            }
            return (nil, true)
        }
        cancelWork?.cancel()
        if shouldReschedule {
            scheduleTickIfNeeded()
        }
    }

    private func enqueueOnQueue(_ work: @escaping @Sendable () -> Void) {
        state.withLock { $0.pendingQueueOperations += 1 }
        queue.async { [self] in
            defer { state.withLock { $0.pendingQueueOperations = max(0, $0.pendingQueueOperations - 1) } }
            work()
        }
    }

    // MARK: Failures of the Metadata Query

    /// The download errors iCloud reports through the metadata query (`NSMetadataUbiquitousItemDownloadingErrorKey`), by
    /// package: all of them, on every update of the query. Batch-applied and summarized in logs so hundreds of identical
    /// errors never cause a logging or main-thread notification storm.
    public func noteMetadataFailures(_ reported: [URL: String]) {
        let at = now()
        let next = Dictionary(reported.map { (Self.key($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        let (changed, cleared, batchUpdates, trippedGlobal) = state.withLock { s -> ([String: String], [String], [String: String?], (TimeInterval, String)?) in
            let previous = s.metadataFailures
            s.metadataFailures = next
            let changed = next.filter { previous[$0.key] != $0.value }
            let cleared = previous.filter { next[$0.key] == nil && s.failures[$0.key] == $0.value }.map(\.key)
            var updates: [String: String?] = [:]
            var errorCounts: [String: (count: Int, sample: String)] = [:]

            for (key, failure) in changed {
                if s.failures[key] != failure {
                    s.failures[key] = failure
                    updates[key] = failure
                }
                let errKey = Self.normalizeErrorKey(failure)
                errorCounts[errKey, default: (0, failure)].count += 1
            }
            for key in cleared {
                if s.failures.removeValue(forKey: key) != nil {
                    updates[key] = nil as String?
                }
                s.itemBackoff.removeValue(forKey: key)
            }

            // If a single metadata batch newly reports >= globalBackoffThreshold identical errors and we are not
            // already paused, engage global backoff once instead of hammering through the queue first.
            var tripped: (TimeInterval, String)?
            if let dominant = errorCounts.values.max(by: { $0.count < $1.count }),
               dominant.count >= configuration.globalBackoffThreshold,
               s.globalBackoff.pausedUntil.map({ $0 <= at }) ?? true
            {
                s.globalBackoff.lastErrorKey = Self.normalizeErrorKey(dominant.sample)
                s.globalBackoff.consecutiveSameErrorCount = configuration.globalBackoffThreshold
                if let delay = Self.tripGlobalBackoffLocked(&s, configuration: configuration, at: at) {
                    tripped = (delay, dominant.sample)
                }
            }
            return (changed, cleared, updates, tripped)
        }

        if !changed.isEmpty {
            let sorted = changed.sorted { $0.key < $1.key }
            for (key, _) in sorted.prefix(3) {
                Logger.database.errorFile("[Downloads] iCloud listing reports a download error for \(Self.name(URL(fileURLWithPath: key))): \(downloads.downloadDetails(of: URL(fileURLWithPath: key)))")
            }
            if sorted.count > 3 {
                Logger.database.errorFile("[Downloads] iCloud listing reports download errors for \(sorted.count - 3) additional package(s)")
            }
        }
        if let (delay, _) = trippedGlobal {
            Logger.database.errorFile("[Downloads] pausing background downloads for \(Int(delay)) s after listing reported repeated error")
        }
        if !batchUpdates.isEmpty {
            notifyFailuresBatch(batchUpdates)
        }
        if !cleared.isEmpty || trippedGlobal != nil {
            scheduleTickIfNeeded(at: at)
        }
    }

    // MARK: Looking

    /// The failure iCloud reported for a package, if any (main thread or any other).
    public func lastFailure(for package: URL) -> String? {
        state.withLock { $0.failures[Self.key(package)] }
    }

    /// The packages asked for in the background and not here yet (tests, diagnostics).
    public var backgroundInFlight: [URL] {
        state.withLock { $0.inFlight.values.map(\.url).sorted { $0.path < $1.path } }
    }

    /// The packages waiting for their turn (tests, diagnostics).
    public var backgroundPending: [URL] {
        state.withLock { ($0.pending + $0.rotated).map(\.url) }
    }

    // MARK: Internals

    /// Where a package stands now: its own state, with the failure the metadata query reported for it (unless iCloud is
    /// actively downloading it right now), or the read error once its state could not be read `readFailuresBeforeReport`
    /// times in a row.
    private func look(at package: URL) -> UbiquitousDownloadStatus {
        let key = Self.key(package)
        var status = downloads.downloadStatus(of: package)
        let (readFailures, metadataFailure) = state.withLock { s -> (Int, String?) in
            if status.readError != nil { s.readFailures[key, default: 0] += 1 } else { s.readFailures[key] = nil }
            if status.item != .notDownloaded || status.isDownloading {
                s.metadataFailures[key] = nil
                return (s.readFailures[key] ?? 0, nil)
            }
            return (s.readFailures[key] ?? 0, s.metadataFailures[key])
        }
        if !status.isDownloading {
            status.failure = status.failure ?? metadataFailure
        }
        if let readError = status.readError {
            if readFailures == 1 || readFailures == configuration.readFailuresBeforeReport {
                Logger.database.errorFile("[Downloads] cannot read the download state of \(Self.name(package)), \(readFailures) time(s) in a row: \(downloads.downloadDetails(of: package))")
            }
            if readFailures >= configuration.readFailuresBeforeReport { status.failure = status.failure ?? readError }
        }
        return status
    }

    /// One line after each request: whether iCloud took it, and the state of the package and its jsonl right after.
    private func logRequested(_ package: URL, attempt: Int, accepted: Bool) {
        Logger.database.infoFile("[Downloads] request \(accepted ? "accepted" : "refused") for \(Self.name(package)), attempt \(attempt): \(downloads.downloadDetails(of: package))")
    }

    private func tickOnQueue(scheduledTickId: UInt64? = nil) {
        let at = now()
        let (shouldSkip, cancelWork, opened, inFlight) = state.withLock { s -> (Bool, DispatchWorkItem?, [Request], [Request]) in
            if let scheduledTickId {
                guard !s.autoTickPaused, s.scheduledTick?.id == scheduledTickId else {
                    return (true, nil, [], [])
                }
                s.scheduledTick = nil
                return (false, nil, Array(s.opened.values), Array(s.inFlight.values))
            }
            let old = s.scheduledTick?.work
            s.scheduledTick = nil
            return (false, old, Array(s.opened.values), Array(s.inFlight.values))
        }
        cancelWork?.cancel()
        guard !shouldSkip else { return }
        for request in opened {
            let key = Self.key(request.url)
            if at.timeIntervalSince(request.lastTouchedAt) >= configuration.openedExpiry {
                state.withLock { s in
                    _ = s.opened.removeValue(forKey: key)
                    if !s.cancelled, s.inFlight[key] == nil, s.waitingKeys.insert(key).inserted {
                        s.rotated.append(Waiting(key: key, url: request.url, attempts: request.attempts))
                    }
                }
                continue
            }
            _ = requestOpenedOnQueue(request.url, conversationId: request.conversationId, force: false, touch: false)
        }
        for request in inFlight {
            lookAtBackground(request, at: at)
        }
        pumpOnQueue(at: at)
    }

    private func lookAtBackground(_ request: Request, at: Date) {
        let key = Self.key(request.url)
        let status = look(at: request.url)
        switch status.item {
        case .downloaded, .missing:
            state.withLock { s in
                _ = s.inFlight.removeValue(forKey: key)
                s.itemBackoff.removeValue(forKey: key)
                if status.item == .downloaded {
                    s.globalBackoff = GlobalBackoff()
                }
            }
            clearFailure(for: key)
            if status.item == .downloaded {
                Logger.database.infoFile("[Downloads] \(Self.name(request.url)) arrived from iCloud")
            }
        case .notDownloaded:
            if status.isDownloading {
                // Active transfer underway: clear stale failure & reset global backoff; do not re-request.
                clearFailure(for: key)
                state.withLock { s in
                    s.itemBackoff.removeValue(forKey: key)
                    s.globalBackoff = GlobalBackoff()
                    s.inFlight[key]?.isActivelyDownloading = true
                    guard at.timeIntervalSince(request.firstRequestedAt) >= configuration.rotateActiveAfter, !s.waitingKeys.isEmpty,
                          s.inFlight.removeValue(forKey: key) != nil
                    else { return }
                    if s.waitingKeys.insert(key).inserted {
                        s.rotated.append(Waiting(key: key, url: request.url, attempts: request.attempts))
                    }
                }
                return
            }

            if let failure = status.failure {
                if noteFailure(failure, for: key) {
                    Logger.database.errorFile("[Downloads] iCloud could not download \(Self.name(request.url)): \(downloads.downloadDetails(of: request.url)); backing off")
                }
                let trippedGlobal = state.withLock { s -> TimeInterval? in
                    var bo = s.itemBackoff[key] ?? ItemBackoff()
                    bo.consecutiveFailures += 1
                    let delay = Self.exponentialDelay(
                        base: configuration.failureRetryInterval,
                        cap: configuration.maxFailureRetryInterval,
                        exponent: bo.consecutiveFailures - 1,
                    )
                    bo.nextRetryAt = at.addingTimeInterval(delay)
                    s.itemBackoff[key] = bo
                    let tripped = Self.recordGlobalFailureLocked(&s, error: failure, configuration: configuration, at: at)
                    // Vacate active slot so backed-off failing items do not spin inFlight or starve healthy packages.
                    if s.inFlight.removeValue(forKey: key) != nil, !s.cancelled {
                        if s.waitingKeys.insert(key).inserted {
                            s.rotated.append(Waiting(key: key, url: request.url, attempts: request.attempts))
                        }
                    }
                    return tripped
                }
                if let trippedGlobal {
                    Logger.database.errorFile("[Downloads] pausing background downloads for \(Int(trippedGlobal)) s after repeated identical error")
                }
                return
            }

            let rotateAfter = state.withLock { $0.opened.isEmpty } ? configuration.rotateAfter : configuration.rotateAfterWhileOpening
            if at.timeIntervalSince(request.firstRequestedAt) >= rotateAfter {
                // Still away after a while: back to the end of the line, preserving attempts/backoff.
                let rotated = state.withLock { s -> Bool in
                    guard !s.waitingKeys.isEmpty, s.inFlight.removeValue(forKey: key) != nil else { return false }
                    if s.waitingKeys.insert(key).inserted {
                        s.rotated.append(Waiting(key: key, url: request.url, attempts: request.attempts))
                    }
                    return true
                }
                if rotated { return }
            }

            if at >= request.nextRetryAt {
                let nextAttempt = request.attempts + 1
                let failed = askBackground(request.url, key: key, attempt: nextAttempt, preLookFailure: nil, at: at)
                if !failed {
                    let delay = Self.exponentialDelay(
                        base: configuration.rerequestInterval,
                        cap: configuration.maxRerequestInterval,
                        exponent: nextAttempt - 1,
                    )
                    let nextRetryAt = at.addingTimeInterval(delay)
                    state.withLock { s in
                        s.inFlight[key]?.lastRequestedAt = at
                        s.inFlight[key]?.attempts = nextAttempt
                        s.inFlight[key]?.nextRetryAt = nextRetryAt
                        s.inFlight[key]?.isActivelyDownloading = false
                        s.itemBackoff[key] = ItemBackoff(consecutiveFailures: 0, nextRetryAt: nextRetryAt)
                    }
                }
            }
        }
    }

    /// Asks for the next ready packages in line while there is room and global backoff is not paused.
    private func pumpOnQueue(at: Date? = nil) {
        let currentNow = at ?? now()
        while true {
            let next = state.withLock { s -> Waiting? in
                guard !s.cancelled else { return nil }
                if let pausedUntil = s.globalBackoff.pausedUntil, pausedUntil > currentNow {
                    return nil
                }
                let limit: Int
                if s.globalBackoff.backoffLevel > 0 {
                    // Half-open circuit breaker: allow only 1 single probe until recovery is proven.
                    limit = 1
                } else {
                    limit = s.opened.isEmpty ? configuration.maxBackground : configuration.maxBackgroundWhileOpening
                }
                guard s.inFlight.count < limit, !s.waitingKeys.isEmpty else { return nil }

                if let idx = s.pending.firstIndex(where: { Self.isReady($0.key, state: s, at: currentNow) }) {
                    let item = s.pending.remove(at: idx)
                    s.waitingKeys.remove(item.key)
                    return item
                }
                if let idx = s.rotated.firstIndex(where: { Self.isReady($0.key, state: s, at: currentNow) }) {
                    let item = s.rotated.remove(at: idx)
                    s.waitingKeys.remove(item.key)
                    return item
                }
                return nil
            }
            guard let next else { break }
            let status = look(at: next.url)
            guard status.item == .notDownloaded else {
                clearFailure(for: next.key)
                state.withLock { s in
                    s.itemBackoff.removeValue(forKey: next.key)
                    if status.item == .downloaded { s.globalBackoff = GlobalBackoff() }
                }
                continue
            }

            let timestamp = now()
            if status.isDownloading {
                clearFailure(for: next.key)
                state.withLock { s in
                    s.itemBackoff.removeValue(forKey: next.key)
                    s.globalBackoff = GlobalBackoff()
                    guard !s.cancelled, s.opened[next.key] == nil, s.inFlight[next.key] == nil else { return }
                    s.inFlight[next.key] = Request(
                        url: next.url,
                        firstRequestedAt: timestamp,
                        lastRequestedAt: timestamp,
                        nextRetryAt: timestamp.addingTimeInterval(configuration.rerequestInterval),
                        attempts: max(1, next.attempts),
                        lastTouchedAt: timestamp,
                        conversationId: nil,
                        isActivelyDownloading: true,
                    )
                }
                continue
            }

            let attempt = next.attempts + 1
            let initialRetryDelay = Self.exponentialDelay(
                base: configuration.rerequestInterval,
                cap: configuration.maxRerequestInterval,
                exponent: attempt - 1,
            )
            let placed = state.withLock { s -> Bool in
                guard !s.cancelled, s.opened[next.key] == nil, s.inFlight[next.key] == nil else { return false }
                s.inFlight[next.key] = Request(
                    url: next.url,
                    firstRequestedAt: timestamp,
                    lastRequestedAt: timestamp,
                    nextRetryAt: timestamp.addingTimeInterval(initialRetryDelay),
                    attempts: attempt,
                    lastTouchedAt: timestamp,
                    conversationId: nil,
                    isActivelyDownloading: false,
                )
                return true
            }
            guard placed else { continue }
            _ = askBackground(next.url, key: next.key, attempt: attempt, preLookFailure: status.failure, at: timestamp)
        }
        scheduleTickIfNeeded(at: now())
    }

    /// Issues one background download request. Returns `true` if the attempt failed (item is backed off and moved out of
    /// `inFlight`), or `false` if accepted cleanly without an active error.
    @discardableResult
    private func askBackground(_ url: URL, key: String, attempt: Int, preLookFailure: String?, at: Date) -> Bool {
        Logger.database.infoFile("[Downloads] requesting \(Self.name(url)) from iCloud in the background, attempt \(attempt)")
        var failure = preLookFailure
        do {
            try downloads.startDownloading(url)
            logRequested(url, attempt: attempt, accepted: true)
        } catch {
            let reason = Self.describe(error)
            logRequested(url, attempt: attempt, accepted: false)
            Logger.database.errorFile("[Downloads] cannot request \(Self.name(url)): \(error.logCode)")
            failure = failure ?? reason
        }

        if let failure {
            _ = noteFailure(failure, for: key)
            let trippedGlobal = state.withLock { s -> TimeInterval? in
                var bo = s.itemBackoff[key] ?? ItemBackoff()
                bo.consecutiveFailures += 1
                let delay = Self.exponentialDelay(
                    base: configuration.failureRetryInterval,
                    cap: configuration.maxFailureRetryInterval,
                    exponent: bo.consecutiveFailures - 1,
                )
                bo.nextRetryAt = at.addingTimeInterval(delay)
                s.itemBackoff[key] = bo
                let tripped = Self.recordGlobalFailureLocked(&s, error: failure, configuration: configuration, at: at)
                if s.inFlight.removeValue(forKey: key) != nil, !s.cancelled {
                    if s.waitingKeys.insert(key).inserted {
                        s.rotated.append(Waiting(key: key, url: url, attempts: attempt))
                    }
                }
                return tripped
            }
            if let trippedGlobal {
                Logger.database.errorFile("[Downloads] pausing background downloads for \(Int(trippedGlobal)) s after repeated identical error")
            }
            return true
        } else {
            clearFailure(for: key)
            return false
        }
    }

    // MARK: Backoff Math & Deadline Scheduling

    private static func removeFromWaitingLocked(_ s: inout State, key: String) {
        guard s.waitingKeys.remove(key) != nil else { return }
        s.pending.removeAll { $0.key == key }
        s.rotated.removeAll { $0.key == key }
    }

    private static func isReady(_ key: String, state s: State, at: Date) -> Bool {
        guard let nextRetryAt = s.itemBackoff[key]?.nextRetryAt else { return true }
        return at >= nextRetryAt
    }

    static func exponentialDelay(base: TimeInterval, cap: TimeInterval, exponent: Int) -> TimeInterval {
        guard base > 0 else { return 0 }
        let clampedCap = max(base, cap)
        let shift = max(0, min(exponent, 20))
        let multiplier = Double(1 << shift)
        return min(base * multiplier, clampedCap)
    }

    /// Records a failure toward global queue backoff. Returns the new pause duration if global backoff tripped/escalated.
    private static func recordGlobalFailureLocked(
        _ s: inout State,
        error: String,
        configuration: Configuration,
        at: Date,
    ) -> TimeInterval? {
        // Already paused in the current backoff window: do not double-escalate from concurrent in-flight errors.
        if let paused = s.globalBackoff.pausedUntil, paused > at {
            return nil
        }
        let errorKey = normalizeErrorKey(error)
        if s.globalBackoff.backoffLevel > 0 {
            // Half-open probe failed: escalate immediately.
            s.globalBackoff.lastErrorKey = errorKey
            return tripGlobalBackoffLocked(&s, configuration: configuration, at: at)
        }
        if s.globalBackoff.lastErrorKey == errorKey {
            s.globalBackoff.consecutiveSameErrorCount += 1
        } else {
            s.globalBackoff.lastErrorKey = errorKey
            s.globalBackoff.consecutiveSameErrorCount = 1
        }
        guard s.globalBackoff.consecutiveSameErrorCount >= max(1, configuration.globalBackoffThreshold) else {
            return nil
        }
        return tripGlobalBackoffLocked(&s, configuration: configuration, at: at)
    }

    private static func tripGlobalBackoffLocked(
        _ s: inout State,
        configuration: Configuration,
        at: Date,
    ) -> TimeInterval? {
        s.globalBackoff.backoffLevel += 1
        s.globalBackoff.consecutiveSameErrorCount = 0
        let delay = exponentialDelay(
            base: configuration.globalBackoffBaseInterval,
            cap: configuration.globalBackoffMaxInterval,
            exponent: s.globalBackoff.backoffLevel - 1,
        )
        s.globalBackoff.pausedUntil = at.addingTimeInterval(delay)
        return delay
    }

    private static func computeNextWakeupDate(state s: State, configuration: Configuration, at: Date) -> Date? {
        guard !s.autoTickPaused else { return nil }
        let hasWaiting = !s.cancelled && !s.waitingKeys.isEmpty
        guard !s.opened.isEmpty || !s.inFlight.isEmpty || hasWaiting else { return nil }

        var earliest: Date?
        func consider(_ date: Date) {
            if let current = earliest {
                if date < current { earliest = date }
            } else {
                earliest = date
            }
        }

        for (key, request) in s.opened {
            let expiry = request.lastTouchedAt.addingTimeInterval(configuration.openedExpiry)
            let isFailing = s.failures[key] != nil || (s.itemBackoff[key]?.consecutiveFailures ?? 0) > 0
            if isFailing {
                var retryAt = s.itemBackoff[key]?.nextRetryAt ?? request.nextRetryAt
                if let paused = s.globalBackoff.pausedUntil, paused > at,
                   let f = s.failures[key],
                   s.globalBackoff.lastErrorKey == nil || s.globalBackoff.lastErrorKey == normalizeErrorKey(f)
                {
                    retryAt = max(retryAt, paused)
                }
                consider(min(retryAt, expiry))
            } else if request.isActivelyDownloading {
                // Its retry is not due while iCloud downloads it, and may have passed long ago.
                consider(min(at.addingTimeInterval(configuration.tickInterval), expiry))
            } else if request.attempts <= 1 {
                consider(min(min(at.addingTimeInterval(configuration.tickInterval), request.nextRetryAt), expiry))
            } else {
                consider(min(min(at.addingTimeInterval(configuration.stalledPollInterval), request.nextRetryAt), expiry))
            }
        }

        let rotateAfter = s.opened.isEmpty ? configuration.rotateAfter : configuration.rotateAfterWhileOpening
        for request in s.inFlight.values {
            guard !request.isActivelyDownloading else {
                consider(at.addingTimeInterval(configuration.tickInterval))
                continue
            }
            let pollInterval = request.attempts <= 1 ? configuration.tickInterval : configuration.stalledPollInterval
            var candidate = min(at.addingTimeInterval(pollInterval), request.nextRetryAt)
            if hasWaiting {
                candidate = min(candidate, request.firstRequestedAt.addingTimeInterval(rotateAfter))
            }
            consider(candidate)
        }

        if hasWaiting {
            if let pausedUntil = s.globalBackoff.pausedUntil, pausedUntil > at {
                consider(pausedUntil)
            } else {
                let limit = s.globalBackoff.backoffLevel > 0
                    ? 1
                    : (s.opened.isEmpty ? configuration.maxBackground : configuration.maxBackgroundWhileOpening)
                if s.inFlight.count < limit {
                    // Any waiting items left while inFlight has room must be backed off; sleep until the earliest due.
                    for item in s.pending {
                        consider(s.itemBackoff[item.key]?.nextRetryAt ?? at)
                    }
                    for item in s.rotated {
                        consider(s.itemBackoff[item.key]?.nextRetryAt ?? at)
                    }
                }
            }
        }

        return earliest
    }

    private func scheduleTickIfNeeded(at: Date? = nil) {
        guard autoTick else { return }
        let currentNow = at ?? now()
        let action: (cancel: DispatchWorkItem?, schedule: (delay: TimeInterval, work: DispatchWorkItem)?) = state.withLock { s in
            guard let desired = Self.computeNextWakeupDate(state: s, configuration: configuration, at: currentNow) else {
                let old = s.scheduledTick?.work
                s.scheduledTick = nil
                return (old, nil)
            }
            if let existing = s.scheduledTick,
               existing.deadline >= currentNow,
               abs(existing.deadline.timeIntervalSince(desired)) <= 0.05
            {
                return (nil, nil)
            }
            let old = s.scheduledTick?.work
            s.nextScheduledTickId &+= 1
            let tickId = s.nextScheduledTickId
            let work = DispatchWorkItem { [weak self] in
                self?.tickOnQueue(scheduledTickId: tickId)
            }
            s.scheduledTick = ScheduledTick(id: tickId, deadline: desired, work: work)
            let delay = max(0.05, desired.timeIntervalSince(currentNow))
            return (old, (delay, work))
        }
        action.cancel?.cancel()
        if let schedule = action.schedule {
            queue.asyncAfter(deadline: .now() + schedule.delay, execute: schedule.work)
        }
    }

    // MARK: Failure Observers

    /// Keeps the failure of a package; true when it is new (so it is logged once, not on every look).
    private func noteFailure(_ failure: String, for key: String) -> Bool {
        let changed = state.withLock { s in
            guard s.failures[key] != failure else { return false }
            s.failures[key] = failure
            return true
        }
        if changed { notifyFailuresBatch([key: failure]) }
        return changed
    }

    /// Forgets the failure of a package (it arrived, is gone, or a request went through).
    private func clearFailure(for key: String) {
        let had = state.withLock { $0.failures.removeValue(forKey: key) != nil }
        if had { notifyFailuresBatch([key: nil]) }
    }

    private func notifyFailuresBatch(_ updates: [String: String?]) {
        Self.failureBatchObserver?(updates)
        if let single = Self.failureObserver {
            for (key, failure) in updates {
                single(key, failure)
            }
        }
    }

    /// Told when the failure of a package changes (`packageKey`, the reason or nil once it is cleared), from any
    /// thread: the conversation list shows it as the row's red dot.
    public nonisolated(unsafe) static var failureObserver: (@Sendable (String, String?) -> Void)?

    /// Optional batch observer (`[packageKey: reasonOrNil]`) called once per update batch, avoiding N separate lock
    /// acquisitions and main-thread dispatches on bulk metadata updates.
    public nonisolated(unsafe) static var failureBatchObserver: (@Sendable ([String: String?]) -> Void)?

    /// The key a package's failure is reported under (`failureObserver`): its standardized path.
    public static func packageKey(_ url: URL) -> String { key(url) }

    static func key(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// `yyyy-MM/yyyy-MM-dd/<name>.fdconv`, for the log.
    static func name(_ url: URL) -> String {
        SyncLog.file(url.pathComponents.suffix(3).joined(separator: "/"))
    }

    static func describe(_ error: Error) -> String {
        (error as NSError).localizedDescription
    }

    static func normalizeErrorKey(_ reason: String) -> String {
        reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
