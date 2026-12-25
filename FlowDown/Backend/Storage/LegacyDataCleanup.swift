import CloudKit
import Foundation
import Logger
import Storage

/// Deletes the data FlowDown 5.x left behind once the 6.0 upgrade has fully finished (Settings > Data > Maintenance >
/// "Delete Old Data"). Runs only after the person confirms; nothing calls it automatically.
///
/// Exactly two things are removed:
/// 1. The 5.x local database folders `Documents/Objects.db/` and `Documents/Objects+Debug.db/` (SQLite file plus
///    its `-wal` / `-shm` sidecars). Not when they are the data of another iCloud account.
/// 2. The 5.x CloudKit sync zone `FlowDownSync` (record type `SyncObject`) in the private database of the app's
///    CloudKit container; deleting the zone deletes every record 5.x synced. Not while nobody is signed in to iCloud.
///
/// The 6.0 data area (iCloud Drive or local), `migration.json`, Keychain, settings, and every other file stay
/// untouched. Each step treats "already gone" as success, so a partial failure can simply be retried.
enum LegacyDataCleanup {
    /// Set once both steps succeed, for every account, so "Migrate Data" and "Delete Old Data" stay hidden on this device.
    static let deletedDefaultsKey = "wiki.qaq.flowdown.legacy-data.deleted"

    /// The iCloud accounts whose old iCloud data was deleted while the database of another one stayed on this device: they have
    /// nothing left to delete. Archived identity tokens, or the CloudKit user without iCloud Drive (`oldICloudAccount`).
    static let deletedAccountsDefaultsKey = "wiki.qaq.flowdown.legacy-data.deleted-accounts"

    /// Who was signed in without iCloud Drive when that was looked at last. Nothing when it could not be told.
    static let foundAccountDefaultsKey = "wiki.qaq.flowdown.legacy-data.found-account"

    /// Whether nobody was signed in to iCloud when that was looked at last: what 5.x kept there cannot be deleted then.
    static let signedOutDefaultsKey = "wiki.qaq.flowdown.legacy-data.signed-out"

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
        var didDeleteDatabase: () -> Void = {}

