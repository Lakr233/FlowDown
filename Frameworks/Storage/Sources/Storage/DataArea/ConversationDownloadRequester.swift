import Foundation
import os

/// Where a conversation package in iCloud stands, as far as downloading it goes: whether it is here, and why iCloud
/// could not download it (`ubiquitousItemDownloadingErrorKey`), if it said so.
public struct UbiquitousDownloadStatus: Equatable, Sendable {
    public var item: DataAreaItemStatus
    /// The reason iCloud gave for not downloading the package or its jsonl, or the error asking for it threw.
    public var failure: String?
    /// Why the state of the package could not be read on this look (`item` is then `notDownloaded`). A few in a row
    /// count as a failure (`ConversationDownloadRequester.Configuration.readFailuresBeforeReport`).
    public var readError: String?

    public init(item: DataAreaItemStatus, failure: String? = nil, readError: String? = nil) {
        self.item = item
        self.failure = failure
        self.readError = readError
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

    public func downloadStatus(of package: URL) -> UbiquitousDownloadStatus {
        let jsonl = ConversationPackage.jsonlURL(package: package)
        do {
            var item = try DataAreaItems.readStatus(of: package)
            if item == .downloaded { item = try DataAreaItems.readStatus(of: jsonl) }
            guard item == .notDownloaded else { return UbiquitousDownloadStatus(item: item) }
            let failure = try Self.withoutMaterializing { try Self.downloadingError(of: package) ?? Self.downloadingError(of: jsonl) }
            return UbiquitousDownloadStatus(item: item, failure: failure)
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
                    if file.lastPathComponent == jsonl.lastPathComponent { jsonlError = error }
                    Logger.database.errorFile("[Downloads] cannot request \(file.lastPathComponent) in \(ConversationDownloadRequester.name(package)): \(ConversationDownloadRequester.describe(error))")
                }
            }
        }
        if !asked.isEmpty {
            Logger.database.infoFile("[Downloads] also requested \(asked.count) file(s) in \(ConversationDownloadRequester.name(package)): \(asked.prefix(5).joined(separator: ", "))")
        }
        if let packageError {
            guard !asked.isEmpty else { throw packageError }
            Logger.database.errorFile("[Downloads] cannot request the folder \(ConversationDownloadRequester.name(package)), only files in it: \(ConversationDownloadRequester.describe(packageError))")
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
        var files: [URL] = DataAreaItems.status(of: jsonl) == .downloaded ? [] : [jsonl]
        func collect(_ folder: URL) {
            for item in DataAreaItems.list(in: folder) {
                if item.status == .notDownloaded, item.name != jsonl.lastPathComponent { files.append(item.url) }
                if item.isDirectory { collect(item.url) }
            }
        }
        collect(package)
        return files
    }

    /// `ubiquitousItemDownloadingErrorKey` of an item, read fresh (never from the URL's cached resource values); nil for
    /// one that is only a placeholder.
    static func downloadingError(of url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return try fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]).ubiquitousItemDownloadingError?.localizedDescription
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
            return "[status \(status), downloading \(isDownloading), error \(values.ubiquitousItemDownloadingError?.localizedDescription ?? "none")]"
        } catch {
            return "[cannot read: \(ConversationDownloadRequester.describe(error))]"
        }
    }

    /// Runs `body` with this thread kept from downloading a folder by looking into it: listing a folder whose contents
    /// are only in iCloud would otherwise wait for the network, and hold up every request behind it. Such a look fails
    /// at once instead.
    private static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        try DataAreaItems.withoutMaterializing(body)
    }
}

