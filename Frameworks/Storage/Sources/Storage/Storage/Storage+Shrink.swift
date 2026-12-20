import Foundation
import os
import OSLog
import WCDBSwift

public extension Storage {
    struct ShrinkPolicy: Sendable {
        public var minimumReclaimableBytes: Int64 = 32 * 1024 * 1024
        public var minimumReclaimableFraction: Double = 0.25
        public var freeDiskFactor: Double = 2
        public var maximumLiveBytes: Int64 = 256 * 1024 * 1024
        public var interval: TimeInterval = 60 * 60 * 24 * 3
        public var intervalAfterCancel: TimeInterval = 60 * 60
        public init() {}
    }

    enum ShrinkSkipReason: String, Sendable {
        case readOnly, busy, tooSoon, notEnoughReclaimable, tooMuchLiveData, notEnoughFreeDisk, unableToMeasure
    }

    enum ShrinkResult: Equatable, Sendable {
        case shrunk(bytesBefore: Int64, bytesAfter: Int64)
        case skipped(ShrinkSkipReason)
        case cancelled
        case failed(String)
    }

    struct DatabaseUsage: Equatable, Sendable {
        public var pageSize: Int64
        public var pageCount: Int64
        public var freePageCount: Int64
        public var totalBytes: Int64 { pageCount * pageSize }
        public var reclaimableBytes: Int64 { freePageCount * pageSize }
        public var liveBytes: Int64 { totalBytes - reclaimableBytes }
    }

    static let nextShrinkDateKey = "FlowdownStorageNextShrinkDate"

    func databaseUsage() throws -> DatabaseUsage {
        guard hasBackingDatabase else {
            return DatabaseUsage(pageSize: 0, pageCount: 0, freePageCount: 0)
        }
        func pragmaInt(_ pragma: Pragma, _ name: String) throws -> Int64 {
            guard let value = try db.getValue(from: StatementPragma().pragma(pragma)) else {
                throw NSError(domain: "Storage", code: -1, userInfo: [NSLocalizedDescriptionKey: "No value for pragma \(name)"])
            }
            return value.int64Value
        }
        return try DatabaseUsage(
            pageSize: pragmaInt(.pageSize, "page_size"),
            pageCount: pragmaInt(.pageCount, "page_count"),
            freePageCount: pragmaInt(.freelistCount, "freelist_count"),
        )
    }

    /// Reclaims free SQLite pages via WCDB vacuum when policy thresholds and disk space permit.
    @discardableResult
    func shrinkIfWorthwhile(
        policy: ShrinkPolicy = .init(),
        defaults: UserDefaults = .standard,
        now: Date = .now,
        shouldContinue: @escaping @Sendable () -> Bool = { true },
    ) -> ShrinkResult {
        guard !isReadOnly else { return .skipped(.readOnly) }
        guard maintenanceGate.beginShrink() else { return .skipped(.busy) }
        defer { maintenanceGate.endShrink() }

        if let next = defaults.object(forKey: Storage.nextShrinkDateKey) as? Date,
           now < next, next.timeIntervalSince(now) <= policy.interval
        { return .skipped(.tooSoon) }

        let before: DatabaseUsage
        do { before = try databaseUsage() } catch {
            Logger.database.errorFile("shrink unable to measure the database: \(error.localizedDescription)")
            return .skipped(.unableToMeasure)
        }
        guard before.reclaimableBytes >= policy.minimumReclaimableBytes,
              Double(before.reclaimableBytes) >= Double(before.totalBytes) * policy.minimumReclaimableFraction
        else { return .skipped(.notEnoughReclaimable) }
        guard before.liveBytes <= policy.maximumLiveBytes else {
            Logger.database.infoFile("shrink skipped, \(before.liveBytes) bytes in use is over the limit")
            return .skipped(.tooMuchLiveData)
        }
        guard let freeDisk = freeDiskBytes() else { return .skipped(.unableToMeasure) }
        guard Double(freeDisk) >= Double(before.liveBytes) * policy.freeDiskFactor else {
            Logger.database.infoFile("shrink skipped, \(freeDisk) bytes free for \(before.liveBytes) bytes in use")
            return .skipped(.notEnoughFreeDisk)
        }
        guard shouldContinue() else { return .cancelled }

        // WCDB vacuum rebuilds the file from tables alone and resets PRAGMA user_version to 0.
        let userVersion: Int
        do { userVersion = try readUserVersion() } catch {
            Logger.database.errorFile("shrink unable to read user_version: \(error.localizedDescription)")
            return .skipped(.unableToMeasure)
        }

        Logger.database.infoFile("shrink begin, \(before.totalBytes) bytes with \(before.reclaimableBytes) free")
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let begin = Date()
        do {
            try db.vacuum(with: { _, _ in
                if shouldContinue() { return true }
                cancelled.withLock { $0 = true }
                return false
            })
        } catch {
            let elapsed = Int(Date().timeIntervalSince(begin) * 1000)
            keepUserVersion(userVersion)
            if cancelled.withLock({ $0 }) {
                defaults.set(now.addingTimeInterval(policy.intervalAfterCancel), forKey: Storage.nextShrinkDateKey)
                Logger.database.infoFile("shrink cancelled after \(elapsed)ms")
                return .cancelled
            }
            defaults.set(now.addingTimeInterval(policy.interval), forKey: Storage.nextShrinkDateKey)
            Logger.database.errorFile("shrink failed after \(elapsed)ms: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
        keepUserVersion(userVersion)
        defaults.set(now.addingTimeInterval(policy.interval), forKey: Storage.nextShrinkDateKey)

        let bytesAfter = (try? databaseUsage().totalBytes) ?? -1
        Logger.database.infoFile("shrink end, \(before.totalBytes) to \(bytesAfter) bytes in \(Int(Date().timeIntervalSince(begin) * 1000))ms")
        return .shrunk(bytesBefore: before.totalBytes, bytesAfter: bytesAfter)
    }
}

extension Storage {
    func keepUserVersion(_ version: Int) {
        do {
            let found = try readUserVersion()
            if found != version { try writeUserVersion(version) }
            Logger.database.infoFile("shrink kept user_version \(version), read \(found) after the vacuum")
        } catch {
            Logger.database.errorFile("shrink unable to write user_version \(version): \(error.localizedDescription)")
        }
    }

    func freeDiskBytes() -> Int64? {
        try? databaseDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }
}

/// Keeps a database shrink apart from export and import operations.
final class MaintenanceGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isShrinking = false
    private var blockers = 0

    func beginShrink() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !isShrinking, blockers == 0 else { return false }
        isShrinking = true
        return true
    }

    func endShrink() {
        condition.lock()
        isShrinking = false
        condition.broadcast()
        condition.unlock()
    }

    func beginBlocking() {
        condition.lock()
        while isShrinking { condition.wait() }
        blockers += 1
        condition.unlock()
    }

    func endBlocking() {
        condition.lock()
        blockers -= 1
        condition.unlock()
    }
}
