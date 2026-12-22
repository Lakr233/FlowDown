import Foundation
import os

/// Where a conversation package in iCloud stands, as far as downloading it goes: whether it is here, and why iCloud
/// could not download it (`ubiquitousItemDownloadingErrorKey`), if it said so.
public struct UbiquitousDownloadStatus: Equatable, Sendable {
    public var item: DataAreaItemStatus
    /// The reason iCloud gave for not downloading the package or its jsonl, or the error asking for it threw.
    public var failure: String?

    public init(item: DataAreaItemStatus, failure: String? = nil) {
        self.item = item
        self.failure = failure
    }
}

/// Reading the download state of a package and asking iCloud for it: the system's
/// (`FileManager.startDownloadingUbiquitousItem`, resource values) in the app, a fake in tests.
public protocol UbiquitousDownloading: Sendable {
    func downloadStatus(of package: URL) -> UbiquitousDownloadStatus
    func startDownloading(_ package: URL) throws
}

/// The system's downloads, through the data area (`DataArea.startDownloading`, which tests record) and the resource
/// values of the package and its jsonl. A `.fdconv` package is declared a package (`LSTypeIsPackage`, conforming to
/// `com.apple.package`), so iCloud downloads it as one item: asking for the package asks for its files.
public struct DataAreaPackageDownloads: UbiquitousDownloading {
    public let area: any DataArea

    public init(area: any DataArea) { self.area = area }

    public func downloadStatus(of package: URL) -> UbiquitousDownloadStatus {
        let item = FDConvStore.packageStatus(of: package)
        guard item == .notDownloaded else { return UbiquitousDownloadStatus(item: item) }
        return UbiquitousDownloadStatus(item: item, failure: Self.downloadingError(of: package) ?? Self.downloadingError(of: ConversationPackage.jsonlURL(package: package)))
    }

    public func startDownloading(_ package: URL) throws { try area.startDownloading(package) }

    /// `ubiquitousItemDownloadingErrorKey` of an item, read fresh (never from the URL's cached resource values).
    static func downloadingError(of url: URL) -> String? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]),
              let error = values.ubiquitousItemDownloadingError
        else { return nil }
        return error.localizedDescription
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
///   `rotateAfter` goes back to the end of the line so the others are not held up. A package that is evicted again
///   later is asked for again by the next pass.
///
/// Every request, failure and arrival is logged (`[Downloads]`). Nothing is ever deleted, rewritten or pinned: only
/// `startDownloadingUbiquitousItem` is called.
public final class ConversationDownloadRequester: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var maxBackground = 6
        public var maxBackgroundWhileOpening = 1
        public var rerequestInterval: TimeInterval = 30
        /// After iCloud reported a failure, the package is asked for again this soon.
        public var failureRetryInterval: TimeInterval = 10
        public var rotateAfter: TimeInterval = 120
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

    private struct State {
        var opened: [String: Request] = [:]
        var pending: [URL] = []
        var pendingPaths: Set<String> = []
        var inFlight: [String: Request] = [:]
        var failures: [String: String] = [:]
        var tickScheduled = false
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
        queue.async { [self] in _ = requestOpenedOnQueue(package, conversationId: conversationId, force: false, touch: true) }
    }

    /// The opened conversation is open (or its session closed): it no longer holds the background back.
    public func openedDidFinish(_ package: URL) {
        let key = Self.key(package)
        state.withLock { _ = $0.opened.removeValue(forKey: key) }
        queue.async { [self] in pumpOnQueue() }
    }

    /// - Parameter touch: the session asked (it still waits); the requester's own looks do not keep the priority alive.
    private func requestOpenedOnQueue(_ package: URL, conversationId: String?, force: Bool, touch: Bool) -> UbiquitousDownloadStatus {
        let key = Self.key(package)
        let at = now()
        var status = downloads.downloadStatus(of: package)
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
            } catch {
                let reason = Self.describe(error)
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
    /// or asked for keep their place.
    public func enqueueBackground(_ packages: [URL]) {
        guard !packages.isEmpty else { return }
        let added = state.withLock { s -> Int in
            s.cancelled = false
            var added = 0
            for url in packages {
                let key = Self.key(url)
                guard s.inFlight[key] == nil, s.opened[key] == nil, s.pendingPaths.insert(key).inserted else { continue }
                s.pending.append(url)
                added += 1
            }
            return added
        }
        guard added > 0 else { return }
        queue.async { [self] in pumpOnQueue() }
    }

    /// Stops asking for packages in the background (the index stopped); the opened conversation is still asked for.
    public func cancelBackground() {
        state.withLock { s in
            s.cancelled = true
            s.pending.removeAll()
            s.pendingPaths.removeAll()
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
        state.withLock { $0.pending }
    }

    // MARK: Internals

    private func tickOnQueue() {
        let at = now()
        let (opened, inFlight) = state.withLock { s in
            s.tickScheduled = false
            return (Array(s.opened.values), Array(s.inFlight.values))
        }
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
        let status = downloads.downloadStatus(of: request.url)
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
            if at.timeIntervalSince(request.firstRequestedAt) >= configuration.rotateAfter {
                // Still away after a while: back to the end of the line, so the packages after it are asked for too.
                let rotated = state.withLock { s -> Bool in
                    guard !s.pending.isEmpty, s.inFlight.removeValue(forKey: key) != nil else { return false }
                    if s.pendingPaths.insert(key).inserted { s.pending.append(request.url) }
                    return true
                }
                if rotated { return }
            }
            let since = at.timeIntervalSince(request.lastRequestedAt)
            if since >= configuration.rerequestInterval || (status.failure != nil && since >= configuration.failureRetryInterval) {
                ask(request.url, attempt: request.attempts + 1)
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
            let next = state.withLock { s -> URL? in
                guard !s.cancelled else { return nil }
                let limit = s.opened.isEmpty ? configuration.maxBackground : configuration.maxBackgroundWhileOpening
                guard s.inFlight.count < limit, !s.pending.isEmpty else { return nil }
                let url = s.pending.removeFirst()
                s.pendingPaths.remove(Self.key(url))
                return url
            }
            guard let next else { break }
            let key = Self.key(next)
            guard downloads.downloadStatus(of: next).item == .notDownloaded else { continue }
            let at = now()
            let placed = state.withLock { s -> Bool in
                guard !s.cancelled, s.opened[key] == nil, s.inFlight[key] == nil else { return false }
                s.inFlight[key] = Request(url: next, firstRequestedAt: at, lastRequestedAt: at, attempts: 1, lastTouchedAt: at, conversationId: nil)
                return true
            }
            guard placed else { continue }
            ask(next, attempt: 1)
        }
        scheduleTickIfNeeded()
    }

    /// Asks iCloud for a package in the background, and logs it.
    private func ask(_ url: URL, attempt: Int) {
        Logger.database.infoFile("[Downloads] requesting \(Self.name(url)) from iCloud in the background, attempt \(attempt)")
        do {
            try downloads.startDownloading(url)
        } catch {
            let reason = Self.describe(error)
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
            let hasWork = !s.opened.isEmpty || !s.inFlight.isEmpty || (!s.pending.isEmpty && !s.cancelled)
            guard hasWork, !s.tickScheduled else { return false }
            s.tickScheduled = true
            return true
        }
        guard schedule else { return }
        queue.asyncAfter(deadline: .now() + configuration.tickInterval) { [weak self] in self?.tickOnQueue() }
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