        static var live: Dependencies {
            Dependencies(
                documentsDirectory: { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] },
                fileManager: .default,
                closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
                deleteCloudZone: {
                    try await LegacyCloudKitZoneDeleter.deleteZone(containerIdentifier: CloudKitConfig.containerIdentifier)
                },
                defaults: .standard,
                didDeleteDatabase: { AppEnvironment.lookAgainForLegacyDatabase() },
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
        /// The database may be gone since: what 5.x kept in iCloud is still there.
        var wasDatabaseErased = false
        /// Nobody is signed in to iCloud. Someone who is gives a token, or else is found by `lookWhetherSignedOut`.
        var isSignedOut = false
        /// The database is that of an account, which nobody is signed in to (`isOldDatabaseOfAccount`).
        var isDatabaseKept = false
        /// The database is that of an account other than the one signed in to (`isOldDatabaseOfAnotherAccount`), and stays.
        var isDatabaseOfAnother = false

        static var live: PersistedMigration {
            let coordinator = DataAreaMigrationCoordinator.shared
            let current = coordinator.currentStateAndAreaIdentity
            let isSignedOut = UserDefaults.standard.bool(forKey: signedOutDefaultsKey) && FDConvDataArea.accountToken == nil
            return PersistedMigration(
                state: current.state,
                areaIdentity: current.areaIdentity,
                syncEnabled: SyncSettings.isSyncEnabled,
                wasDatabaseErased: coordinator.wasOldDatabaseErased,
                isSignedOut: isSignedOut,
                isDatabaseKept: isSignedOut && coordinator.isOldDatabaseOfAccount,
                isDatabaseOfAnother: !isSignedOut && coordinator.isOldDatabaseOfAnotherAccount,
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
    /// With nobody signed in, everything on this device is enough: the previous iCloud history cannot be read then, and is not
    /// deleted either. Once somebody is signed in, it counts again.
    ///
    /// The snapshot alone is not enough: during a run it reports the pull as completed as soon as the pull ends,
    /// before the conversations it brought are migrated, and a run that stops there leaves the catch-up pending.
    /// Keep this the single place that decides "fully migrated".
    static func isMigrationFullyCompleted(_ snapshot: MigrationFlowSnapshot, persisted: PersistedMigration) -> Bool {
        guard !snapshot.progress.isMigrating,
              snapshot.progress.phase != .stopped,
              snapshot.smallFilesCompleted,
              snapshot.conversationsCompleted,
              snapshot.totalFailedCount == 0
        else { return false }
        guard let state = persisted.state,
              let areaIdentity = persisted.areaIdentity,
              state.matchesAreaIdentity(areaIdentity),
              state.smallFilesCompleted,
              state.conversationsCompleted,
              state.failedItems.isEmpty,
              state.itemsNotDownloaded?.isEmpty != false
        else { return false }
        // Only the history that could not be read keeps a migration open then.
        if persisted.isSignedOut { return !snapshot.isUnfinished || snapshot.legacyCloudPullDeferred }
        return !snapshot.isUnfinished
            && snapshot.legacyCloudPullCompleted
            && !snapshot.legacyCloudPullDeferred
            && state.legacyPullCompletedOnce
            && !state.pendingLegacyCloudPull
            && state.legacyPullBlockedItems?.isEmpty != false
            && (state.legacyPullSkippedRecords ?? 0) == 0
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
        guard !isDeleted(defaults: defaults), isMigrationFullyCompleted(snapshot, persisted: persisted) else { return false }
        if hasLegacyDatabase(), !persisted.isDatabaseOfAnother { return !persisted.isDatabaseKept }
        // Only what 5.x kept in iCloud can be left.
        return !persisted.isSignedOut && hasLegacyData(hasLegacyDatabase: persisted.wasDatabaseErased, state: persisted.state)
    }

    /// Whether the iCloud account signed in now has nothing left to delete.
    static func isDeleted(defaults: UserDefaults = .standard) -> Bool {
        if defaults.bool(forKey: deletedDefaultsKey) { return true }
        // While nobody knows whose old iCloud data it is, it may still be there.
        guard let accounts = defaults.array(forKey: deletedAccountsDefaultsKey) as? [Data],
              let account = FDConvDataArea.accountToken ?? defaults.data(forKey: foundAccountDefaultsKey) else { return false }
        return accounts.contains { DataAreaAccountIdentity.tokensEqual($0, account) }
    }

    /// Looks who is signed in without iCloud Drive, once that matters for `isDeleted`: the rows cannot wait for the answer, and go by
    /// the last one.
    @MainActor
    static func lookWhoIsSignedIn(defaults: UserDefaults = .standard) async {
        guard FDConvDataArea.accountToken == nil, defaults.array(forKey: deletedAccountsDefaultsKey) != nil else { return }
        let account = await DataAreaMigrationCoordinator.shared.oldICloudAccount()
        defaults.set(account, forKey: foundAccountDefaultsKey)
    }

    /// Whether nobody is signed in to iCloud, also without iCloud Drive. False when it cannot be told now. The rows cannot wait
    /// for the answer, and go by the last one.
    @discardableResult
    static func lookWhetherSignedOut() async -> Bool {
        let coordinator = DataAreaMigrationCoordinator.shared
        var isSignedOut = false
        if FDConvDataArea.accountToken == nil {
            guard coordinator.isCloudSyncSupported(), let status = await DataAreaSyncStatusMonitor.shared.accountStatus() else { return false }
            if status == .noAccount { isSignedOut = await coordinator.oldICloudUser() == nil }
        }
        UserDefaults.standard.set(isSignedOut, forKey: signedOutDefaultsKey)
        return isSignedOut
    }

    // MARK: Confirmation

    /// What the person is asked before the deletion, and what that said. Signed out, nothing in iCloud is deleted.
    static func confirmation() async -> (message: String, asked: OldDataDeletionRun.Asked) {
        let isSignedOut = await lookWhetherSignedOut()
        // First: what is written after that is not counted.
        let written = await Task.detached(priority: .userInitiated) {
            FDConvDataArea.activeArea.flatMap { DataAreaMigrationCoordinator.shared.oldDatabaseWrittenSinceErase(for: $0)?.now }
        }.value
        let missing = await conversationsNotInThisVersion()
        // Said, too, while nobody knows: what goes unread must not be more than the question says.
        let isHistoryErased = isSignedOut ? false : await DataAreaMigrationCoordinator.shared.isOldHistoryErased() ?? true
        let message = isSignedOut
            ? String(localized: "This deletes the data an earlier version of FlowDown kept on this device. It can't be undone. Your data in this version is not affected.")
            : String(localized: "This deletes the data an earlier version of FlowDown kept on this device and in iCloud. It can't be undone. Devices still using an earlier version of FlowDown will no longer see this data. Your data in this version is not affected.")
        let unread = isHistoryErased
            ? String(localized: "Anything other devices added with an earlier version of FlowDown since you erased all data has not been moved to this version and will be deleted too.") + "\n\n"
            : ""
        return (unread + with(missing, message), .init(
            isOnlyForDevice: isSignedOut, isDatabaseUnreadable: missing == nil, writtenSinceErase: written, isHistoryErased: isHistoryErased,
        ))
    }

    /// The same for "Erase All Data", which deletes the old database, too.
    static func eraseMessage(hasSetAsideDatabases: Bool) async -> String {
        let isDatabaseErased = await Task.detached(priority: .userInitiated) {
            DataAreaMigrationCoordinator.shared.isOldDatabaseErasedToo(for: FDConvDataArea.activeArea)
        }.value
        guard isDatabaseErased else {
            return hasSetAsideDatabases
                ? String(localized: "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices. Databases that FlowDown set aside earlier are deleted too.")
                : String(localized: "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices.")
        }
        return await with(
            conversationsNotInThisVersion(),
            hasSetAsideDatabases
                ? String(localized: "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices. The data an earlier version of FlowDown kept on this device and the databases FlowDown set aside are deleted too.")
                : String(localized: "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices. The data an earlier version of FlowDown kept on this device is deleted too."),
        )
    }

    /// First how many conversations are lost with the old database, or that nobody knows.
    private static func with(_ count: Int?, _ message: String) -> String {
        let missing: String
        switch count {
        case 0: return message
        case 1: missing = String(localized: "The old data still has 1 conversation that is not in this version. It can't be recovered after this.")
        case let count?: missing = String(localized: "The old data still has \(count) conversations that are not in this version. They can't be recovered after this.")
        case nil: missing = String(localized: "The old data can't be read. Conversations in it may not be in this version, and they can't be recovered after this.")
        }
        return missing + "\n\n" + message
    }

    /// How many conversations the old database on this device has that the data area does not, and that would be lost with it: not
    /// those deleted in the app, nor any of a database that is another account's. Of one that was erased only what 5.x made or
    /// changed since. One that is not downloaded is there. Nil when the database cannot be read, or not all of it, and while no data
    /// area is open to compare it with.
    static func conversationsNotInThisVersion() async -> Int? {
        await Task.detached(priority: .userInitiated) {
            let database = AppEnvironment.current.legacyDatabase, coordinator = DataAreaMigrationCoordinator.shared
            guard database.hasLegacyDatabase else { return 0 }
            guard let area = FDConvDataArea.activeArea else { return nil }
            let written = coordinator.oldDatabaseWrittenSinceErase(for: area)
            guard written != nil || !coordinator.isOldDatabaseFinished(for: area) else { return 0 }
            // What it could not do before, without free space for example, it may do now.
            database.close()
            defer { database.close() }
            do {
                try database.expectHiddenDamage(OldDatabaseRecordStore.read(from: OldDatabaseRecordStore.fileURL(for: area))?.hiddenDamage)
                guard try database.legacyDamage() == nil else { return nil }
                let old = try written.map { written in
                    try database.legacyConversationChangeDates().filter { ConversationTimestamp.milliseconds(of: $0.value) > written.erasedMs }.map(\.key)
                } ?? Array(database.conversationActiveIdentifiers())
                let ids = Set(old.map { $0.lowercased() }), files = ConversationManager.shared.files
                // Of one that stopped half-way there may be a package, but nothing to read in it.
                let packages = FDConvStore.PackageListing(root: area.conversationsURL)
                let halfMoved = failedConversationIds(in: area).intersection(ids).filter { packages.package(of: $0) == nil }
                let missing = (FDConvStore.idsWithoutPackage(ids, root: area.conversationsURL) ?? ids.filter { files.known($0) != .described }).union(halfMoved)
                let notDownloaded = files.shortIdsNotDownloaded
                // Deleted on another device, while 5.x went on with it here.
                let wentOn = written != nil ? [] : try DataAreaMigrationOrchestrator.wentOnSinceDeleted(
                    missing.filter { files.known($0) == .deleted }, reader: database, area: area,
                )
                // One that was erased has a deletion marker, but not for what was changed in it since.
                return missing.count { (written != nil || files.known($0) != .deleted || wentOn.contains($0)) && !notDownloaded.contains(ConversationPackage.shortId($0)) }
            } catch {
                Logger.app.errorFile("[LegacyDataCleanup] cannot count the old conversations: \(error.logCode)")
                return nil
            }
        }.value
    }

    private static func failedConversationIds(in area: any DataArea) -> Set<String> {
        let state = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area))
        return state.matchesAreaIdentity(area.identity) ? state.failedConversationIds : []
    }

    // MARK: Deletion

    /// Deletes the local 5.x database folders, then the 5.x CloudKit zone, and records success.
    /// Throws without setting the flag when either step fails; calling it again retries both steps. `isSignedOut`: only what is on
    /// this device goes, and once someone is signed in the rest can still be deleted.
    /// `keepsDatabase`: it is another account's, and only what is in iCloud goes. `account` is whose that is, nil when nobody knows.
    /// `willDelete` ends before the first thing of a step is deleted. `isSameAccount`: whether the iCloud account is still the one
    /// whose old data was checked. Nothing of another one is deleted.
    static func deleteLegacyData(
        using dependencies: Dependencies = .live, isSignedOut: Bool = false, keepsDatabase: Bool = false, account: Data? = nil,
        isSameAccount: () async -> Bool = { true },
        willDelete: (OldDataDeletionRun.Progress.Step) async -> Void = { _ in },
    ) async throws {
        guard await isSameAccount() else {
            Logger.app.errorFile("[LegacyDataCleanup] the iCloud account changed since the old data was checked, nothing is deleted")
            throw LegacyDataCleanupError.notChecked
        }
        if !keepsDatabase {
            await willDelete(.device)
            do {
                try deleteLocalDatabase(using: dependencies)
            } catch {
                Logger.app.errorFile("[LegacyDataCleanup] cannot delete legacy database: \(error.logCode)")
                throw LegacyDataCleanupError.localDeleteFailed
            }
            Logger.app.infoFile("[LegacyDataCleanup] legacy database folders removed")
        }
        guard !isSignedOut else { return }

        await willDelete(.cloud)
        guard await isSameAccount() else {
            // What was on this device may be gone, so it is not `notChecked`.
            Logger.app.errorFile("[LegacyDataCleanup] the iCloud account changed since the old data was checked, its old iCloud data stays")
            throw LegacyDataCleanupError.cloudDeleteFailed
        }
        do {
            try await dependencies.deleteCloudZone()
        } catch {
            Logger.app.errorFile("[LegacyDataCleanup] cannot delete legacy CloudKit zone: \(error.logCode)")
            throw (error as? LegacyDataCleanupError) ?? .cloudDeleteFailed
        }
        Logger.app.infoFile("[LegacyDataCleanup] legacy CloudKit zone removed")

        if keepsDatabase {
            // Otherwise it is offered once more, and there is nothing to delete then.
            guard let account else { return }
            let accounts = dependencies.defaults.array(forKey: deletedAccountsDefaultsKey) as? [Data] ?? []
            dependencies.defaults.set(accounts + [account], forKey: deletedAccountsDefaultsKey)
            if FDConvDataArea.accountToken == nil { dependencies.defaults.set(account, forKey: foundAccountDefaultsKey) }
        } else {
            dependencies.defaults.set(true, forKey: deletedDefaultsKey)
        }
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
        dependencies.didDeleteDatabase()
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
    static func deleteZone(containerIdentifier: String, timeout: TimeInterval = 60) async throws {
        guard SyncSettings.isCloudSyncSupported else { throw LegacyDataCleanupError.iCloudUnavailable }
        let account = FDConvDataArea.accountToken
        let container = CKContainer(identifier: containerIdentifier)
        let status = try await answer(within: timeout) { try await container.accountStatus() }
        guard status == .available else { throw LegacyDataCleanupError.iCloudUnavailable }
        // The answer may have taken a while.
        guard DataAreaAccountIdentity.tokensEqual(account, FDConvDataArea.accountToken) else { throw LegacyDataCleanupError.cloudDeleteFailed }

        let zoneID = LegacyCloudKitPuller.zoneID
        let database = container.privateCloudDatabase
        do {
            try await answer(within: timeout) {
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

    /// Whatever CloudKit does: the data area is not free for anything else before this returns.
    static func answer<T: Sendable>(within timeout: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await CloudKitTimeLimit.run(timeout, timedOut: LegacyDataCleanupError.cloudDeleteFailed, operation)
    }
}
