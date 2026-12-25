import Foundation
import os

/// Reads legacy (5.x) zones one batch at a time. Read-only: nothing here can save or delete a record or a zone.
protocol LegacyZoneFetching: Sendable {
    /// Checks that iCloud can be read and returns a stable id of the signed-in user.
    func prepare(timeout: TimeInterval) async throws -> String
    /// Fetches the next batch after `token` (`nil`: from the beginning).
    func fetchBatch(
        zone: String,
        token: Data?,
        policy: LegacyPullTimeoutPolicy,
        startedAt: Date,
    ) async -> LegacyZoneFetchOutcome
}

enum LegacyZoneFetchOutcome: Sendable {
    /// `undelivered` names records iCloud listed but could not deliver; `token` is already past them.
    case batch(LegacyFetchedBatch, token: Data, moreComing: Bool, undelivered: [String])
    case zoneMissing
    case tokenExpired
    /// iCloud asks to wait this many seconds.
    case busy(TimeInterval)
    case failed(String)
}

/// Runs one legacy pull over its stage: continues from the saved checkpoint, stages every batch before moving its token,
/// and returns the complete history once every zone was read to its end.
struct LegacyPullRunner {
    /// Launches, and taps of the person, that may stop at a batch with undeliverable records before the pull goes on without
    /// them.
    static let maxIncompleteAttempts = 3

    let zoneNames: [String]
    let fetcher: any LegacyZoneFetching
    let policy: LegacyPullTimeoutPolicy
    let stageFolder: URL
    /// The person asked for this pull: zones already read are checked again for changes since.
    var force = false
    /// CloudKit users whose history was merged before.
    var completedAccounts: Set<String> = []
    /// CloudKit users whose history was erased.
    var erasedAccounts: Set<String> = []
    var onFetching: @Sendable (Bool) -> Void = { _ in }
    /// False when the app goes on by itself: coming back to it a few times would use up every attempt.
    var countsIncompleteAttempt = true
    var clock = LegacyPullClock.shared
    var counter = LegacyPullCounter()

    func run() async -> LegacyCloudKitPullResult {
        let startedAt = clock.now
        // The account comes first: saved batches of somebody else must never be merged here, finished ones included. When it
        // cannot be verified, everything stays as it is for the next launch.
        let account: String
        do {
            account = try await fetcher.prepare(timeout: policy.inactivityTimeout)
        } catch {
            Logger.syncEngine.infoFile("[MigrationPull] the iCloud account cannot be verified, nothing read or merged: \(error.logCode)")
            return .deferred(error.localizedDescription)
        }
        if erasedAccounts.contains(account) {
            Logger.syncEngine.infoFile("[MigrationPull] the history of this account was erased, it is not read")
            var nothing = LegacyPullDelta()
            nothing.account = account
            return .completed(nothing)
        }
        if !force, completedAccounts.contains(account) { return .alreadyCompleted(account: account) }
        do {
            let stage = try LegacyPullStage(folder: stageFolder)
            if try !stage.bind(account: account) {
                Logger.syncEngine.infoFile("[MigrationPull] saved batches belong to another iCloud account; starting over")
            }
            if force { try stage.markRequested() }
            if zoneNames.contains(where: { !stage.zone($0).finished }) {
                if let reason = try await fetchPendingZones(stage, account: account, startedAt: startedAt) {
                    logEnd("stopped (\(reason))", stage: stage, startedAt: startedAt)
                    return .deferred(reason)
                }
                logEnd("finished", stage: stage, startedAt: startedAt)
            } else {
                Logger.syncEngine.infoFile("[MigrationPull] every zone was already read; merging saved batches: \(totals(stage))")
            }
            return try .completed(stage.loadDelta(zoneNames: zoneNames))
        } catch {
            Logger.syncEngine.errorFile("[MigrationPull] cannot save progress: \(error.logCode)")
            return .deferred(error.localizedDescription)
        }
    }

    /// Returns why the pull stopped, or `nil` once every zone was read to its end.
    private func fetchPendingZones(_ stage: LegacyPullStage, account: String, startedAt: Date) async throws -> String? {
        let pending = zoneNames.filter { !stage.zone($0).finished }
        Logger.syncEngine.infoFile(
            "[MigrationPull] start (\(stage.isFresh ? "fresh" : "resume")), zones: \(pending.joined(separator: ", ")), saved: \(totals(stage))",
        )
        counter.batchBegins(saved: records(stage))
        onFetching(true)
        defer {
            counter.end(saved: records(stage))
            onFetching(false)
            try? FileManager.default.removeItem(at: LegacyPullStage.incomingFolder(in: stage.folder))
        }
        for name in pending {
            if let reason = try await fetch(zone: name, into: stage, account: account, startedAt: startedAt) { return reason }
        }
        return nil
    }

