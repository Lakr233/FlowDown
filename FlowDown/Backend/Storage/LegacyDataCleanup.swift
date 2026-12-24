import CloudKit
import Foundation
import Logger
import Storage

/// Deletes the data FlowDown 5.x left behind once the 6.0 upgrade has fully finished (Settings > Data > Maintenance >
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
                closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
                deleteCloudZone: {
                    try await LegacyCloudKitZoneDeleter.deleteZone(containerIdentifier: CloudKitConfig.containerIdentifier)
                },
                defaults: .standard,
            )
        }
    }

    // MARK: Eligibility

    /// The persisted (`migration.json`) migration state for the active data area, read together with the setting
    /// that decides whether launch runs the previous-iCloud-history catch-up.
    struct PersistedMigration: Sendable {
        var state: MigrationState?
        var areaIdentity: String?
        var syncEnabled: Bool

        static var live: PersistedMigration {
            let current = DataAreaMigrationCoordinator.shared.currentStateAndAreaIdentity
            return PersistedMigration(
                state: current.state,
                areaIdentity: current.areaIdentity,
                syncEnabled: SyncSettings.isSyncEnabled,
            )
        }
    }

    /// Whether the 5.x -> 6.0 upgrade has fully finished for the active data area. All of these must hold:
    /// - nothing is running (no pull, models/templates, or conversations step), "Migrate Data" is over, and the progress
    ///   page shows nothing deferred, pending, or failed;
    /// - persisted: models/templates and conversations are done, the read-only legacy iCloud pull actually completed
    ///   and its conversations and deletions were migrated (`legacyPullCompletedOnce` is only set after that, in the
    ///   same run), it is not pending, and launch would not run the previous-iCloud-history catch-up;
    /// - no failed items, and nothing that waits for a file to be downloaded from iCloud.
    ///
    /// The snapshot alone is not enough: during a run it reports the pull as completed as soon as the pull ends,
    /// before the conversations it brought are migrated, and a run that stops there leaves the catch-up pending.
    /// Keep this the single place that decides "fully migrated".
    static func isMigrationFullyCompleted(_ snapshot: MigrationFlowSnapshot, persisted: PersistedMigration) -> Bool {
        guard !snapshot.progress.isMigrating,
              snapshot.progress.phase != .stopped,
              !snapshot.isUnfinished,
              snapshot.smallFilesCompleted,
              snapshot.conversationsCompleted,
              snapshot.legacyCloudPullCompleted,
              !snapshot.legacyCloudPullDeferred,
              snapshot.totalFailedCount == 0
        else { return false }
        guard let state = persisted.state,
              let areaIdentity = persisted.areaIdentity,
              state.matchesAreaIdentity(areaIdentity)
        else { return false }
        return state.smallFilesCompleted
            && state.conversationsCompleted
            && state.legacyPullCompletedOnce
            && !state.pendingLegacyCloudPull
            && state.legacyPullBlockedItems?.isEmpty != false
            && (state.legacyPullSkippedRecords ?? 0) == 0
            && state.failedItems.isEmpty
            && state.itemsNotDownloaded?.isEmpty != false
            && !DataAreaMigrationCoordinator.needsLegacyHistoryCatchUp(
                state: state,
                areaIdentity: areaIdentity,
                syncEnabled: persisted.syncEnabled,
            )
    }

    /// Whether there is old data worth offering to delete: a 5.x database on this device, or items brought in from
    /// the 5.x iCloud data by an earlier pull. Keeps the row away from people who never used FlowDown 5.x.
    static func hasLegacyData(hasLegacyDatabase: Bool, state: MigrationState?) -> Bool {
        if hasLegacyDatabase { return true }
        guard let state else { return false }
        return !state.completedSmallFiles.isEmpty || !state.completedConversations.isEmpty
    }

    /// Whether "Delete Old Data" is offered. Until it was used, devices with an earlier version can still be in use.
    static func canDelete(
        _ snapshot: MigrationFlowSnapshot, persisted: PersistedMigration,
        hasLegacyDatabase: @autoclosure () -> Bool, defaults: UserDefaults = .standard,
    ) -> Bool {
        !isDeleted(defaults: defaults)
            && isMigrationFullyCompleted(snapshot, persisted: persisted)
            && hasLegacyData(hasLegacyDatabase: hasLegacyDatabase(), state: persisted.state)
    }

    static func isDeleted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: deletedDefaultsKey)
    }

    // MARK: Confirmation

    /// What the person is asked before the deletion.
    static func confirmationMessage() async -> String {
        let message = String(localized: "This deletes the data an earlier version of FlowDown kept on this device and in iCloud. It can't be undone. Devices still using an earlier version of FlowDown will no longer see this data. Your data in this version is not affected.")
        let count = await conversationsNotInThisVersion()
        guard count > 0 else { return message }
        let missing = count == 1
            ? String(localized: "The old data still has 1 conversation that is not in this version. It can't be recovered after this.")
            : String(localized: "The old data still has \(count) conversations that are not in this version. They can't be recovered after this.")
        return missing + "\n\n" + message
    }

    /// How many conversations the old database on this device has that the data area does not, and that "Migrate Data" could
    /// still bring back: not those deleted in the app, nor any of a database that was erased or is another account's. One that
    /// is not downloaded is there.
    static func conversationsNotInThisVersion() async -> Int {
        await Task.detached(priority: .userInitiated) {
            let database = AppEnvironment.current.legacyDatabase
            guard database.hasLegacyDatabase, let area = FDConvDataArea.activeArea,
                  !DataAreaMigrationCoordinator.shared.isOldDatabaseFinished(for: area)
            else { return 0 }
            defer { database.close() }
            do {
                let ids = try Set(database.conversationActiveIdentifiers().map { $0.lowercased() })
                let files = ConversationManager.shared.files
                let missing = FDConvStore.idsWithoutPackage(ids, root: area.conversationsURL) ?? ids.filter { files.known($0) != .described }
                let notDownloaded = files.shortIdsNotDownloaded
                return missing.count { files.known($0) != .deleted && !notDownloaded.contains(ConversationPackage.shortId($0)) }
            } catch {
                Logger.app.errorFile("[LegacyDataCleanup] cannot count the old conversations: \(error)")
                return 0
            }
        }.value
    }

    // MARK: Deletion

    /// Deletes the local 5.x database folders, then the 5.x CloudKit zone, and records success.
    /// Throws without setting the flag when either step fails; calling it again retries both steps.
    /// `willDelete` ends before the first thing of a step is deleted. `isSameAccount`: whether the iCloud account is still the one
    /// whose old data was checked. Nothing of another one is deleted.
    static func deleteLegacyData(
        using dependencies: Dependencies = .live, isSameAccount: () -> Bool = { true },
        willDelete: (OldDataDeletionRun.Progress.Step) async -> Void = { _ in },
    ) async throws {
        guard isSameAccount() else {
            Logger.app.errorFile("[LegacyDataCleanup] the iCloud account changed since the old data was checked, nothing is deleted")
            throw LegacyDataCleanupError.notChecked
        }
        await willDelete(.device)
        do {
            try deleteLocalDatabase(using: dependencies)
        } catch {
            Logger.app.errorFile("[LegacyDataCleanup] cannot delete legacy database: \(error)")
            throw LegacyDataCleanupError.localDeleteFailed
        }
        Logger.app.infoFile("[LegacyDataCleanup] legacy database folders removed")

        await willDelete(.cloud)
        guard isSameAccount() else {
            // What was on this device is gone, so it is not `notChecked`.
            Logger.app.errorFile("[LegacyDataCleanup] the iCloud account changed since the old data was checked, its old iCloud data stays")
            throw LegacyDataCleanupError.cloudDeleteFailed
        }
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
    // Before anything is deleted, the old data is checked. It stays when:
    /// the old iCloud data could not be read,
    case oldICloudNotRead
    /// something in it is still to be moved,
    case migrationNotFinished
    /// or anything else is in the way.
    case notChecked
    /// It may be an old conversation. `name` is the one Files shows, without the extension.
    case unreadableFile(name: String)

    var errorDescription: String? {
        switch self {
        case .localDeleteFailed:
            String(localized: "The old data on this device could not be deleted. Try again later.")
        case .cloudDeleteFailed:
            String(localized: "The old data in iCloud could not be deleted. Check your internet connection and iCloud settings, then try again.")
        case .iCloudUnavailable:
            String(localized: "iCloud data cannot be accessed right now. Check your iCloud settings and try again.")
        case .oldICloudNotRead:
            String(localized: "The old data in iCloud could not be read, so nothing was deleted this time. Check your internet connection and iCloud settings, then try again.")
        case .migrationNotFinished:
            String(localized: "Some of the old data has not been moved yet, so nothing was deleted this time. Finish moving it, then delete the old data.")
        case .notChecked:
            String(localized: "The old data could not be checked, so nothing was deleted this time. Try again later.")
        case let .unreadableFile(name):
            #if targetEnvironment(macCatalyst)
                String(localized: "“\(name)” can't be read and may be one of your old conversations, so the old data was not deleted. Try again later.")
            #else
                String(localized: "“\(name)” can't be read and may be one of your old conversations, so the old data was not deleted. Try again later. If it still can't be read and you don't need it, you can delete it in the Files app.")
            #endif
        }
    }
}

/// Deletes the FlowDown 5.x CloudKit sync zone (`FlowDownSync`) from the private database. The 6.0 data area lives
/// in iCloud Drive documents, not in CloudKit record zones, so it is never affected.
enum LegacyCloudKitZoneDeleter {
    static func deleteZone(containerIdentifier: String, timeout: Duration = .seconds(60)) async throws {
        guard SyncSettings.isCloudSyncSupported else { throw LegacyDataCleanupError.iCloudUnavailable }
        let account = FDConvDataArea.accountToken
        let container = CKContainer(identifier: containerIdentifier)
        let status = try await withTimeout(timeout) { try await container.accountStatus() }
        guard status == .available else { throw LegacyDataCleanupError.iCloudUnavailable }
        // The answer may have taken a while.
        guard DataAreaAccountIdentity.tokensEqual(account, FDConvDataArea.accountToken) else { throw LegacyDataCleanupError.cloudDeleteFailed }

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