/// Asks iCloud for the conversation packages that are not on this device (Ato 6193), and keeps asking:
///
/// - **The opened conversation first** (`requestOpened`): asked for at once, off its conversation's queue (which may be
///   busy with migration writes), and again every `rerequestInterval` while the session waits for it, or at once after
///   iCloud reported a failure. While one is waited for, the background asks for at most
///   `maxBackgroundWhileOpening` packages at a time, so the opened one is not queued behind hundreds of others.
/// - **The rest in the background** (`enqueueBackground`, newest first, from every pass of the index): at most
///   `maxBackground` at a time. A package asked for is looked at every `tickInterval`; one that is here (or gone) frees
///   its place, one still not here is asked for again every `rerequestInterval`, and one that stays away
///   `rotateAfter` (`rotateAfterWhileOpening` while an opened conversation is waited for) goes back to the end of the
///   line so the others are not held up. A package that is evicted again
///   later is asked for again by the next pass.
///
/// Every request (with the state iCloud reports right after it), failure and arrival is logged (`[Downloads]`). Nothing is ever deleted, rewritten or pinned: only
/// `startDownloadingUbiquitousItem` is called.
public final class ConversationDownloadRequester: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var maxBackground = 6
        public var maxBackgroundWhileOpening = 3
        public var rerequestInterval: TimeInterval = 30
        /// After iCloud reported a failure, the package is asked for again this soon.
        public var failureRetryInterval: TimeInterval = 10
        public var rotateAfter: TimeInterval = 120
        public var rotateAfterWhileOpening: TimeInterval = 45
        /// This many looks in a row that could not read a package's state count as a failure of its download.
        public var readFailuresBeforeReport = 3
        public var tickInterval: TimeInterval = 2
        /// An opened conversation's priority lapses when its session stopped asking (closed while waiting).
        public var openedExpiry: TimeInterval = 60

        public init() {}
    }

    private struct Request {
        let url: URL
        var firstRequestedAt: Date
        var lastRequestedAt: Date
        var attempts: Int
        /// The opened conversation's session asked last at this time (`requestOpened`).
        var lastTouchedAt: Date
        var conversationId: String?
    }

    private struct Waiting {
        let key: String
        let url: URL
        var attempts = 0
    }

    private struct State {
        var opened: [String: Request] = [:]
        /// Not asked for yet, newest first (a package's path starts with its creation time).
        var pending: [Waiting] = []
        /// Asked for and still away after `rotateAfter`: after every package of `pending`.
        var rotated: [Waiting] = []
        var waitingKeys: Set<String> = []
        var inFlight: [String: Request] = [:]
        var failures: [String: String] = [:]
        /// The failures the metadata query reported last (`noteMetadataFailures`).
        var metadataFailures: [String: String] = [:]
        /// Looks in a row that could not read a package's state.
        var readFailures: [String: Int] = [:]
        var tickScheduled = false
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

    // MARK: Per Data Area

    /// The configuration of the requesters `forArea` makes (tests shorten the intervals).
    public nonisolated(unsafe) static var defaultConfiguration = Configuration()

    private static let registry = OSAllocatedUnfairLock<[String: ConversationDownloadRequester]>(initialState: [:])

    /// The requester of a data area: one per area, shared by the sessions that open its conversations and its index.
    public static func forArea(_ area: any DataArea) -> ConversationDownloadRequester {
        let key = area.rootURL.standardizedFileURL.path
        return registry.withLock { requesters in
            if let existing = requesters[key], let downloads = existing.downloads as? DataAreaPackageDownloads, downloads.area === area {
                return existing
            }
            requesters[key]?.cancelBackground()
            let made = ConversationDownloadRequester(downloads: DataAreaPackageDownloads(area: area), configuration: defaultConfiguration, label: "wiki.qaq.flowdown.icloud-downloads.\(area.identity)")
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

    /// Pauses or resumes periodic auto-tick polling across all registered data-area requesters.
    /// Used while the app is suspended/woken for background tasks so foreground 2 s polling never spins in background.
    public static func setAllBackgroundAutoTickPaused(_ paused: Bool) {
        let snapshot = registry.withLock { Array($0.values) }
        for requester in snapshot {
            requester.setBackgroundAutoTickPaused(paused)
        }
    }

    // MARK: The Opened Conversation

    /// The opened conversation's package (priority): asked for now when it is not here, unless it was asked for less than
    /// `rerequestInterval` ago and iCloud reported nothing wrong (`force` asks regardless). Called when the conversation
    /// is opened and on every look while its session waits; returns where it stands, with iCloud's failure if any.
    @discardableResult
    public func requestOpened(_ package: URL, conversationId: String? = nil, force: Bool = false) -> UbiquitousDownloadStatus {
        queue.sync { requestOpenedOnQueue(package, conversationId: conversationId, force: force, touch: true) }
    }

    /// `requestOpened` without waiting for it (from the main thread when a conversation is opened).
    public func requestOpenedSoon(_ package: URL, conversationId: String? = nil) {
        enqueueOnQueue { [self] in _ = requestOpenedOnQueue(package, conversationId: conversationId, force: false, touch: true) }
    }

    /// The opened conversation is open (or its session closed): it no longer holds the background back.
    public func openedDidFinish(_ package: URL) {
        let key = Self.key(package)
        state.withLock { _ = $0.opened.removeValue(forKey: key) }
        enqueueOnQueue { [self] in pumpOnQueue() }
    }

    /// - Parameter touch: the session asked (it still waits); the requester's own looks do not keep the priority alive.
    private func requestOpenedOnQueue(_ package: URL, conversationId: String?, force: Bool, touch: Bool) -> UbiquitousDownloadStatus {
        let key = Self.key(package)
        let at = now()
        var status = look(at: package)
        guard status.item == .notDownloaded else {
            clearFailure(for: key)
            let was = state.withLock { $0.opened.removeValue(forKey: key) }
            if was != nil, status.item == .downloaded {
                Logger.database.infoFile("[Downloads] opened conversation \(conversationId ?? "-") arrived: \(Self.name(package))")
            }
            return status
        }
        let (previous, lastFailure) = state.withLock { s -> (Request?, String?) in
            if touch { s.opened[key]?.lastTouchedAt = at }
            return (s.opened[key], s.failures[key])
        }
        let since = previous.map { at.timeIntervalSince($0.lastRequestedAt) } ?? .infinity
        let due = force || since >= configuration.rerequestInterval
            || ((status.failure ?? lastFailure) != nil && since >= configuration.failureRetryInterval)
        if let failure = status.failure, noteFailure(failure, for: key) {
            Logger.database.errorFile("[Downloads] iCloud could not download opened conversation \(conversationId ?? "-") (\(Self.name(package))): \(failure); asking again")
        }
        var failure = status.failure
        if due {
            let attempt = (previous?.attempts ?? 0) + 1
            Logger.database.infoFile("[Downloads] requesting opened conversation \(conversationId ?? "-") (\(Self.name(package))) from iCloud, attempt \(attempt)")
            do {
                try downloads.startDownloading(package)
                logRequested(package, attempt: attempt, accepted: true)
            } catch {
                let reason = Self.describe(error)
                logRequested(package, attempt: attempt, accepted: false)
                Logger.database.errorFile("[Downloads] cannot request opened conversation \(conversationId ?? "-") (\(Self.name(package))): \(reason)")
                failure = failure ?? reason
            }
            state.withLock { s in
                s.opened[key] = Request(
                    url: package, firstRequestedAt: previous?.firstRequestedAt ?? at, lastRequestedAt: at, attempts: attempt,
                    lastTouchedAt: touch ? at : (previous?.lastTouchedAt ?? at), conversationId: conversationId ?? previous?.conversationId,
                )
            }
        } else if failure == nil {
            // Not asked again yet: the failure of the last request stands until the next one.
            failure = lastFailure
        }
        if let failure { _ = noteFailure(failure, for: key) } else { clearFailure(for: key) }
        status.failure = failure
        scheduleTickIfNeeded()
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
        state.withLock { s in
            s.cancelled = true
            s.pending.removeAll()
            s.rotated.removeAll()
            s.waitingKeys.removeAll()
            s.inFlight.removeAll()
        }
    }

    /// Looks at every package asked for: frees the place of those that arrived, asks again for those still away, and
    /// asks for the next ones. Runs by itself every `tickInterval` while there is work; tests call it.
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

    /// Pauses or resumes periodic auto-tick polling (resuming schedules a tick if work remains).
    public func setBackgroundAutoTickPaused(_ paused: Bool) {
        let shouldReschedule = state.withLock { s -> Bool in
            guard s.autoTickPaused != paused else { return false }
            s.autoTickPaused = paused
            return !paused
        }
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
    /// package: all of them, on every update of the query. They are failures like those read from a package, shown at
    /// once and retried `failureRetryInterval` after the last request; one no longer reported is cleared.
    public func noteMetadataFailures(_ reported: [URL: String]) {
        let next = Dictionary(reported.map { (Self.key($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        let (changed, cleared) = state.withLock { s -> ([String: String], [String]) in
            let previous = s.metadataFailures
            s.metadataFailures = next
            return (
                next.filter { previous[$0.key] != $0.value },
                previous.filter { next[$0.key] == nil && s.failures[$0.key] == $0.value }.map(\.key),
            )
        }
        for (key, failure) in changed where noteFailure(failure, for: key) {
            Logger.database.errorFile("[Downloads] iCloud listing reports a download error for \(Self.name(URL(fileURLWithPath: key))): \(failure)")
        }
        for key in cleared { clearFailure(for: key) }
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

    /// Where a package stands now: its own state, with the failure the metadata query reported for it, or the read error
    /// once its state could not be read `readFailuresBeforeReport` times in a row.
    private func look(at package: URL) -> UbiquitousDownloadStatus {
        let key = Self.key(package)
        var status = downloads.downloadStatus(of: package)
        let (readFailures, metadataFailure) = state.withLock { s -> (Int, String?) in
            if status.readError != nil { s.readFailures[key, default: 0] += 1 } else { s.readFailures[key] = nil }
            if status.item != .notDownloaded { s.metadataFailures[key] = nil }
            return (s.readFailures[key] ?? 0, s.metadataFailures[key])
        }
        status.failure = status.failure ?? metadataFailure
        if let readError = status.readError {
            if readFailures == 1 || readFailures == configuration.readFailuresBeforeReport {
                Logger.database.errorFile("[Downloads] cannot read the download state of \(Self.name(package)), \(readFailures) time(s) in a row: \(readError)")
            }
            if readFailures >= configuration.readFailuresBeforeReport { status.failure = status.failure ?? readError }
        }
        return status
    }

    /// One line after each request: whether iCloud took it, and the state of the package and its jsonl right after.
    private func logRequested(_ package: URL, attempt: Int, accepted: Bool) {
        Logger.database.infoFile("[Downloads] request \(accepted ? "accepted" : "refused") for \(Self.name(package)), attempt \(attempt): \(downloads.downloadDetails(of: package))")
    }

    private func tickOnQueue(fromAutoTick: Bool = false) {
        let at = now()
        let (paused, opened, inFlight) = state.withLock { s in
            if fromAutoTick { s.tickScheduled = false }
            return (s.autoTickPaused, Array(s.opened.values), Array(s.inFlight.values))
        }
        guard !(fromAutoTick && paused) else { return }
        for request in opened {
            let key = Self.key(request.url)
            if at.timeIntervalSince(request.lastTouchedAt) >= configuration.openedExpiry {
                state.withLock { _ = $0.opened.removeValue(forKey: key) }
                continue
            }
            _ = requestOpenedOnQueue(request.url, conversationId: request.conversationId, force: false, touch: false)
        }
        for request in inFlight {
            lookAtBackground(request, at: at)
        }
        pumpOnQueue()
    }

    private func lookAtBackground(_ request: Request, at: Date) {
        let key = Self.key(request.url)
        let status = look(at: request.url)
        switch status.item {
        case .downloaded, .missing:
            state.withLock { _ = $0.inFlight.removeValue(forKey: key) }
            clearFailure(for: key)
            if status.item == .downloaded {
                Logger.database.infoFile("[Downloads] \(Self.name(request.url)) arrived from iCloud")
            }
        case .notDownloaded:
            if let failure = status.failure, noteFailure(failure, for: key) {
                Logger.database.errorFile("[Downloads] iCloud could not download \(Self.name(request.url)): \(failure); asking again")
            }
            let rotateAfter = state.withLock { $0.opened.isEmpty } ? configuration.rotateAfter : configuration.rotateAfterWhileOpening
            if at.timeIntervalSince(request.firstRequestedAt) >= rotateAfter {
                // Still away after a while: back to the end of the line, so the packages after it are asked for too.
                let rotated = state.withLock { s -> Bool in
                    guard !s.waitingKeys.isEmpty, s.inFlight.removeValue(forKey: key) != nil else { return false }
                    if s.waitingKeys.insert(key).inserted { s.rotated.append(Waiting(key: key, url: request.url, attempts: request.attempts)) }
                    return true
                }
                if rotated { return }
            }
            let since = at.timeIntervalSince(request.lastRequestedAt)
            if since >= configuration.rerequestInterval || (status.failure != nil && since >= configuration.failureRetryInterval) {
                ask(request.url, attempt: request.attempts + 1, failure: status.failure)
                state.withLock { s in
                    s.inFlight[key]?.lastRequestedAt = at
                    s.inFlight[key]?.attempts = request.attempts + 1
                }
            }
        }
    }

    /// Asks for the next packages in line while there is room (fewer while an opened conversation is waited for).
    private func pumpOnQueue() {
        while true {
            let next = state.withLock { s -> Waiting? in
                guard !s.cancelled else { return nil }
                let limit = s.opened.isEmpty ? configuration.maxBackground : configuration.maxBackgroundWhileOpening
                guard s.inFlight.count < limit, !s.waitingKeys.isEmpty else { return nil }
                let next = s.pending.isEmpty ? s.rotated.removeFirst() : s.pending.removeFirst()
                s.waitingKeys.remove(next.key)
                return next
            }
            guard let next else { break }
            let status = look(at: next.url)
            guard status.item == .notDownloaded else {
                clearFailure(for: next.key)
                continue
            }
            let at = now()
            let attempt = next.attempts + 1
            let placed = state.withLock { s -> Bool in
                guard !s.cancelled, s.opened[next.key] == nil, s.inFlight[next.key] == nil else { return false }
                s.inFlight[next.key] = Request(url: next.url, firstRequestedAt: at, lastRequestedAt: at, attempts: attempt, lastTouchedAt: at, conversationId: nil)
                return true
            }
            guard placed else { continue }
            ask(next.url, attempt: attempt, failure: status.failure)
        }
        scheduleTickIfNeeded()
    }

    /// Asks iCloud for a package in the background, and logs it. `failure` is what the look before it found: a request
    /// that goes through clears the failure of an earlier one only when there is none.
    private func ask(_ url: URL, attempt: Int, failure: String?) {
        Logger.database.infoFile("[Downloads] requesting \(Self.name(url)) from iCloud in the background, attempt \(attempt)")
        do {
            try downloads.startDownloading(url)
            logRequested(url, attempt: attempt, accepted: true)
            if let failure { _ = noteFailure(failure, for: Self.key(url)) } else { clearFailure(for: Self.key(url)) }
        } catch {
            let reason = Self.describe(error)
            logRequested(url, attempt: attempt, accepted: false)
            Logger.database.errorFile("[Downloads] cannot request \(Self.name(url)): \(reason)")
            _ = noteFailure(reason, for: Self.key(url))
        }
    }

    /// Keeps the failure of a package; true when it is new (so it is logged once, not on every look).
    private func noteFailure(_ failure: String, for key: String) -> Bool {
        let changed = state.withLock { s in
            guard s.failures[key] != failure else { return false }
            s.failures[key] = failure
            return true
        }
        if changed { Self.failureObserver?(key, failure) }
        return changed
    }

    /// Forgets the failure of a package (it arrived, is gone, or a request went through).
    private func clearFailure(for key: String) {
        let had = state.withLock { $0.failures.removeValue(forKey: key) != nil }
        if had { Self.failureObserver?(key, nil) }
    }

    /// Told when the failure of a package changes (`packageKey`, the reason or nil once it is cleared), from any
    /// thread: the conversation list shows it as the row's red dot.
    public nonisolated(unsafe) static var failureObserver: (@Sendable (String, String?) -> Void)?

    /// The key a package's failure is reported under (`failureObserver`): its standardized path.
    public static func packageKey(_ url: URL) -> String { key(url) }

    private func scheduleTickIfNeeded() {
        guard autoTick else { return }
        let schedule = state.withLock { s -> Bool in
            guard !s.autoTickPaused else { return false }
            let hasWork = !s.opened.isEmpty || !s.inFlight.isEmpty || (!s.waitingKeys.isEmpty && !s.cancelled)
            guard hasWork, !s.tickScheduled else { return false }
            s.tickScheduled = true
            return true
        }
        guard schedule else { return }
        queue.asyncAfter(deadline: .now() + configuration.tickInterval) { [weak self] in self?.tickOnQueue(fromAutoTick: true) }
    }

    static func key(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// `yyyy-MM/yyyy-MM-dd/<name>.fdconv`, for the log.
    static func name(_ url: URL) -> String {
        url.pathComponents.suffix(3).joined(separator: "/")
    }

    static func describe(_ error: Error) -> String {
        (error as NSError).localizedDescription
    }
}