    private func fetch(zone name: String, into stage: LegacyPullStage, account: String, startedAt: Date) async throws -> String? {
        var lastProgress = clock.now
        while !stage.zone(name).finished {
            if Task.isCancelled { return "Cancelled" }
            let now = clock.now
            if policy.shouldGiveUp(startedAt: startedAt, lastActivity: lastProgress, now: now) {
                Logger.syncEngine.infoFile(
                    "[MigrationPull] giving up after \(Int(now.timeIntervalSince(startedAt))) s (idle \(Int(now.timeIntervalSince(lastProgress))) s)",
                )
                return "Timed out waiting for iCloud."
            }

            let token = stage.zone(name).token
            counter.batchBegins(saved: records(stage))
            let outcome = await fetcher.fetchBatch(zone: name, token: token, policy: policy, startedAt: startedAt)
            // A token only works for its own account. Answers that do not depend on one could come from an account that was
            // switched to in the meantime.
            var needsAccountCheck = token == nil
            switch outcome {
            case .zoneMissing, .tokenExpired:
                needsAccountCheck = true
            case .batch, .busy, .failed:
                break
            }
            if needsAccountCheck {
                let current: String
                do { current = try await fetcher.prepare(timeout: policy.inactivityTimeout) } catch { return error.localizedDescription }
                guard current == account else { return "The iCloud account changed." }
            }
            switch outcome {
            case let .batch(batch, nextToken, moreComing, undelivered):
                if !undelivered.isEmpty {
                    let attempt = try countsIncompleteAttempt ? stage.countIncompleteAttempt(zone: name) : stage.zone(name).incompleteAttempts
                    Logger.syncEngine.errorFile(
                        "[MigrationPull] zone \(name): iCloud could not deliver \(undelivered.count) record(s), attempt \(attempt) of \(Self.maxIncompleteAttempts): \(undelivered.prefix(20).joined(separator: ", "))",
                    )
                    // Stopping here keeps the token before them, so the next launch asks for them again.
                    if attempt < Self.maxIncompleteAttempts { return "iCloud could not deliver every record." }
                }
                try stage.append(batch, zone: name, token: nextToken, finished: !moreComing, skipped: undelivered.count)
                lastProgress = clock.now
                let zone = stage.zone(name)
                Logger.syncEngine.infoFile(
                    "[MigrationPull] batch: zone \(name), \(batch.records.count) record(s), \(batch.deletedRecordNames.count) deletion(s), so far \(zone.records) record(s), \(zone.deletions) deletion(s)\(moreComing ? "" : ", end of zone")",
                )
            case .zoneMissing:
                Logger.syncEngine.infoFile("[MigrationPull] zone \(name) not found; nothing more to read from it")
                try stage.finish(zone: name)
            case .tokenExpired:
                guard token != nil else { return "iCloud change token expired." }
                Logger.syncEngine.infoFile("[MigrationPull] zone \(name): change token expired; reading the zone from its beginning")
                try stage.restart(zone: name)
                lastProgress = clock.now
            case let .busy(delay):
                guard clock.now.addingTimeInterval(delay).timeIntervalSince(lastProgress) < policy.inactivityTimeout else {
                    return "iCloud is busy."
                }
                try? await Task.sleep(nanoseconds: UInt64(max(delay, 0.1) * 1_000_000_000))
            case let .failed(reason):
                return reason
            }
        }
        return nil
    }

    private func records(_ stage: LegacyPullStage) -> Int {
        zoneNames.reduce(0) { $0 + stage.zone($1).records }
    }

    private func totals(_ stage: LegacyPullStage) -> String {
        let zones = zoneNames.map { stage.zone($0) }
        return "\(records(stage)) record(s), \(zones.reduce(0) { $0 + $1.deletions }) deletion(s) in \(zones.reduce(0) { $0 + $1.batches }) batch(es)"
    }

    private func logEnd(_ how: String, stage: LegacyPullStage, startedAt: Date) {
        Logger.syncEngine.infoFile(
            "[MigrationPull] end: \(how), \(String(format: "%.1f", clock.now.timeIntervalSince(startedAt))) s, \(totals(stage))",
        )
    }
}
