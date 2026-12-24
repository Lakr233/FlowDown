import Foundation

/// What the log said last of what iCloud lists, so that only what changed is said (`[Sync]`, see `SyncLog`).
///
/// A change is told by package. A first sync changes thousands of them, a few at a time: an update that changes more than
/// `SyncLog.namedLimit`, and all of them once `lineLimit` lines were written within `period`, are only counted. The counts
/// are said again when one moved by `countStep`, or is down to nothing.
struct UbiquitousListingLog {
    struct Package: Equatable {
        enum State: String {
            case current
            /// An older copy is here.
            case newer = "newer in iCloud"
            case notDownloaded = "not downloaded"
            case conflict
        }

        enum Upload: String {
            case uploaded
            case waiting = "waiting to upload"
            /// iCloud says nothing of it.
            case unknown = "upload state unknown"
        }

        var state = State.current
        var upload = Upload.uploaded
        var isUnknownTold = false
        var uploadError: String?

        /// Not knowing is told once. After that, what iCloud said last stands.
        func following(_ before: Package) -> Package {
            var package = self
            package.isUnknownTold = before.isUnknownTold || upload == .unknown
            if upload == .unknown, before.isUnknownTold { package.upload = before.upload }
            return package
        }
    }

    private struct Counts: Equatable {
        var notDownloaded = 0
        var newer = 0
        var waiting = 0
        var unknown = 0
        var failed = 0
        var conflicts = 0

        mutating func add(_ package: Package, times sign: Int) {
            switch package.state {
            case .current: break
            case .newer: newer += sign
            case .notDownloaded: notDownloaded += sign
            case .conflict: conflicts += sign
            }
            switch package.upload {
            case .uploaded: break
            case .waiting: waiting += sign
            case .unknown: unknown += sign
            }
            if package.uploadError != nil { failed += sign }
        }

        func isFar(from told: Counts) -> Bool {
            [\Counts.notDownloaded, \.newer, \.waiting, \.unknown, \.failed, \.conflicts].contains { count in
                let (now, before) = (self[keyPath: count], told[keyPath: count])
                return abs(now - before) >= UbiquitousListingLog.countStep || (now == 0 && before > 0)
            }
        }
    }

    static let lineLimit = 100
    static let period: TimeInterval = 600
    static let countStep = 100

    var now: () -> Date = { Date() }

    /// Those with something to say of them; every other one is `Package()`.
    private var packages: [String: Package] = [:]
    private var counts = Counts()
    private var toldCounts = Counts()
    private var toldListing: String?
    private var toldErrors: Set<String> = []
    private var periodStart = Date.distantPast
    private var linesInPeriod = 0
    /// Nil before the first whole listing: those are not new.
    private var markers: Set<String>?

    /// `all` markers that are here.
    mutating func take(markers all: Set<String>) {
        if let markers {
            SyncLog.info(each: all.subtracting(markers).sorted().map { "\($0) marker arrived" }) { "\($0) markers arrived" }
        }
        markers = all
    }

    /// `listed` by path, nil for one that is gone. `isWhole`: everything iCloud lists, so what is not in it is gone too.
    mutating func take(_ listed: [String: Package?], isWhole: Bool, packageCount: () -> Int, markerCount: Int) {
        var changes: [String: Package?] = [:]
        for (path, package) in listed {
            let before = packages[path] ?? Package(), after = package?.following(before)
            if before != after ?? Package() { changes[path] = .some(after) }
        }
        if isWhole {
            for path in packages.keys where listed[path] == nil { changes[path] = .some(nil) }
        }
        var lines: [String] = []
        var errors: [String: String] = [:]
        for (path, package) in changes.sorted(by: { $0.key < $1.key }) {
            let before = packages[path] ?? Package(), after = package ?? Package()
            counts.add(before, times: -1)
            counts.add(after, times: 1)
            packages[path] = after == Package() ? nil : after
            guard package != nil else { continue }
            if after.state != before.state { lines.append("\(SyncLog.package(path)) \(after.state.rawValue)") }
            if after.upload != before.upload { lines.append("\(SyncLog.package(path)) \(after.upload.rawValue)") }
            if let error = after.uploadError, error != before.uploadError { errors[path] = error }
        }
        if counts.failed == 0 { toldErrors = [] }

        if isWhole {
            let listing = text(packageCount(), markerCount)
            if listing != toldListing { tell(listing) }
        }
        guard !lines.isEmpty || !errors.isEmpty else { return }
        if changes.count <= SyncLog.namedLimit, takeLines(lines.count + errors.count) {
            lines.forEach(SyncLog.info)
            for (path, error) in errors.sorted(by: { $0.key < $1.key }) { SyncLog.error("\(SyncLog.package(path)) cannot upload: \(error)") }
            return
        }
        if counts.isFar(from: toldCounts) { tell(text(packageCount(), markerCount)) }
        for error in Set(errors.values).subtracting(toldErrors).sorted() {
            SyncLog.error("\(errors.values.count { $0 == error }) packages cannot upload: \(error)")
            toldErrors.insert(error)
        }
    }

    private mutating func tell(_ listing: String) {
        SyncLog.info(listing)
        toldListing = listing
        toldCounts = counts
    }

    private func text(_ packageCount: Int, _ markerCount: Int) -> String {
        "listing packages=\(packageCount) notDownloaded=\(counts.notDownloaded) newerInICloud=\(counts.newer) "
            + "waitingUpload=\(counts.waiting) uploadUnknown=\(counts.unknown) cannotUpload=\(counts.failed) conflicts=\(counts.conflicts) markers=\(markerCount)"
    }

    /// Whether `count` more lines may be written in this period.
    private mutating func takeLines(_ count: Int) -> Bool {
        let now = now()
        if now.timeIntervalSince(periodStart) >= Self.period || now < periodStart { (periodStart, linesInPeriod) = (now, 0) }
        guard linesInPeriod <= Self.lineLimit else { return false }
        linesInPeriod += count
        guard linesInPeriod > Self.lineLimit else { return true }
        SyncLog.info("many packages change, only counts until \(SyncLog.time(ConversationTimestamp.milliseconds(of: periodStart.addingTimeInterval(Self.period))))")
        return false
    }
}
