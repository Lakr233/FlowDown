import CloudKit
import Foundation
import Logger
import Storage

/// Deletes the data FlowDown 5.x left behind once the 6.0 upgrade has fully finished (Settings > Data >
/// "Delete Old Data"). Runs only after the person confirms; nothing calls it automatically.
///
/// Exactly two things are removed:
/// 1. The 5.x local database folders `Documents/Objects.db/` and `Documents/Objects+Debug.db/` (SQLite file plus
///    its `-wal` / `-shm` sidecars).
/// 2. The 5.x CloudKit sync zone `FlowDownSync` (record type `SyncObject`) in the private database of the app's
///    CloudKit container; deleting the zone deletes every record 5.x synced.
///
/// The 6.0 data area (iCloud Drive or local), `migration.json`, Keychain, settings, and every other file stay
/// untouched. Each step treats "already gone" as success, so a partial failure can simply be retried.
enum LegacyDataCleanup {
    /// Set once both steps succeed so "Migrate Data" and "Delete Old Data" stay hidden on this device.
    static let deletedDefaultsKey = "wiki.qaq.flowdown.legacy-data.deleted"

    /// 5.x database folder names in `Documents/` (release and Debug builds).
    static let legacyDatabaseFolderNames = ["Objects.db", "Objects+Debug.db"]

    struct Dependencies {
        var documentsDirectory: () -> URL
        var fileManager: FileManager
        /// Releases any open read-only handle on `Objects.db` before its folder is removed.
        var closeLegacyReader: () -> Void
        /// Deletes the legacy CloudKit zone; must treat an already deleted zone as success.
        var deleteCloudZone: () async throws -> Void
        var defaults: UserDefaults

        static var live: Dependencies {
            Dependencies(
                documentsDirectory: { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] },
                fileManager: .default,
                closeLegacyReader: { legacyDB.close() },
                deleteCloudZone: {
                    try await LegacyCloudKitZoneDeleter.deleteZone(containerIdentifier: CloudKitConfig.containerIdentifier)
                },
                defaults: .standard,
            )
        }
    }

    // MARK: Eligibility

    /// Whether the 5.x -> 6.0 upgrade has fully finished for the active data area: both phases done, the read-only
    /// legacy iCloud pull completed (not pending), nothing running, and no failed items.
    ///
    /// Keep this the single place that decides "fully migrated"; adapt it when migration ordering changes.
    static func isMigrationFullyCompleted(_ snapshot: MigrationFlowSnapshot) -> Bool {
        !snapshot.progress.isMigrating
            && snapshot.smallFilesCompleted
            && snapshot.conversationsCompleted
            && snapshot.legacyCloudPullCompleted
            && !snapshot.legacyCloudPullDeferred
            && snapshot.totalFailedCount == 0
    }

    /// Whether there is old data worth offering to delete: a 5.x database on this device, or items brought in from
    /// the 5.x iCloud data by an earlier pull. Keeps the row away from people who never used FlowDown 5.x.
    static func hasLegacyData(hasLegacyDatabase: Bool, state: MigrationState?) -> Bool {
        if hasLegacyDatabase { return true }
        guard let state else { return false }
        return !state.completedSmallFiles.isEmpty || !state.completedConversations.isEmpty
    }

    static func isDeleted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: deletedDefaultsKey)
    }

    // MARK: Deletion

    /// Deletes the local 5.x database folders, then the 5.x CloudKit zone, and records success.
    /// Throws without setting the flag when either step fails; calling it again retries both steps.
    static func deleteLegacyData(using dependencies: Dependencies = .live) async throws {
        do {
            try deleteLocalDatabase(using: dependencies)
        } catch {
            Logger.app.errorFile("[LegacyDataCleanup] cannot delete legacy database: \(error)")
            throw LegacyDataCleanupError.localDeleteFailed
        }
        Logger.app.infoFile("[LegacyDataCleanup] legacy database folders removed")

        do {
            try await dependencies.deleteCloudZone()
        } catch {
            Logger.app.errorFile("[LegacyDataCleanup] cannot delete legacy CloudKit zone: \(error)")
            throw (error as? LegacyDataCleanupError) ?? .cloudDeleteFailed
        }
        Logger.app.infoFile("[LegacyDataCleanup] legacy CloudKit zone removed")

        dependencies.defaults.set(true, forKey: deletedDefaultsKey)
    }

    static func deleteLocalDatabase(using dependencies: Dependencies) throws {
        dependencies.closeLegacyReader()
        let documents = dependencies.documentsDirectory()
        let fm = dependencies.fileManager
        for name in legacyDatabaseFolderNames {
            let folder = documents.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: folder.path) else { continue }
            try fm.removeItem(at: folder)
        }
    }
}

enum LegacyDataCleanupError: LocalizedError, Equatable {
    case localDeleteFailed
    case cloudDeleteFailed
    case iCloudUnavailable
    case migrationNotFinished

    var errorDescription: String? {
        switch self {
        case .localDeleteFailed:
            String(localized: "The old data on this device could not be deleted. Try again later.")
        case .cloudDeleteFailed:
            String(localized: "The old data in iCloud could not be deleted. Check your internet connection and iCloud settings, then try again.")
        case .iCloudUnavailable:
            String(localized: "iCloud data cannot be accessed right now. Check your iCloud settings and try again.")
        case .migrationNotFinished:
            String(localized: "Old data can be deleted after everything from the earlier version has been moved to this version.")
        }
    }
}

/// Deletes the FlowDown 5.x CloudKit sync zone (`FlowDownSync`) from the private database. The 6.0 data area lives
/// in iCloud Drive documents, not in CloudKit record zones, so it is never affected.
enum LegacyCloudKitZoneDeleter {
    static func deleteZone(containerIdentifier: String, timeout: Duration = .seconds(60)) async throws {
        guard SyncSettings.isCloudSyncSupported else { throw LegacyDataCleanupError.iCloudUnavailable }
        let container = CKContainer(identifier: containerIdentifier)
        let status = try await withTimeout(timeout) { try await container.accountStatus() }
        guard status == .available else { throw LegacyDataCleanupError.iCloudUnavailable }

        let zoneID = LegacyCloudKitPuller.zoneID
        let database = container.privateCloudDatabase
        do {
            try await withTimeout(timeout) {
                let (_, deleteResults) = try await database.modifyRecordZones(saving: [], deleting: [zoneID])
                if case let .failure(error) = deleteResults[zoneID] {
                    throw error
                }
            }
        } catch where isAlreadyDeleted(error) {
            Logger.app.infoFile("[LegacyDataCleanup] legacy CloudKit zone already absent")
        }
    }

    /// Errors meaning the zone no longer exists, which counts as deleted.
    static func isAlreadyDeleted(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        switch ckError.code {
        case .zoneNotFound, .userDeletedZone, .unknownItem:
            return true
        case .partialFailure:
            guard let partial = ckError.partialErrorsByItemID, !partial.isEmpty else { return false }
            return partial.values.allSatisfy { isAlreadyDeleted($0) }
        default:
            return false
        }
    }

    private static func withTimeout<T: Sendable>(
        _ timeout: Duration,
        _ operation: @escaping @Sendable () async throws -> T,
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw LegacyDataCleanupError.cloudDeleteFailed
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}
